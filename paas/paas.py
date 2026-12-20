#!/usr/bin/env python3
"""Tenant PaaS CLI. Python 3.12, standard library only.

Requires a tenant account. Routed commands use the Cloud, CaaS and campus-port APIs.
Each app owns app-1, app-2, ... replicas plus app-router; reserve these names.
Use a single writer per app/tenant; the CaaS API has no transaction/lock
covering an entire rollout. Do not use for stateful containers.
"""
import argparse
import getpass
import json
import os
import re
import subprocess
import sys
import time
import urllib.error
import urllib.parse
import urllib.request

PACKAGES = {"small": (0.5, 256), "medium": (1.0, 512), "large": (1.5, 768)}
PREFIX = "/addon/containers"
RESERVED = {"hosts", "stacks", "jobs", "config"}


class PaasError(Exception):
    pass


class JobFailed(PaasError):
    pass


def valid_name(name):
    if not name or not re.fullmatch(r"[a-z][a-z0-9-]{0,30}", name) or name in RESERVED:
        raise PaasError("Nama harus 1-31 karakter: huruf kecil, angka, -, diawali huruf.")
    return name


def valid_app(name):
    valid_name(name)
    if re.search(r"-r[0-9]+$", name):
        raise PaasError("Nama aplikasi tidak boleh berakhiran -r<angka> (khusus replica).")
    return name


def valid_routed_app(name):
    if not name or not re.fullmatch(r"[a-z][a-z0-9-]{0,22}", name):
        raise PaasError("Nama routed app harus 1-23 karakter: huruf kecil, angka, -, diawali huruf.")
    return name


def valid_image(image):
    if not image or not re.fullmatch(r"[A-Za-z0-9][A-Za-z0-9._/:@-]{0,199}", image):
        raise PaasError("Referensi Docker image tidak valid.")
    return image


def parse_env(items):
    env = {}
    for item in items or []:
        key, sep, value = item.partition("=")
        if not sep or not re.fullmatch(r"[A-Za-z_][A-Za-z0-9_]{0,63}", key):
            raise PaasError("Format env harus KEY=VALUE dengan nama variable yang valid.")
        if len(value) > 4096 or "\0" in value:
            raise PaasError("Value env terlalu panjang atau tidak valid.")
        env[key] = value
    return env


def matched(name, app):
    return name == app or bool(re.fullmatch(re.escape(app) + r"-r[0-9]+", name))


def replica_order(row, app):
    return 1 if row["name"] == app else int(row["name"].rsplit("-r", 1)[1])


def spec_of(row):
    """Strip provider-assigned host ports and addresses; preserve app settings."""
    return {
        "name": row["name"], "image": row["image"], "cpus": row["cpus"],
        "mem_mb": row["mem_mb"], "command": row.get("command", []),
        "env": dict(row.get("env", {})), "expose": row["expose"],
        "ports": [{"port": p if isinstance(p, int) else p["port"],
                   "protocol": "tcp" if isinstance(p, int) else p["protocol"]}
                  for p in row.get("ports", [])],
    }


def safe_detail(detail):
    """Do not print raw API errors: the kit may include env values in SSH logs."""
    raw = str(detail).lower()
    if "no node fits" in raw:
        return "Kapasitas node IaaS tidak cukup (placement gagal)."
    if "no route to host" in raw or "connection refused" in raw:
        return "Host tidak dapat dihubungi."
    if "most hosts allowed" in raw or "most allowed" in raw:
        return "Batas container host tercapai."
    if "no free host ports" in raw:
        return "Port host habis."
    if "unauthorized" in raw or "invalid or expired token" in raw:
        return "Autentikasi gagal atau token kedaluwarsa."
    return "Periksa job terkait di portal (log dapat memuat env)."


class API:
    def __init__(self, cloud, caas, timeout=1200):
        for url in (cloud, caas):
            parts = urllib.parse.urlsplit(url)
            if parts.scheme not in ("http", "https") or not parts.netloc or parts.username or parts.password or parts.query or parts.fragment:
                raise PaasError("URL API harus HTTP(S) tanpa kredensial/query.")
        self.cloud = cloud.rstrip("/")
        self.caas = caas.rstrip("/")
        self.token = None
        self.timeout = timeout
        # Never forward credentials to a redirect destination.
        class NoRedirect(urllib.request.HTTPRedirectHandler):
            def redirect_request(self, req, fp, code, msg, headers, newurl):
                return None
        self.opener = urllib.request.build_opener(NoRedirect())

    def request(self, base, path, method="GET", payload=None, form=None, timeout=60):
        if not path.startswith("/") or path.startswith("//"):
            raise PaasError("Path API tidak valid.")
        headers = {"Accept": "application/json"}
        if self.token:
            headers["Authorization"] = "Bearer " + self.token
        data = None
        if form is not None:
            data = urllib.parse.urlencode(form).encode()
            headers["Content-Type"] = "application/x-www-form-urlencoded"
        elif payload is not None:
            data = json.dumps(payload).encode()
            headers["Content-Type"] = "application/json"
        req = urllib.request.Request(base + path, data=data, headers=headers, method=method)
        try:
            with self.opener.open(req, timeout=timeout) as response:
                return json.loads(response.read().decode())
        except urllib.error.HTTPError as exc:
            try:
                detail = json.loads(exc.read()).get("detail", "")
            except (ValueError, AttributeError):
                detail = ""
            messages = {401: "Autentikasi gagal. Periksa akun/token.",
                        403: "Akses tidak diizinkan.", 404: "Resource tidak ditemukan.",
                        409: "Resource konflik, sudah ada, atau kapasitas tidak cukup.",
                        422: "Data tidak valid."}
            raise PaasError(f"HTTP {exc.code}: {messages.get(exc.code, safe_detail(detail))}") from None
        except (urllib.error.URLError, TimeoutError, OSError):
            raise PaasError("API tidak dapat dihubungi atau timeout. Jika sedang mutasi, "
                            "hasil belum pasti; cek history sebelum mencoba lagi.") from None
        except (ValueError, UnicodeError):
            raise PaasError("Response API bukan JSON yang valid.") from None

    def login(self, non_interactive):
        user = os.environ.get("VDC_USER")
        password = os.environ.get("VDC_PASS")
        if non_interactive and (not user or not password):
            raise PaasError("Set VDC_USER dan VDC_PASS di environment.")
        user = user or input("Username: ")
        password = password or getpass.getpass("Password: ")
        result = self.request(self.cloud, "/auth/token", "POST",
                              form={"username": user, "password": password})
        self.token = result["access_token"]
        me = self.request(self.cloud, "/auth/me")
        if me.get("role") != "consumer" or not me.get("tenant"):
            raise PaasError("CLI ini hanya menerima akun tenant (consumer).")

    def call(self, suffix="", method="GET", payload=None):
        return self.request(self.caas, PREFIX + suffix, method, payload)

    def containers(self, live=False):
        return self.call("?state=true" if live else "")

    def hosts(self):
        return self.call("/hosts")

    def config(self):
        return self.call("/config")

    def flavors(self):
        return self.request(self.cloud, "/tenant/flavors")

    def job(self, result):
        path = result["status_url"]
        if not re.fullmatch(r"/addon/containers/jobs/[a-zA-Z0-9-]+", path):
            raise PaasError("status_url tidak valid.")
        deadline = time.monotonic() + self.timeout
        last = None
        while time.monotonic() < deadline:
            job = self.request(self.caas, path)
            state = job["state"]
            if state != last:
                print(f"Status: {state}", flush=True)
                last = state
            if state == "failed" or job.get("error"):
                raise JobFailed(f"Job {job['id']} gagal. {safe_detail(job.get('error'))}")
            if state == "finished":
                return
            time.sleep(2)
        raise PaasError(f"Job {path.rsplit('/', 1)[1]} belum terkonfirmasi. Cek history sebelum retry.")

    def create(self, spec):
        print("Membuat:", spec["name"], flush=True)
        self.job(self.call("", "POST", spec))
        self.wait_running(spec["name"])

    def delete(self, name):
        print("Menghapus:", name, flush=True)
        self.job(self.call("/" + valid_name(name), "DELETE"))

    def wait_running(self, name):
        # Docker state, not HTTP/application health.
        for _ in range(5):
            row = self.call("/" + valid_name(name) + "?state=true")
            if row.get("status") == "running" and row.get("state") == "running":
                return
            time.sleep(2)
        raise PaasError(f"{name} belum terverifikasi running. Cek list dan logs; jangan retry buta.")


def approve(args, message):
    if args.yes:
        return True
    if args.non_interactive:
        raise PaasError(message + " Gunakan --yes jika memang disetujui.")
    if input(message + " (y/n): ").strip().lower() != "y":
        raise PaasError("Dibatalkan.")
    return True


def ask(args, prompt, value=None):
    if value is not None:
        return value
    if args.non_interactive:
        raise PaasError("Argumen wajib belum diisi: " + prompt)
    return input(prompt)


def group(rows, app):
    return sorted([c for c in rows if matched(c["name"], app)],
                  key=lambda c: replica_order(c, app))


def fresh_group(api, app, live=True):
    return group(api.containers(live), app)


def running(row):
    return row.get("status") == "running" and row.get("state") == "running"


def assert_running(rows):
    bad = [c["name"] for c in rows if not running(c)]
    if bad:
        raise PaasError("Replica belum running: " + ", ".join(bad) + ". Periksa list/logs.")


def check_capacity(api, mem, needed, args, current=0):
    """Use RAM per host, not sum RAM divided by memory. CaaS is final authority."""
    hosts = api.hosts()
    config = api.config()
    slots = sum(max(0, h["free_mb"]) // mem for h in hosts if h["status"] == "ready")
    print(f"Slot tambahan pada host ready: {slots}. Target tambahan: {needed}.")
    if needed <= slots:
        return
    if not args.allow_new_hosts:
        raise PaasError(f"Target melebihi kapasitas RAM host aktif (maksimal {current + slots} "
                        "replica untuk aplikasi ini). Tidak membuat host baru. "
                        "Kurangi target atau gunakan --allow-new-hosts secara sadar.")
    remaining_hosts = max(0, config["max_hosts"] - len(hosts))
    flavor = next((f for f in api.flavors() if f["name"] == config["host_flavor"]), None)
    if flavor is None:
        raise PaasError("Flavor container host tidak ditemukan.")
    per_new = max(0, flavor["mem_mb"] - config["reserve_mb"]) // mem
    upper = slots + remaining_hosts * per_new
    if needed > upper:
        raise PaasError(f"Melebihi batas teoritis CaaS: maksimal {current + upper} replica.")
    print("Host baru mungkin diprovisioning. Placement, quota dan port belum tentu tersedia.")


def next_name(app, used):
    i = 2
    while f"{app}-r{i}" in used:
        i += 1
    return valid_name(f"{app}-r{i}")


def cleanup_failed(api, args, app, rows):
    errors = [c for c in rows if c["status"] == "error" and c["name"] != app]
    if not errors:
        return
    if any(c.get("state") == "running" for c in errors):
        raise PaasError("Ada replica berstatus error tetapi Docker masih running; cek manual.")
    names = ", ".join(c["name"] for c in errors)
    approve(args, f"Hapus record replica error {names}? (CaaS melakukan penghapusan)")
    for c in errors:
        api.delete(c["name"])


def uniform(rows):
    specs = [spec_of(c) for c in rows]
    first = {k: v for k, v in specs[0].items() if k != "name"}
    if any({k: v for k, v in s.items() if k != "name"} != first for s in specs):
        raise PaasError("Konfigurasi replica berbeda. Selesaikan deploy/env dahulu sebelum scale.")


def scale_app(api, args):
    app = valid_app(ask(args, "Nama aplikasi: ", args.app))
    count = args.replicas if args.replicas is not None else args.count
    if count is None or count < 1:
        raise PaasError("Target replica minimal 1.")
    if args.count is not None and args.replicas is not None and args.count != args.replicas:
        raise PaasError("Target replica berbeda antara argumen dan --replicas.")
    rows = fresh_group(api, app)
    if not rows:
        raise PaasError("Aplikasi tidak ditemukan.")
    cleanup_failed(api, args, app, rows)
    rows = fresh_group(api, app)
    if not rows:
        raise PaasError("Tidak ada replica sumber. Jalankan deploy.")
    assert_running(rows)
    current = len(rows)
    print(f"Replica running: {current}; target: {count}")
    if count == current:
        print("Jumlah replica sudah sesuai.")
        return
    if count < current:
        # Preserve the base container when it exists.
        targets = list(reversed(rows))[:current - count]
        approve(args, "Hapus " + ", ".join(c["name"] for c in targets) + "?")
        for c in targets:
            api.delete(c["name"])
    else:
        uniform(rows)
        original = spec_of(rows[0])
        if original["expose"] != "internal":
            raise PaasError("Scaling hanya untuk backend internal; gunakan router untuk campus URL.")
        check_capacity(api, original["mem_mb"], count - current, args, current)
        used = {c["name"] for c in api.containers()}
        specs = []
        for _ in range(count - current):
            name = next_name(app, used)
            used.add(name)
            specs.append(dict(original, name=name))
        for spec in specs:
            check_capacity(api, spec["mem_mb"], 1, args)
            api.create(spec)
    final = fresh_group(api, app)
    assert_running(final)
    if len(final) != count:
        raise PaasError("Target belum tercapai; cek list/history.")
    print(f"Scaling berhasil: {len(final)}/{count} replica running.")


def replace_one(api, old, desired, args):
    """One-at-a-time replacement; best-effort restore on confirmed job failure."""
    if spec_of(old) == desired:
        return
    api.delete(old["name"])
    try:
        check_capacity(api, desired["mem_mb"], 1, args)
        api.create(desired)
    except JobFailed:
        # Only attempt restore on a confirmed failed create, not a timeout.
        row = next((c for c in api.containers() if c["name"] == old["name"]), None)
        if row and row["status"] == "error":
            api.delete(old["name"])
        elif row:
            raise PaasError("Rollout gagal; record pengganti tidak aman untuk dihapus.") from None
        print("Percobaan pemulihan konfigurasi sebelumnya:", old["name"])
        check_capacity(api, old["mem_mb"], 1, args)
        api.create(spec_of(old))
        raise PaasError("Rollout berhenti; replica terakhir dipulihkan. "
                        "Gunakan deploy tag sebelumnya untuk rollback semua replica.") from None


def rollout(api, args, app, rows, image=None, env=None):
    assert_running(rows)
    changes = []
    for old in rows:
        desired = spec_of(old)
        if image is not None:
            desired["image"] = image
        desired["env"].update(env or {})
        if desired != spec_of(old):
            if desired["expose"] != "internal":
                raise PaasError("Rolling replacement hanya untuk backend internal; "
                                "port campus bisa berubah saat recreate.")
            changes.append((old, desired))
    if not changes:
        print("Konfigurasi sudah sesuai (tidak ada perubahan).")
        return
    if len(rows) == 1 and not args.allow_downtime:
        # Create spare new replica before destroying the sole old replica.
        old, desired = changes[0]
        used = {c["name"] for c in api.containers()}
        spare = dict(desired, name=next_name(app, used))
        check_capacity(api, spare["mem_mb"], 1, args, 1)
        api.create(spare)
        # Recreate original so the normal app name stays available.
        api.wait_running(spare["name"])
        replace_one(api, old, desired, args)
        api.wait_running(old["name"])
        api.delete(spare["name"])
    else:
        for old, desired in changes:
            if not args.allow_downtime:
                others = [c for c in fresh_group(api, app) if c["name"] != old["name"]]
                if not others or not any(running(c) for c in others):
                    raise PaasError("Rolling update dihentikan: tidak ada replica cadangan running.")
            replace_one(api, old, desired, args)
    final = fresh_group(api, app)
    assert_running(final)
    if len(final) != len(rows):
        raise PaasError("Jumlah replica berubah; cek list.")
    for row in final:
        if image is not None and row["image"] != image:
            raise PaasError("Image belum seragam.")
        if any(row.get("env", {}).get(k) != v for k, v in (env or {}).items()):
            raise PaasError("Env belum seragam.")
    print("Rolling replacement selesai. Jalankan smoke test melalui router.")


def deploy(api, args):
    app = valid_app(ask(args, "Nama aplikasi: ", args.app))
    rows = fresh_group(api, app)
    if args.image is None and not args.non_interactive:
        choice = input("Image: 1. Nginx  2. Apache  (atau referensi image): ")
        image = valid_image({"1": "nginx:alpine", "2": "httpd:alpine"}.get(choice, choice))
    else:
        image = valid_image(ask(args, "Image: ", args.image))
    env = parse_env(args.env)
    if rows:
        if args.package and any((c["cpus"], c["mem_mb"]) != PACKAGES[args.package] for c in rows):
            raise PaasError("Paket existing app tidak dapat diubah melalui rolling deploy.")
        if args.port is not None or args.expose is not None:
            raise PaasError("Port/expose hanya untuk deploy pertama.")
        rollout(api, args, app, rows, image, env)
        return
    package = args.package
    if package is None and not args.non_interactive and args.image is None:
        print("1. Small (0.5 CPU/256 MB)  2. Medium (1 CPU/512 MB)  3. Large (1.5 CPU/768 MB)")
        choice = input("Paket: ")
        package = {"1": "small", "2": "medium", "3": "large"}.get(choice, choice)
        if package not in PACKAGES:
            raise PaasError("Paket tidak valid.")
    package = package or "small"
    if args.env is None and not args.non_interactive and args.image is None:
        while input("Tambahkan env? (y/n): ").strip().lower() == "y":
            env.update(parse_env([input("KEY=VALUE: ")]))
    cpus, mem = PACKAGES[package]
    port = args.port if args.port is not None else 80
    if not 1 <= port <= 65535:
        raise PaasError("Port harus 1-65535.")
    check_capacity(api, mem, 1, args)
    api.create({"name": app, "image": image, "cpus": cpus, "mem_mb": mem,
                "ports": [{"port": port, "protocol": "tcp"}], "command": [],
                "env": env, "expose": args.expose or "internal"})
    print("Deployment berhasil.")


def env_command(api, args):
    app = valid_app(args.app)
    changes = parse_env(args.values)
    rows = fresh_group(api, app)
    if not rows:
        raise PaasError("Aplikasi tidak ditemukan.")
    if not changes:
        for c in rows:
            print(c["name"], "env keys:", ", ".join(sorted(c.get("env", {}))) or "(kosong)")
        return
    rollout(api, args, app, rows, env=changes)


def delete_command(api, args):
    name = valid_name(ask(args, "Nama aplikasi/container: ", args.app))
    rows = api.containers()
    targets = ([c for c in rows if c["name"] == name] if re.search(r"-r[0-9]+$", name)
               else group(rows, name))
    if not targets:
        print("Resource sudah tidak ada.")
        return
    if any(c["status"] in ("creating", "deleting") for c in targets):
        raise PaasError("Ada job aktif. Tunggu selesai.")
    approve(args, "Hapus " + ", ".join(c["name"] for c in targets) + "?")
    for c in reversed(targets):
        api.delete(c["name"])
    print("Penghapusan berhasil.")


def cleanup_host(api, args):
    name = valid_name(args.host)
    host = api.call("/hosts/" + name)
    if host["status"] != "error" or host["containers"] or host["stacks"]:
        raise PaasError("Hanya host error yang kosong boleh dibersihkan dengan command ini.")
    approve(args, f"Hapus container host error {name} beserta VM terkait?")
    api.job(api.call("/hosts/" + name, "DELETE"))
    print("Host error dibersihkan.")


def api_urls():
    return (
        os.environ.get("VDC_API_URL") or os.environ.get("VDC_API") or "http://127.0.0.1:36100",
        os.environ.get("VDC_CAAS_URL") or os.environ.get("VDC_CONTAINERS") or "http://127.0.0.1:8091",
    )


def routed_command(args):
    if args.action in ("deploy", "ensure"):
        if not args.app or not args.image:
            raise PaasError("Nama app dan image wajib diisi.")
        valid_routed_app(args.app)
        if args.replicas < 2:
            raise PaasError("Aplikasi routed memerlukan minimal dua replica.")
        cpus, mem = PACKAGES[args.package]
        cpus = args.cpus if args.cpus is not None else cpus
        mem = args.mem if args.mem is not None else mem
        command = [
            "ensure", args.app, args.image, "--port", str(args.port),
            "--replicas", str(args.replicas), "--mem", str(mem), "--cpus", str(cpus),
        ]
        if args.campus_port is not None:
            command.extend(["--campus-port", str(args.campus_port)])
        for item in args.env or []:
            command.extend(["--env", item])
        if args.allow_new_hosts:
            command.append("--allow-new-hosts")
        if args.check:
            command.append("--check")
        return command
    if args.action == "scale":
        app = valid_routed_app(ask(args, "Nama aplikasi: ", args.app))
        count = args.replicas if args.replicas is not None else args.count
        if count is None or count < 2:
            raise PaasError("Aplikasi routed memerlukan minimal dua replica.")
        if args.count is not None and args.replicas is not None and args.count != args.replicas:
            raise PaasError("Target replica berbeda antara argumen dan --replicas.")
        command = ["scale", app, str(count)]
        if args.yes:
            command.append("--yes")
        if args.allow_new_hosts:
            command.append("--allow-new-hosts")
        return command
    if args.action == "env":
        command = ["env", valid_routed_app(args.app), *(args.values or [])]
        if args.allow_new_hosts:
            command.append("--allow-new-hosts")
        return command
    if args.action == "logs":
        return ["logs", valid_routed_app(ask(args, "Nama aplikasi: ", args.app)),
                "--tail", str(args.tail)]
    if args.action == "delete":
        app = valid_routed_app(ask(args, "Nama aplikasi: ", args.app))
        approve(args, f"Hapus aplikasi routed {app} beserta router dan campus URL?")
        return ["delete", app]
    if args.action == "list":
        return ["list"] + (["--json"] if args.json else [])
    if args.action == "status":
        return ["status", valid_routed_app(args.app)]
    raise PaasError(f"Perintah routed tidak didukung: {args.action}")


def run_routed_command(args):
    command = [sys.executable, os.path.join(os.path.dirname(__file__), "router", "paasrouter.py"),
               *routed_command(args)]
    environment = os.environ.copy()
    if args.non_interactive:
        environment["PAAS_NON_INTERACTIVE"] = "1"
    if not environment.get("VDC_USER") or not environment.get("VDC_PASS"):
        if args.non_interactive:
            raise PaasError("Set VDC_USER dan VDC_PASS di environment.")
        environment["VDC_USER"] = environment.get("VDC_USER") or input("Username: ")
        environment["VDC_PASS"] = environment.get("VDC_PASS") or getpass.getpass("Password: ")
    if not environment.get("VDC_URL"):
        cloud_url, caas_url = api_urls()
        environment["VDC_API_URL"] = cloud_url
        environment["VDC_CAAS_URL"] = caas_url
    try:
        return subprocess.run(command, env=environment, check=False).returncode
    except OSError as exc:
        raise PaasError(f"Could not start routed PaaS CLI: {exc}") from exc


def make_parser():
    parser = argparse.ArgumentParser(description="PaaS CLI VDC (tenant)")
    sub = parser.add_subparsers(dest="action", required=True)

    def command(name, help_text):
        p = sub.add_parser(name, help=help_text)
        p.add_argument("--non-interactive", action="store_true", help="Tanpa prompt; wajib VDC_USER/VDC_PASS")
        p.add_argument("--yes", "-y", action="store_true", help="Setujui konfirmasi penghapusan")
        p.add_argument("--allow-new-hosts", action="store_true", help="Izinkan CaaS menambah host jika perlu")
        return p

    def app_deploy(name, help_text):
        p = command(name, help_text)
        p.add_argument("app", nargs="?")
        p.add_argument("image", nargs="?")
        p.add_argument("--package", choices=list(PACKAGES), default="small")
        p.add_argument("--mem", type=int)
        p.add_argument("--cpus", type=float)
        p.add_argument("--env", action="append", metavar="KEY=VALUE")
        p.add_argument("--port", type=int, default=80)
        p.add_argument("--replicas", type=int, default=2)
        p.add_argument("--campus-port", type=int)
        p.add_argument("--check", action="store_true", help="inspect current state without changing it")
        return p

    app_deploy("deploy", "Ensure a routed app and update its image")
    app_deploy("ensure", "Idempotently ensure app replicas, router and campus URL")
    p = command("scale", "Ubah jumlah replica")
    p.add_argument("app", nargs="?")
    p.add_argument("count", nargs="?", type=int)
    p.add_argument("--replicas", type=int)
    p = command("env", "Lihat nama env atau set KEY=VALUE pada semua replica")
    p.add_argument("app")
    p.add_argument("values", nargs="*", metavar="KEY=VALUE")
    p = command("status", "Show app URL, replica health and placement")
    p.add_argument("app")
    p = command("delete", "Hapus aplikasi atau satu replica")
    p.add_argument("app", nargs="?")
    p = command("logs", "Baca log aplikasi atau replica")
    p.add_argument("app", nargs="?")
    p.add_argument("--tail", type=int, default=50)
    p = command("list", "Daftar container dan live state")
    p.add_argument("--json", action="store_true", help="Output JSON tanpa nilai env untuk integrasi router/pipeline")
    command("info", "Resource host dan konfigurasi CaaS")
    command("history", "Riwayat job (tanpa log yang mungkin memuat env)")
    p = command("cleanup-host", "Bersihkan satu host error yang kosong")
    p.add_argument("host")
    return parser


def main(argv=None):
    args = make_parser().parse_args(argv)
    try:
        if args.action in {"deploy", "ensure", "scale", "env", "logs", "list", "status", "delete"}:
            return run_routed_command(args)
        timeout = int(os.environ.get("VDC_JOB_TIMEOUT", "1200"))
        if timeout < 1:
            raise PaasError("VDC_JOB_TIMEOUT harus positif.")
        cloud_url, caas_url = api_urls()
        api = API(cloud_url, caas_url, timeout)
        api.login(args.non_interactive)
        actions = {"deploy": deploy, "scale": scale_app, "env": env_command,
                   "delete": delete_command, "cleanup-host": cleanup_host}
        if args.action in actions:
            actions[args.action](api, args)
        elif args.action == "list":
            rows = api.containers(live=True)
            if args.json:
                fields = ("name", "image", "status", "state", "host", "address", "ports", "expose",
                          "mem_mb", "cpus")
                print(json.dumps([{k: c.get(k) for k in fields} for c in rows], indent=4))
            else:
                for c in rows:
                    print(f"Nama: {c['name']}\nImage: {c['image']}\nStatus: {c['status']}\n"
                          f"Docker state: {c.get('state', 'unknown')}\nHost: {c.get('host')}\n"
                          + "-" * 20)
        elif args.action == "info":
            print("=== HOST RESOURCES ===")
            print(json.dumps([{k: v for k, v in h.items() if k != "error"}
                              for h in api.hosts()], indent=4))
            print("=== CAAS CONFIGURATION ===")
            print(json.dumps(api.config(), indent=4))
        elif args.action == "history":
            print(json.dumps([{k: v for k, v in j.items() if k not in ("log", "error")}
                              for j in api.call("/jobs")], indent=4))
        elif args.action == "logs":
            name = valid_name(ask(args, "Nama aplikasi/container: ", args.app))
            rows = group(api.containers(), name)
            if not rows:
                raise PaasError("Aplikasi/container tidak ditemukan.")
            if not 1 <= args.tail <= 5000:
                raise PaasError("--tail harus 1-5000.")
            for c in rows:
                print("===", c["name"], "===")
                print(api.call(f"/{c['name']}/logs?tail={args.tail}")["logs"])
        return 0
    except (PaasError, ValueError, KeyError) as exc:
        print("Gagal:", exc if isinstance(exc, PaasError) else "Data atau response API tidak valid.",
              file=sys.stderr)
        return 1
    except (KeyboardInterrupt, EOFError):
        print("\nDihentikan. Jika job sudah dikirim, cek history.", file=sys.stderr)
        return 130


if __name__ == "__main__":
    sys.exit(main())
