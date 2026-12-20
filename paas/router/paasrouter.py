#!/usr/bin/env python3
"""paasrouter: the PaaS router and scaling for apps on the vdc-containers service.

Every app has
  replicas   containers <app>-1, <app>-2, ...  (expose internal: <host address>:<host port>)
  a router   container <app>-router, nginx, in front of the replicas, on one fixed campus port

and this tool keeps the router's upstream list in step with the replicas, measures the request
rate at the router, scales the replicas on it, and replaces replicas or the router when their
container host is lost. It talks only to the container service and the cloud API, with a tenant
login (final project rule 2), and to its own routers over HTTP: no ssh, no docker, no hubctl.

The router is told its upstreams with an HTTP PUT to /__router/upstreams.conf and reports its
request counter at /__router/status, both only with its key (header X-Router-Key, kept in the
router container's env). A loop inside the router reloads nginx when the list changes, and keeps
the old list if the new one is invalid. Not with the add-on's exec: vdc-host accepts only a
one-word command there (its `need` check compares the argument count the wrong way round), and
exec goes over SSH to the host, which is slow and times out when the host is busy.

It runs where the tenant subnet is reachable (the hub host: the main PC routes to every tenant
subnet), because the routers' control path and the replicas' health checks use their internal
addresses. Anywhere else (a campus PC, the pipeline's runner) set VDC_ROUTER_VIA=campus: routers are
then reached at their campus port, and a replica counts as healthy when Docker says it is running.

    paasrouter.py create APP IMAGE --port 80 [--replicas 2] [--campus-port 47100] [--env K=V]...
    paasrouter.py status APP
    paasrouter.py scale APP N
    paasrouter.py sync APP              router upstreams = the replicas that answer now
    paasrouter.py rate APP [--seconds 10]
    paasrouter.py heal APP              replace replicas / router whose host is lost
    paasrouter.py rollout APP IMAGE     rolling update, one replica at a time
    paasrouter.py autoscale APP --min 1 --max 6 --target 20 [--csv FILE]
    paasrouter.py delete APP

Login: VDC_URL (default http://127.0.0.1:8080, the portal, which passes /auth, /tenant and
/addon on), VDC_USER, VDC_PASS: a tenant account.
"""
import argparse, base64, csv, json, math, os, re, secrets, signal, socket, sys, time, urllib.error, urllib.parse, urllib.request
from concurrent.futures import ThreadPoolExecutor
from datetime import datetime, timezone

ADDON = "/addon/containers"
NAME = re.compile(r"^[a-z][a-z0-9-]{0,22}$")          # <app>-router must fit the add-on's 31 characters
ROUTER_IMAGE, ROUTER_MEM, ROUTER_CPUS = "nginx:alpine", 64, 1.0
CAMPUS_WAIT = 30     # VDC_ROUTER_VIA=campus: seconds a router may take until its campus port answers
STEADY = 4           # VDC_ROUTER_VIA=campus: checks in a row (2 s apart) a new container must be `running`


def log(msg):
    print(f"{datetime.now().strftime('%H:%M:%S')} {msg}", flush=True)


class Fail(Exception):
    pass


# ------------------------------------------------------------------------------- API client
class Api:
    def __init__(self, url, user, password, caas_url=None):
        if not user or not password:
            raise Fail("set VDC_USER and VDC_PASS (a tenant account)")
        self.cloud_url = url.rstrip("/")
        self.caas_url = (caas_url or url).rstrip("/")
        self.url, self.user, self.password, self.token = self.cloud_url, user, password, None
        self.login()

    def login(self):
        data = urllib.parse.urlencode({"username": self.user, "password": self.password}).encode()
        try:
            with urllib.request.urlopen(self.url + "/auth/token", data=data, timeout=30) as r:
                self.token = json.load(r)["access_token"]
        except (urllib.error.URLError, KeyError, ValueError) as e:
            raise Fail(f"login as {self.user} at {self.url} failed: {e}")

    def call(self, method, path, body=None, ok404=False, _again=True):
        data = json.dumps(body).encode() if body is not None else None
        base = self.caas_url if path.startswith(ADDON) else self.cloud_url
        req = urllib.request.Request(base + path, data=data, method=method,
                                     headers={"Authorization": f"Bearer {self.token}", "Content-Type": "application/json"})
        try:
            with urllib.request.urlopen(req, timeout=120) as r:
                raw = r.read()
                return json.loads(raw) if raw else None
        except urllib.error.HTTPError as e:
            if e.code == 401 and _again:                 # a login lasts 8 hours; the autoscaler runs longer
                self.login()
                return self.call(method, path, body, ok404, _again=False)
            if e.code == 404 and ok404:
                return None
            raw = e.read().decode(errors="replace")
            try:
                raw = json.loads(raw).get("detail", raw)
            except ValueError:
                pass
            raise Fail(f"{method} {path}: {e.code} {raw}")
        except (urllib.error.URLError, OSError) as e:
            raise Fail(f"{method} {path}: {getattr(e, 'reason', e)}")

    def wait(self, answer, timeout=900):
        """follow an add-on job ({"job", "status_url"}) until it ends; raise if it failed"""
        if not answer or "status_url" not in answer:
            return answer
        end = time.time() + timeout
        while time.time() < end:
            j = self.call("GET", answer["status_url"])
            if j["state"] == "finished":
                return j
            if j["state"] in ("failed", "unknown"):
                raise Fail(f"job {j['kind']} {j['target']}: {j['error']}")
            time.sleep(2)
        raise Fail(f"job {answer['job']} did not end in {timeout} s")


# ------------------------------------------------------------------------------- the app's containers
def is_replica(app, name):
    return re.fullmatch(re.escape(app) + r"-\d+", name) is not None


def router_name(app):
    return f"{app}-router"


def via_campus():
    """VDC_ROUTER_VIA=campus: this tool runs on a machine that can't reach the tenant's internal
    addresses (a campus PC, the pipeline's runner), only the APIs and the campus ports"""
    return os.environ.get("VDC_ROUTER_VIA") == "campus"


def containers(api):
    return api.call("GET", ADDON + ("?state=true" if via_campus() else ""))     # with Docker's live state


def replicas_of(app, cs):
    return sorted((c for c in cs if is_replica(app, c["name"])), key=lambda c: int(c["name"].rsplit("-", 1)[1]))


def router_of(app, cs):
    return next((c for c in cs if c["name"] == router_name(app)), None)


def placed(c):
    return bool(c.get("address") and c.get("ports") and c["ports"][0].get("host_port"))


def endpoint(c):
    return f"{c['address']}:{c['ports'][0]['host_port']}"


def group_of(c):
    return (c.get("placement") or {}).get("group")


def app_spec(app, cs):
    """what a new replica runs: the newest replica's settings, else what the router keeps in its env.
    The placement group is the app's: a replica that shares a host has none of its own."""
    reps = [c for c in replicas_of(app, cs) if c["status"] == "running"]
    rt = router_of(app, cs)
    kept = json.loads(base64.b64decode(rt["env"]["APP_SPEC"])) if rt and "APP_SPEC" in (rt.get("env") or {}) else None
    if reps:
        r = reps[-1]
        group = next((group_of(c) for c in reps if group_of(c)), None) or (kept or {}).get("placement_group")
        return dict(image=r["image"], command=r["command"], env=r["env"], cpus=r["cpus"], mem_mb=r["mem_mb"],
                    port=r["ports"][0]["port"], placement_group=group)
    if kept:
        return kept
    raise Fail(f"no replica and no router of {app}: create it first")


# ------------------------------------------------------------------------------- health
def tcp_ok(addr, timeout=2.0):
    host, port = addr.rsplit(":", 1)
    try:
        with socket.create_connection((host, int(port)), timeout=timeout):
            return True
    except OSError:
        return False


def host_states(api):
    """power state of the tenant's VMs (the container hosts), from the cloud API"""
    return {v["name"]: v.get("state") for v in api.call("GET", "/tenant/vms?state=true")}


def healthy(c, vms):
    """the container runs and answers: its host VM runs, and its port takes a TCP connection.
    Both, so a busy host (slow, but its kernel still accepts) is not taken for a lost one.
    Via campus its port can't be reached from here: Docker's state on the host counts instead."""
    if not (c["status"] == "running" and placed(c) and vms.get(c["host"]) == "running"):
        return False
    return c.get("state") == "running" if via_campus() else tcp_ok(endpoint(c))


# ------------------------------------------------------------------------------- the router
def upstreams_conf(eps):
    return "".join(f"server {e} max_fails=1 fail_timeout=10s;\n" for e in eps) or \
        "server 127.0.0.1:9 down;\n"                     # no replica: answer 502, keep nginx valid


def router_conf(key):
    return f"""upstream app {{
    include /var/lib/__router/upstreams.conf;
    keepalive 32;
}}
server {{
    listen 80;
    access_log off;
    location = /__router/status {{
        if ($http_x_router_key != "{key}") {{ return 403; }}
        stub_status;
    }}
    location = /__router/upstreams.conf {{
        if ($http_x_router_key != "{key}") {{ return 403; }}
        limit_except PUT {{ deny all; }}
        root /var/lib;
        dav_methods PUT;
        client_body_temp_path /var/lib/__router/tmp;
        dav_access user:rw group:r all:r;
    }}
    location / {{
        proxy_pass http://app;
        proxy_http_version 1.1;
        proxy_set_header Connection "";
        proxy_set_header Host $host;
        proxy_set_header X-Forwarded-For $proxy_add_x_forwarded_for;
        proxy_connect_timeout 1s;
        proxy_next_upstream error timeout http_502 http_503;
        proxy_next_upstream_tries 3;
        add_header X-Upstream $upstream_addr always;
    }}
}}
"""


def router_start(key, eps):
    """the router container's command: write the configs, start a loop that reloads nginx when a
    new upstream list arrives (and puts the last good one back if nginx rejects it), run nginx"""
    d = "/var/lib/__router"
    conf = base64.b64encode(router_conf(key).encode()).decode()
    ups = base64.b64encode(upstreams_conf(eps).encode()).decode()
    # one statement per line: the configs are in place before nginx starts, and only the reload
    # loop runs in the background
    script = "\n".join([
        "set -e",
        f"mkdir -p {d}/tmp",
        f"echo {ups} | base64 -d > {d}/upstreams.conf",
        f"cp {d}/upstreams.conf {d}/good.conf",
        f"chown -R nginx {d}",
        f"echo {conf} | base64 -d > /etc/nginx/conf.d/default.conf",
        "nginx -t -q",
        f"( set +e; while sleep 1; do cmp -s {d}/upstreams.conf {d}/good.conf && continue; "
        f"if nginx -t -q 2>/dev/null; then nginx -s reload && cp {d}/upstreams.conf {d}/good.conf; "
        f"else cp {d}/good.conf {d}/upstreams.conf; fi; done ) &",
        "exec nginx -g 'daemon off;'",
    ])
    return ["sh", "-c", script]


def router_url(api, rt):
    """where this tool reaches the router: its internal address (on the hub host), or its campus
    port with VDC_ROUTER_VIA=campus (from a machine outside the tenant subnet)"""
    if via_campus():
        p = campus_port_of(api, rt)
        if p:
            return "http://" + p["connect"]
        raise Fail(f"router {rt['name']} has no campus port, so it can't be reached from here")
    return "http://" + endpoint(rt)


def router_http(api, rt, method, path, body=None, timeout=5):
    req = urllib.request.Request(router_url(api, rt) + path, data=body, method=method,
                                 headers={"X-Router-Key": rt["env"].get("ROUTER_KEY", "")})
    # via campus nothing has checked yet that a new router and its campus port take connections
    end = time.time() + (CAMPUS_WAIT if via_campus() else 0)
    while True:
        try:
            with urllib.request.urlopen(req, timeout=timeout) as r:
                return r.read().decode()
        except (urllib.error.URLError, OSError) as e:
            if isinstance(e, urllib.error.HTTPError) or time.time() >= end:
                raise Fail(f"router {rt['name']} {method} {path}: {getattr(e, 'reason', e)}")
        time.sleep(2)


def campus_port_of(api, rt):
    """the campus port that leads to this router container, from GET /tenant/ports"""
    if not rt or not placed(rt):
        return None
    for p in api.call("GET", "/tenant/ports"):
        if p["target"] == rt["host"] and p["port"] == rt["ports"][0]["host_port"]:
            return p
    return None


def create_router(api, app, spec, eps, campus_port=None):
    key = secrets.token_hex(16)
    env = {"APP": app, "ROUTER_KEY": key, "APP_SPEC": base64.b64encode(json.dumps(spec).encode()).decode()}
    log(f"router {router_name(app)}: creating ({len(eps)} replica(s) behind it)")
    api.wait(api.call("POST", ADDON, {"name": router_name(app), "image": ROUTER_IMAGE, "mem_mb": ROUTER_MEM,
                                      "cpus": ROUTER_CPUS, "ports": [80], "expose": "internal", "env": env,
                                      "command": router_start(key, eps)}))
    rt = api.call("GET", f"{ADDON}/{router_name(app)}")
    body = {"target": rt["host"], "port": rt["ports"][0]["host_port"], "protocol": "tcp"}
    if campus_port:
        api.call("DELETE", f"/tenant/ports/{campus_port}", ok404=True)     # still on the old router, if lost
        body["campus_port"] = campus_port
    p = api.call("POST", "/tenant/ports", body)
    log(f"router {router_name(app)} on {rt['host']}, campus URL http://{p['connect']}/")
    return rt


def ensure_campus_port(api, rt, requested_port=None):
    existing = campus_port_of(api, rt)
    if existing:
        if requested_port and existing["campus_port"] != requested_port:
            raise Fail(
                f"router {rt['name']} already uses campus port {existing['campus_port']}; "
                f"requested fixed port {requested_port}"
            )
        return existing
    body = {"target": rt["host"], "port": rt["ports"][0]["host_port"], "protocol": "tcp"}
    if requested_port:
        body["campus_port"] = requested_port
    return api.call("POST", "/tenant/ports", body)


def verify_spread(api, app, placement_group, expected):
    """every replica is placed; those of the placement group sit on distinct hosts that the active
    spread policy placed. Replicas that share a host (no group) are allowed; all on one is logged."""
    reps = replicas_of(app, containers(api))
    if len(reps) != expected:
        raise Fail(f"expected {expected} replicas for {app}, found {len(reps)}")
    if any(not c.get("host") for c in reps):
        raise Fail(f"a replica of {app} has no container host")
    hosts = {h["name"]: h for h in api.call("GET", ADDON + "/hosts")}
    grouped = [c for c in reps if group_of(c)]
    if len({c["host"] for c in grouped}) != len(grouped):
        raise Fail(f"spread failed: replicas of {app} in one placement group share a container host")
    for replica in grouped:
        if group_of(replica) != placement_group:
            raise Fail(f"replica {replica['name']} does not report placement group {placement_group}")
        placement = (hosts.get(replica["host"]) or {}).get("placement") or {}
        scheduler = placement.get("scheduler") or {}
        if (placement.get("group") != placement_group or scheduler.get("policy") != "spread"
                or scheduler.get("mode") != "active" or scheduler.get("by") != "plugin"):
            raise Fail(f"host {replica['host']} does not confirm active spread placement")
    if expected > 1 and len({c["host"] for c in reps}) == 1:
        log(f"warning: all {expected} replicas of {app} are on {reps[0]['host']}: the app stops if that host is "
            "lost (more --max-hosts and quota, or --allow-new-hosts)")
    return reps


def plan_app(api, app, image, port, replicas, mem, cpus, env, campus_port):
    if (not NAME.fullmatch(app) or not 1 <= port <= 65535 or replicas < 2
            or mem < 32 or cpus < 0.1
            or (campus_port is not None and not 1 <= campus_port <= 65535)):
        raise Fail("routed apps need a valid name, port, resources, campus port, and at least two replicas")
    group = f"paas-{app}"
    cs = containers(api)
    rt = router_of(app, cs)
    reps = replicas_of(app, cs)
    if not rt and not reps:
        return True

    current = app_spec(app, cs)
    if current.get("placement_group") not in (None, group):
        raise Fail(
            f"existing {app} uses another placement group than {group}; "
            "remove or migrate it explicitly"
        )
    if (current.get("port") != port or current.get("mem_mb") != mem
            or current.get("cpus") != cpus):
        raise Fail(f"existing {app} has different port or resources; change it explicitly")
    if len(reps) > replicas:
        raise Fail(
            f"{app} has {len(reps)} replicas but {replicas} were requested; "
            "scale down explicitly before ensuring this configuration"
        )
    vms = host_states(api) if reps or rt else {}
    if reps:
        verify_spread(api, app, group, len(reps))
        if not all(healthy(replica, vms) for replica in reps):
            raise Fail(f"one or more existing replicas of {app} are not answering")
    if rt:
        if not healthy(rt, vms):
            raise Fail(f"router {rt['name']} is not answering; run heal {app}")
        sample(api, rt)
    env_changes = env or {}
    needs_update = any(replica["image"] != image for replica in reps) or any(
        replica.get("env", {}).get(key) != value
        for replica in reps for key, value in env_changes.items()
    )
    campus = campus_port_of(api, rt) if rt else None
    if campus and campus_port and campus["campus_port"] != campus_port:
        raise Fail(
            f"router {rt['name']} already uses campus port {campus['campus_port']}; "
            f"requested fixed port {campus_port}"
        )
    return needs_update or len(reps) < replicas or not rt or not campus


def ensure_app(api, app, image, port, replicas, mem, cpus, env, campus_port,
               allow_new_hosts=False):
    if (not NAME.fullmatch(app) or not 1 <= port <= 65535 or replicas < 2
            or mem < 32 or cpus < 0.1
            or (campus_port is not None and not 1 <= campus_port <= 65535)):
        raise Fail("routed apps need a valid name, port, resources, campus port, and at least two replicas")
    group = f"paas-{app}"
    if len(group) > 32:
        raise Fail("app name is too long for the tenant placement group")
    desired = dict(image=image, command=[], env=env, cpus=cpus, mem_mb=mem, port=port,
                   placement_group=group)

    cs = containers(api)
    rt = router_of(app, cs)
    reps = replicas_of(app, cs)
    changed = False
    if rt and campus_port:
        existing_port = campus_port_of(api, rt)
        if existing_port and existing_port["campus_port"] != campus_port:
            raise Fail(
                f"router {rt['name']} already uses campus port {existing_port['campus_port']}; "
                f"requested fixed port {campus_port}"
            )
    if not reps and not rt:
        changed = True
        names = add_replicas(api, app, replicas, desired, allow_new_hosts)
        if len(names) != replicas:
            raise Fail(f"only {len(names)} of {replicas} requested replicas were created")
        cs = containers(api)
        reps = replicas_of(app, cs)
        vms = host_states(api)
        eps = [endpoint(c) for c in reps if healthy(c, vms)]
        if len(eps) != replicas:
            raise Fail(f"only {len(eps)} of {replicas} replicas answer")
        rt = create_router(api, app, desired, eps, campus_port)
    else:
        current = app_spec(app, cs)
        if current.get("placement_group") not in (None, group):
            raise Fail(
                f"existing {app} uses another placement group than {group}; "
                "remove or migrate it explicitly"
            )
        desired = dict(current, image=image,
                       env={**current.get("env", {}), **(env or {})},
                       placement_group=group)
        if (current.get("port") != port or current.get("mem_mb") != mem
                or current.get("cpus") != cpus):
            raise Fail(f"existing {app} has different port or resources; change it explicitly")
        env_changes = env or {}
        needs_update = any(c["image"] != image for c in reps) or any(
            c.get("env", {}).get(key) != value for c in reps for key, value in env_changes.items()
        )
        if not rt and reps and needs_update:
            raise Fail("cannot roll out an existing app before its router is present")
        if rt and reps and needs_update:
            changed = True
            rollout(api, app, image, env_changes or None, allow_new_hosts)
            cs = containers(api)
            reps = replicas_of(app, cs)
        elif not reps and rt:
            changed = True
            saved = app_spec(app, cs)
            desired = dict(saved, image=image, env={**saved.get("env", {}), **(env or {})})
            names = add_replicas(api, app, replicas, desired, allow_new_hosts)
            if len(names) != replicas:
                raise Fail(f"only {len(names)} of {replicas} requested replicas were created")
            cs = containers(api)
            reps = replicas_of(app, cs)
        elif len(reps) < replicas:
            changed = True
            add_replicas(api, app, replicas - len(reps), desired, allow_new_hosts)
            cs = containers(api)
            reps = replicas_of(app, cs)
        if len(reps) > replicas:
            raise Fail(
                f"{app} has {len(reps)} replicas but {replicas} were requested; "
                "scale down explicitly before ensuring this configuration"
            )
        vms = host_states(api)
        eps = [endpoint(c) for c in reps if healthy(c, vms)]
        if len(eps) != replicas:
            raise Fail(f"only {len(eps)} of {replicas} replicas answer")
        if not rt:
            changed = True
            rt = create_router(api, app, desired, eps, campus_port)

    verify_spread(api, app, group, replicas)
    had_campus_port = campus_port_of(api, rt) is not None
    campus = ensure_campus_port(api, rt, campus_port)
    changed = changed or not had_campus_port
    answering_router = wait_answering(api, [rt["name"]])
    if not answering_router:
        raise Fail(f"router {rt['name']} did not start answering")
    sync(api, app)
    url = f"http://{campus['connect']}/"
    log(f"deployment ready: {url}")
    return url, changed


def push_upstreams(api, rt, eps):
    """PUT the list; the router's loop picks it up within a second. Wait until it took it."""
    router_http(api, rt, "PUT", "/__router/upstreams.conf", upstreams_conf(eps).encode())
    time.sleep(1.5)


def sync(api, app, cs=None, vms=None, exclude=()):
    """the router's upstreams = the replicas that answer now (minus exclude); returns them"""
    cs = cs if cs is not None else containers(api)
    vms = vms if vms is not None else host_states(api)
    rt = router_of(app, cs)
    if not rt or not healthy(rt, vms):
        raise Fail(f"router of {app} is {'missing' if not rt else 'not answering'}: paasrouter.py heal {app}")
    eps = [endpoint(c) for c in replicas_of(app, cs) if c["name"] not in exclude and healthy(c, vms)]
    push_upstreams(api, rt, eps)
    log(f"router {rt['name']}: {len(eps)} upstream(s) {' '.join(eps)}")
    return eps


# ------------------------------------------------------------------------------- replicas
def free_index(app, names):
    used = {int(n.rsplit("-", 1)[1]) for n in names if is_replica(app, n)}
    return next(i for i in range(1, 1000) if i not in used)


def drop_broken_hosts(api):
    """delete empty container hosts in state error (a host whose VM could not be created). They
    still count against --max-hosts, so one failed attempt would block every later new host."""
    for h in api.call("GET", ADDON + "/hosts"):
        if h["status"] == "error" and not h["containers"] and not h["stacks"]:
            log(f"container host {h['name']} is broken ({(h.get('error') or '')[:120]}) and empty: deleting it")
            try:
                api.wait(api.call("DELETE", f"{ADDON}/hosts/{h['name']}"), 600)
            except Fail as e:
                log(f"  not deleted: {e}")


def place_replicas(api, n, spec, allow_new_hosts, spread_to_new_hosts):
    """how many of n new replicas go where: (apart, now, later)
      apart  in the app's placement group: each on a container host without another group member,
             a new one if the tenant may have more hosts
      now    share a host that has room at the moment
      later  wait for the new hosts of `apart`, then share those
    Spreading comes first; sharing lets the app grow past the number of hosts a tenant may have."""
    group, mem = spec.get("placement_group"), spec.get("mem_mb", 64)
    if not group:
        return 0, n, 0
    cs = containers(api)
    used = {c.get("host") for c in cs if group_of(c) == group and c.get("status") != "error"}
    hosts = api.call("GET", ADDON + "/hosts")
    ready = [h for h in hosts if h["status"] == "ready"]
    unused = [h for h in ready if group_of(h) == group and h["name"] not in used and h.get("free_mb", 0) >= mem]
    more = 0
    if allow_new_hosts:
        more = max(0, api.call("GET", ADDON + "/config").get("max_hosts", 2)
                   - len([h for h in hosts if h["status"] != "deleting"]))
    apart = min(n, len(unused) + (more if spread_to_new_hosts else 0))
    kept = {h["name"] for h in unused[:apart]}               # room that the replicas of the group take
    slots = sum(max(0, h.get("free_mb", 0) - (mem if h["name"] in kept else 0)) // mem for h in ready)
    now = min(n - apart, slots)
    later = n - apart - now
    if later and not allow_new_hosts:
        raise Fail(f"no room for {later} of {n} replica(s): placement group {group} needs 1 new container "
                   "host or more; pass --allow-new-hosts to approve host provisioning")
    return apart, now, later


# what the add-on or the cloud API answers when a host cannot be had (not: a bad image)
NO_HOST = re.compile(r"placement|hosts allowed|quota|RAM free|no Ready node|container host", re.I)


def add_replicas(api, app, n, spec, allow_new_hosts=False, spread_to_new_hosts=True):
    """n new replicas, created in parallel (the add-on runs each in its own job), on different
    container hosts as far as the tenant's hosts allow (place_replicas)"""
    drop_broken_hosts(api)
    apart, now, later = place_replicas(api, n, spec, allow_new_hosts, spread_to_new_hosts)
    taken = [c["name"] for c in containers(api)]
    names = []
    for _ in range(n):
        names.append(f"{app}-{free_index(app, taken + names)}")
    group = spec.get("placement_group")
    body = lambda nm, grouped: {
        "name": nm, "image": spec["image"], "command": spec.get("command") or [], "env": spec.get("env") or {},
        "cpus": spec.get("cpus", 0.25), "mem_mb": spec.get("mem_mb", 64), "ports": [spec["port"]],
        "expose": "internal", **({"placement": {"group": group}} if grouped else {})}
    log(f"replicas: adding {', '.join(names)}")
    ok, no_host = [], []

    def one(nm, grouped):
        try:
            api.wait(api.call("POST", ADDON, body(nm, grouped)))
            ok.append(nm)
        except Fail as e:
            log(f"replica {nm} failed: {e}")
            try:
                api.wait(api.call("DELETE", f"{ADDON}/{nm}", ok404=True), 300)   # don't keep an error record
            except Fail:
                pass
            if grouped and NO_HOST.search(str(e)):
                no_host.append(nm)

    def run(batch):
        if batch:
            with ThreadPoolExecutor(max_workers=len(batch)) as ex:
                list(ex.map(lambda b: one(*b), batch))

    run([(nm, True) for nm in names[:apart]] + [(nm, False) for nm in names[apart:apart + now]])
    run([(nm, False) for nm in names[apart + now:]])
    if no_host:                              # the quota or the spokes have no room for that host
        log(f"no host of its own for {', '.join(sorted(no_host))}: sharing a host instead")
        drop_broken_hosts(api)
        run([(nm, False) for nm in sorted(no_host)])
    return sorted(ok, key=names.index)


def remove_containers(api, names):
    def one(nm):
        try:
            api.wait(api.call("DELETE", f"{ADDON}/{nm}", ok404=True), 300)
        except Fail as e:
            log(f"{nm}: not removed: {e}")
    with ThreadPoolExecutor(max_workers=max(1, len(names))) as ex:
        list(ex.map(one, names))


def to_remove(reps, k):
    """the k replicas that go first when scaling down: the newest one that shares a host with another
    replica, then the newest, so what stays is spread over the hosts as long as possible"""
    left, gone = list(reps), []
    for _ in range(k):
        on = [c["host"] for c in left]
        c = next((c for c in reversed(left) if on.count(c["host"]) > 1), left[-1])
        left.remove(c)
        gone.append(c["name"])
    return gone


def scale(api, app, n, allow_new_hosts=False, yes=False):
    if n < 1:
        raise Fail("an app needs at least one replica")
    cs, vms = containers(api), host_states(api)
    reps = [c for c in replicas_of(app, cs) if healthy(c, vms)]
    if n > len(reps):
        add_replicas(api, app, n - len(reps), app_spec(app, cs), allow_new_hosts)
        sync(api, app)
    elif n < len(reps):
        if not yes:
            if os.environ.get("PAAS_NON_INTERACTIVE"):
                raise Fail("scaling down removes replicas; use --yes to approve")
            if input(f"Remove {len(reps) - n} replica(s) from {app}? (y/n): ").strip().lower() != "y":
                raise Fail("scaling down cancelled")
        gone = to_remove(reps, len(reps) - n)
        log(f"replicas: removing {', '.join(gone)} (router first, so no new request goes to them)")
        sync(api, app, cs, vms, exclude=set(gone))
        remove_containers(api, gone)
    else:
        log(f"{app} already has {n} replica(s)")


def wait_answering(api, names, timeout=90):
    """wait until these containers run and take TCP connections; returns the ones that do. Via campus
    only Docker's state is known, so they must stay `running` for a few checks: an image that crashes
    at its start is `running` for a moment, again and again"""
    end, rounds, need = time.time() + timeout, 0, STEADY if via_campus() else 1
    while True:
        cs, vms = containers(api), host_states(api)
        up = [c["name"] for c in cs if c["name"] in names and healthy(c, vms)]
        rounds = rounds + 1 if len(up) == len(names) else 0
        if rounds >= need:
            return up
        if time.time() > end:
            return up if need == 1 or len(up) < len(names) else []
        time.sleep(2)


def rollout(api, app, image, env=None, allow_new_hosts=False):
    """rolling update. First one extra replica with the new image: if it does not answer (a bad image),
    it is deleted, the old ones stay, and this fails (the deploy pipeline then rolls back). Then each
    old replica in turn leaves the router, is deleted, and a new one takes its place, on the host it
    had if it was alone there. The extra one goes last. So the app never has fewer answering replicas
    than before, stays spread, and needs no extra container host, only room for one more replica."""
    cs, vms = containers(api), host_states(api)
    old = [c["name"] for c in replicas_of(app, cs)]
    if not old:
        raise Fail(f"{app} has no replicas: create it first")
    spec = app_spec(app, cs)
    spec = dict(spec, image=image, env={**(spec.get("env") or {}), **(env or {})})
    log(f"rollout {app}: {len(old)} replica(s) to {image}, one at a time")

    def new_one(done, kept):
        new = add_replicas(api, app, 1, spec, allow_new_hosts, spread_to_new_hosts=False)
        if not new or not wait_answering(api, new):
            remove_containers(api, new)
            sync(api, app)
            raise Fail(f"rollout {app}: the new replica does not answer; stopped after {done} of {len(old)}, {kept}")
        return new[0]

    extra = new_one(0, "old replicas kept")
    for i, nm in enumerate(old, 1):
        sync(api, app, exclude={nm})           # the new ones in, the old one out: no request goes to it now
        remove_containers(api, [nm])
        new = new_one(i - 1, f"{extra} stays in place of {nm}")
        log(f"rollout {app}: {i}/{len(old)} done ({nm} -> {new})")
    sync(api, app, exclude={extra})
    remove_containers(api, [extra])
    log(f"rollout {app}: finished, every replica runs {image}")


def scale_down_hosts(api, keep=1):
    """Part 1's scale-down procedure (provider/capacity/scale-down.sh): delete empty ready container
    hosts, keeping `keep` warm"""
    hosts = api.call("GET", ADDON + "/hosts")
    empty = sorted(h["name"] for h in hosts if h["status"] == "ready" and not h["containers"] and not h["stacks"])
    for h in empty[keep:]:
        log(f"container host {h} is empty: deleting it")
        try:
            api.wait(api.call("DELETE", f"{ADDON}/hosts/{h}"), 600)
        except Fail as e:
            log(f"  not deleted: {e}")


# ------------------------------------------------------------------------------- rate
def sample(api, rt):
    t0 = time.time()
    out = router_http(api, rt, "GET", "/__router/status")
    m = re.search(r"\n\s*(\d+)\s+(\d+)\s+(\d+)", out)
    if not m:
        raise Fail(f"router {rt['name']}: unexpected status {out[:200]!r}")
    return int(m.group(3)), (t0 + time.time()) / 2


def rate_between(a, b):
    (n1, t1), (n2, t2) = a, b
    if n2 < n1:                       # the router was recreated: its counter started again
        return None
    return max(0.0, (n2 - n1 - 1) / max(t2 - t1, 0.001))       # minus our own status request


# ------------------------------------------------------------------------------- heal
def heal(api, app):
    """replace what runs on a lost host: the router (same campus port) and the replicas (same count).
    Lost = its host VM is not running, or its port takes no connection, checked twice 3 s apart."""
    cs = containers(api)
    reps, rt = replicas_of(app, cs), router_of(app, cs)
    if not reps and not rt:
        raise Fail(f"no app {app}")
    vms = host_states(api)
    bad = {c["name"] for c in reps + ([rt] if rt else []) if not healthy(c, vms)}
    if bad:
        time.sleep(3)
        vms = host_states(api)
        now = {c["name"]: c for c in cs + (containers(api) if via_campus() else [])}     # the newest state
        bad = {nm for nm in bad if not healthy(now[nm], vms)}
    router_bad = rt is None or rt["name"] in bad
    lost = [c["name"] for c in reps if c["name"] in bad]
    if not lost and not router_bad:
        log(f"{app}: everything answers, nothing to heal")
        return False
    spec = app_spec(app, cs)
    port = campus_port_of(api, rt) if router_bad and rt else None
    cp = port["campus_port"] if port else None
    # 1. take the lost containers out (the add-on drops them without reaching their host)
    if lost:
        log(f"replicas lost: {', '.join(lost)}")
        remove_containers(api, lost)
    if router_bad and rt:
        log(f"router {rt['name']} lost (host {rt['host']} {vms.get(rt['host'])}): recreating it on campus port {cp}")
        remove_containers(api, [rt["name"]])
    # 2. delete the lost hosts that are now empty, before anything new is created: a lost host
    #    still counts against --max-hosts, and the replacements may need a new host
    lost_hosts = {c["host"] for c in cs if c["name"] in bad and placed(c) and vms.get(c["host"]) != "running"}
    for h in sorted(lost_hosts):
        if not any(c["host"] == h for c in containers(api)):
            log(f"container host {h} is lost and now empty: deleting it")
            try:
                api.wait(api.call("DELETE", f"{ADDON}/hosts/{h}"), 600)
            except Fail as e:
                log(f"  not deleted: {e}")
    # 3. recreate: the router first (the live replicas behind it at once), then the replicas
    if router_bad:
        create_router(api, app, spec, [endpoint(c) for c in reps if c["name"] not in bad], cp)
    if lost:
        add_replicas(api, app, len(lost), spec, allow_new_hosts=True)       # in place of the host that was lost
    sync(api, app)
    return True


# ------------------------------------------------------------------------------- commands
def cmd_create(api, a):
    if not NAME.fullmatch(a.app):
        raise Fail("APP: a-z, 0-9 and -, starting with a letter, at most 23 characters")
    if a.replicas < 1:
        raise Fail("an app needs at least one replica")
    if (a.mem < 32 or a.cpus < 0.1
            or (a.campus_port is not None and not 1 <= a.campus_port <= 65535)):
        raise Fail("memory, CPUs, or campus port is outside the supported range")
    cs = containers(api)
    if router_of(a.app, cs) or replicas_of(a.app, cs):
        raise Fail(f"{a.app} exists (paasrouter.py status {a.app})")
    env = dict(kv.split("=", 1) for kv in a.env)
    group = a.placement_group or f"paas-{a.app}"
    spec = dict(image=a.image, command=[], env=env, cpus=a.cpus, mem_mb=a.mem, port=a.port,
                placement_group=group)
    names = add_replicas(api, a.app, a.replicas, spec, a.allow_new_hosts)
    if len(names) != a.replicas:
        raise Fail(f"only {len(names)} of {a.replicas} requested replicas were created")
    cs, vms = containers(api), host_states(api)
    eps = [endpoint(c) for c in replicas_of(a.app, cs) if c["name"] in names and healthy(c, vms)]
    if len(eps) != a.replicas:
        raise Fail(f"only {len(eps)} of {a.replicas} replicas answer")
    rt = create_router(api, a.app, spec, eps, a.campus_port)
    verify_spread(api, a.app, group, a.replicas)
    campus = campus_port_of(api, rt)
    print(f"URL http://{campus['connect']}/")


def cmd_ensure(api, a):
    env = dict(kv.split("=", 1) for kv in a.env)
    if a.check:
        changed = plan_app(
            api, a.app, a.image, a.port, a.replicas, a.mem, a.cpus, env, a.campus_port,
        )
        rt = router_of(a.app, containers(api))
        campus = campus_port_of(api, rt) if rt else None
        if campus:
            print(f"URL http://{campus['connect']}/")
        else:
            print("URL (will be allocated during apply)")
        print(f"Changed: {'yes' if changed else 'no'}")
        return
    url, changed = ensure_app(
        api, a.app, a.image, a.port, a.replicas, a.mem, a.cpus, env,
        a.campus_port, a.allow_new_hosts,
    )
    print(f"URL {url}")
    print(f"Changed: {'yes' if changed else 'no'}")


def cmd_status(api, a):
    cs, vms = containers(api), host_states(api)
    rt, reps = router_of(a.app, cs), replicas_of(a.app, cs)
    if not rt and not reps:
        raise Fail(f"no app {a.app}")
    p = campus_port_of(api, rt) if rt else None
    print(f"app      {a.app}")
    print(f"url      {'http://' + p['connect'] + '/' if p else '(no campus port)'}")
    if rt:
        print(f"router   {rt['name']:<16} {rt['host'] or '-':<16} {'ok' if healthy(rt, vms) else 'NOT ANSWERING'}  "
              f"{endpoint(rt) if placed(rt) else ''}")
    hosts = {}
    host_info = {h["name"]: h for h in api.call("GET", ADDON + "/hosts")}
    for c in reps:
        hosts.setdefault(c["host"], []).append(c["name"])
        print(f"replica  {c['name']:<16} {c['host'] or '-':<16} {'ok' if healthy(c, vms) else 'NOT ANSWERING'}  "
              f"{endpoint(c) if placed(c) else c['status']}")
        placement = host_info.get(c["host"], {}).get("placement") or {}
        scheduler = placement.get("scheduler") or {}
        if placement.get("group") and not group_of(c):
            print(f"placement {c['name']:<15} shares this host")
        elif placement.get("group"):
            print(f"placement {c['name']:<15} group={placement['group']} "
                  f"policy={scheduler.get('policy', 'unknown')} mode={scheduler.get('mode', 'unknown')} "
                  f"by={scheduler.get('by', 'unknown')}")
    print(f"spread   {len(reps)} replica(s) on {len(hosts)} host(s): " +
          ", ".join(f"{h} {len(v)}" for h, v in hosts.items()))


def cmd_rate(api, a):
    rt = router_of(a.app, containers(api))
    if not rt:
        raise Fail(f"no router of {a.app}")
    s1 = sample(api, rt)
    time.sleep(a.seconds)
    s2 = sample(api, rt)
    r = rate_between(s1, s2)
    print(f"{a.app}: {r:.1f} requests/s over {s2[1] - s1[1]:.1f} s" if r is not None else "counter restarted, try again")


def cmd_logs(api, a):
    cs = containers(api)
    reps = replicas_of(a.app, cs)
    if not reps:
        raise Fail(f"no replicas of {a.app}")
    if not 1 <= a.tail <= 5000:
        raise Fail("--tail must be between 1 and 5000")
    for replica in reps:
        logs = api.call("GET", f"{ADDON}/{replica['name']}/logs?tail={a.tail}")
        print(f"=== {replica['name']} ===")
        print(logs["logs"])


def cmd_env(api, a):
    cs = containers(api)
    reps = replicas_of(a.app, cs)
    if not reps:
        raise Fail(f"no replicas of {a.app}")
    changes = dict(kv.split("=", 1) for kv in a.values)
    if not changes:
        for replica in reps:
            print(replica["name"], "env keys:", ", ".join(sorted(replica.get("env", {}))) or "(empty)")
        return
    rollout(api, a.app, app_spec(a.app, cs)["image"], changes, a.allow_new_hosts)


def app_summary(api, app):
    cs, vms = containers(api), host_states(api)
    rt, reps = router_of(app, cs), replicas_of(app, cs)
    campus = campus_port_of(api, rt) if rt else None
    hosts = sorted({c.get("host") for c in reps if c.get("host")})
    return {
        "app": app,
        "url": f"http://{campus['connect']}/" if campus else None,
        "router": rt["name"] if rt else None,
        "replicas": [c["name"] for c in reps],
        "hosts": hosts,
        "healthy": bool(rt and healthy(rt, vms) and reps and all(healthy(c, vms) for c in reps)),
    }


def cmd_list(api, a):
    cs = containers(api)
    names = {c["name"][:-7] for c in cs if c["name"].endswith("-router")}
    names.update(
        re.sub(r"-\d+$", "", c["name"])
        for c in cs if re.fullmatch(r"[a-z][a-z0-9-]*-\d+", c["name"])
    )
    summaries = [app_summary(api, name) for name in sorted(names)]
    if a.json:
        print(json.dumps(summaries, indent=2))
    else:
        for summary in summaries:
            print(f"{summary['app']}: {summary['url'] or '(no campus URL)'} "
                  f"{len(summary['replicas'])} replica(s) on {len(summary['hosts'])} host(s) "
                  f"{'healthy' if summary['healthy'] else 'NOT HEALTHY'}")


def cmd_autoscale(api, a):
    """target tracking: replicas = ceil(rate / target), clamped to min..max. Up at once; down one
    replica at a time, after the rate has asked for fewer for --down-after rounds in a row. Each
    round also checks that the router and the replicas answer, and heals after two failed rounds.
    Stops cleanly on Ctrl-C or SIGTERM (a script's `cmd &` ignores SIGINT, so use kill -TERM)."""
    if a.min < 1 or a.max < a.min:
        raise Fail("autoscaling requires --min >= 1 and --max >= --min")
    def _stop(*_):
        raise KeyboardInterrupt
    signal.signal(signal.SIGINT, _stop)
    signal.signal(signal.SIGTERM, _stop)
    out = w = None
    if a.csv:
        new = not os.path.exists(a.csv)
        out = open(a.csv, "a", newline="")
        w = csv.writer(out)
        if new:
            w.writerow(["time", "rps", "replicas", "wanted", "hosts", "action"])
    low, prev, strikes = 0, None, 0
    log(f"autoscale {a.app}: {a.min}..{a.max} replicas, {a.target} requests/s each, every {a.interval} s"
        + (f", csv {a.csv}" if a.csv else ""))
    try:
        while True:
            t_round = time.time()
            action, rps, want, n = "", None, None, None
            try:
                cs, vms = containers(api), host_states(api)
                rt = router_of(a.app, cs)
                reps = replicas_of(a.app, cs)
                up = [c for c in reps if healthy(c, vms)]
                rt_ok = rt is not None and healthy(rt, vms)
                if a.heal and (not rt_ok or len(up) < len(reps)):
                    strikes += 1
                    log(f"{'router' if not rt_ok else 'a replica'} does not answer (round {strikes})")
                    if strikes >= 2:
                        action = "heal" if heal(api, a.app) else ""
                        strikes, prev = 0, None
                else:
                    strikes = 0
                if not action and rt_ok:
                    cur = sample(api, rt)
                    rps = rate_between(prev, cur) if prev else None
                    prev = cur
                    n = len(up)
                    want = n if rps is None else min(a.max, max(a.min, math.ceil(rps / a.target)))
                    if strikes and want != n:
                        # something does not answer and heal comes next round: don't scale now, or
                        # the add-on may put new replicas on the host that is going (it still lists it ready)
                        log(f"{rps:.1f} req/s wants {want}, but waiting for the heal first")
                    elif want > n:
                        log(f"{rps:.1f} req/s > {n} x {a.target}: scale up to {want}")
                        scale(api, a.app, want, a.allow_new_hosts)
                        action, low = f"up {n}->{want}", 0
                    elif want < n:
                        low += 1
                        if low >= a.down_after:
                            log(f"{rps:.1f} req/s for {low} rounds: scale down to {n - 1}")
                            scale(api, a.app, n - 1, a.allow_new_hosts, yes=True)
                            if a.scale_down_hosts:
                                scale_down_hosts(api, a.keep_hosts)
                            action, low = f"down {n}->{n - 1}", 0
                    else:
                        low = 0
            except Fail as e:
                log(f"round failed: {e}")
                action = "error"
            try:
                hosts = len([h for h in api.call("GET", ADDON + "/hosts") if h["status"] == "ready"])
                reps_now = len([c for c in replicas_of(a.app, containers(api)) if c["status"] == "running"])
            except Fail:
                hosts = reps_now = ""
            log(f"rate {'-' if rps is None else f'{rps:.1f}'} req/s  replicas {reps_now}  wanted {want if want is not None else '-'}"
                f"  hosts {hosts}  {action}")
            if w:
                w.writerow([datetime.now(timezone.utc).isoformat(timespec="seconds"),
                            "" if rps is None else round(rps, 2), reps_now, "" if want is None else want, hosts, action])
                out.flush()
            time.sleep(max(0.0, a.interval - (time.time() - t_round)))
    except KeyboardInterrupt:
        log("stopped")
    finally:
        if out:
            out.close()


def cmd_delete(api, a):
    cs = containers(api)
    rt = router_of(a.app, cs)
    if rt:
        p = campus_port_of(api, rt)
        if p:
            api.call("DELETE", f"/tenant/ports/{p['campus_port']}", ok404=True)
    names = [c["name"] for c in replicas_of(a.app, cs)] + ([rt["name"]] if rt else [])
    if not names:
        raise Fail(f"no app {a.app}")
    log(f"deleting {', '.join(names)}")
    remove_containers(api, names)


def main():
    ap = argparse.ArgumentParser(description=__doc__.split("\n")[0])
    sub = ap.add_subparsers(dest="cmd", required=True)
    c = sub.add_parser("create", help="replicas + router + campus port")
    c.add_argument("app"); c.add_argument("image")
    c.add_argument("--port", type=int, required=True, help="the port the app listens on in its container")
    c.add_argument("--replicas", type=int, default=2)
    c.add_argument("--mem", type=int, default=64, help="MB per replica")
    c.add_argument("--cpus", type=float, default=0.25)
    c.add_argument("--env", action="append", default=[], metavar="KEY=VALUE")
    c.add_argument("--campus-port", type=int, help="a fixed campus port (default: the next free one)")
    c.add_argument("--placement-group")
    c.add_argument("--allow-new-hosts", action="store_true")
    e = sub.add_parser("ensure", help="idempotently ensure replicas, router and campus URL")
    e.add_argument("app"); e.add_argument("image")
    e.add_argument("--port", type=int, required=True)
    e.add_argument("--replicas", type=int, default=2)
    e.add_argument("--mem", type=int, default=64)
    e.add_argument("--cpus", type=float, default=0.25)
    e.add_argument("--env", action="append", default=[], metavar="KEY=VALUE")
    e.add_argument("--campus-port", type=int)
    e.add_argument("--allow-new-hosts", action="store_true")
    e.add_argument("--check", action="store_true", help="read-only plan; do not mutate tenant resources")
    for n in ("status", "sync", "heal", "delete"):
        sub.add_parser(n).add_argument("app")
    l = sub.add_parser("logs"); l.add_argument("app"); l.add_argument("--tail", type=int, default=50)
    v = sub.add_parser("env"); v.add_argument("app"); v.add_argument("values", nargs="*", metavar="KEY=VALUE")
    v.add_argument("--allow-new-hosts", action="store_true")
    li = sub.add_parser("list"); li.add_argument("--json", action="store_true")
    s = sub.add_parser("scale"); s.add_argument("app"); s.add_argument("n", type=int)
    s.add_argument("--allow-new-hosts", action="store_true")
    s.add_argument("--yes", "-y", action="store_true")
    o = sub.add_parser("rollout", help="rolling update to a new image, one replica at a time")
    o.add_argument("app"); o.add_argument("image")
    o.add_argument("--env", action="append", default=[], metavar="KEY=VALUE", help="set or change an env var")
    o.add_argument("--allow-new-hosts", action="store_true")
    r = sub.add_parser("rate"); r.add_argument("app"); r.add_argument("--seconds", type=float, default=10)
    x = sub.add_parser("autoscale")
    x.add_argument("app")
    x.add_argument("--min", type=int, default=2); x.add_argument("--max", type=int, default=6)
    x.add_argument("--target", type=float, default=20, help="requests/s one replica should take")
    x.add_argument("--interval", type=float, default=10, help="seconds between measurements")
    x.add_argument("--down-after", type=int, default=3, help="rounds of low rate before one replica goes")
    x.add_argument("--csv", help="append time, rate, replicas, hosts to this file (for the graph)")
    x.add_argument("--no-heal", dest="heal", action="store_false", help="don't replace lost replicas")
    x.add_argument("--no-host-scale-down", dest="scale_down_hosts", action="store_false",
                   help="don't delete empty container hosts after scaling down")
    x.add_argument("--keep-hosts", type=int, default=1, help="empty container hosts to keep warm")
    x.add_argument("--allow-new-hosts", action="store_true")
    a = ap.parse_args()
    try:
        cloud_url = (os.environ.get("VDC_URL") or os.environ.get("VDC_API_URL")
                     or os.environ.get("VDC_API") or "http://127.0.0.1:8080")
        caas_url = (os.environ.get("VDC_URL") or os.environ.get("VDC_CAAS_URL")
                    or os.environ.get("VDC_CONTAINERS") or cloud_url)
        api = Api(cloud_url, os.environ.get("VDC_USER"), os.environ.get("VDC_PASS"), caas_url)
        {"create": cmd_create, "ensure": cmd_ensure, "status": cmd_status, "rate": cmd_rate,
         "autoscale": cmd_autoscale, "delete": cmd_delete, "logs": cmd_logs, "env": cmd_env, "list": cmd_list,
         "sync": lambda api, a: sync(api, a.app), "heal": lambda api, a: heal(api, a.app),
         "scale": lambda api, a: scale(api, a.app, a.n, a.allow_new_hosts, a.yes),
         "rollout": lambda api, a: rollout(api, a.app, a.image,
                                           dict(kv.split("=", 1) for kv in a.env),
                                           a.allow_new_hosts)}[a.cmd](api, a)
    except Fail as e:
        sys.exit(f"paasrouter: {e}")


if __name__ == "__main__":
    main()
