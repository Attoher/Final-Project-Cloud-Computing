# placement.py - the hub's scheduler (hubctl place / sched / vm placement / tenant set policy).
# The hub decides where a guest goes, when it is created (hubctl vm add, under its lock). This
# module only asks it: a dry run (candidates), how a guest was placed, the policies, the log.
from .labhub import LabError, check, hub

HINTS_MAX = 4


def placement_args(group=None, hints=None, policy=None):
    """hubctl options for a placement request (values checked like hubctl does)"""
    args = []
    if policy:
        args += ["--policy", check("policy", policy)]
    if group:
        args += ["--group", check("group", group)]
    for k, v in (hints or {}).items():
        args += ["--hint", check("hint", f"{k}={v}", "hint")]
    return args


def parse(text):
    """hubctl place --explain / vm placement output -> dict"""
    d = dict(guest=None, time=None, policy=None, mode=None, builtin=None, plugin=None, choice=None,
             none=None, fallback=None, node=None, by=None, rank=[], skip=[])
    for line in text.splitlines():
        key, _, rest = line.partition(" ")
        rest = rest.strip()
        if key == "GUEST":
            parts = rest.split()
            d["guest"] = parts[0] if parts else None
            d["time"] = rest.partition("time=")[2] or None
        elif key in ("POLICY", "MODE", "PLUGIN", "CHOICE", "FALLBACK"):
            d[key.lower()] = rest or None
        elif key == "BUILTIN":
            d["builtin"] = None if rest in ("", "-") else rest
        elif key == "NONE":
            d["none"] = rest or "no reason given"
        elif key == "PLACE":
            node, _, by = rest.partition(" ")
            d["node"] = None if node == "-" else node
            d["by"] = by or None            # plugin | builtin | forced | none
        elif key == "RANK":
            f = rest.split()
            if len(f) >= 2:
                parts = {}
                for p in f[2:]:
                    k, _, v = p.partition("=")
                    try:
                        parts[k] = float(v)
                    except ValueError:
                        parts[k] = v
                try:
                    score = float(f[1])
                except ValueError:
                    score = None
                d["rank"].append(dict(node=f[0], score=score, parts=parts))
        elif key == "SKIP":
            node, _, reason = rest.partition(" ")
            d["skip"].append(dict(node=node, reason=reason))
    return d


def candidates(mem, cpus=1, disk=None, tenant=None, image=None, policy=None, group=None, hints=None):
    """where a guest would go now (books nothing)"""
    args = ["place", "--mem", check("num", mem, "mem"), "--cpus", check("num", cpus, "cpus")]
    if disk:
        args += ["--disk", check("size", disk, "disk")]
    if tenant:
        args += ["--tenant", check("name", tenant, "tenant")]
    if image:
        args += ["--image", check("name", image, "image")]
    args += placement_args(group, hints, policy) + ["--explain"]
    return parse(hub(*args))


def of_vm(name):
    """how a guest's node was chosen (None: placed before the hub kept records)"""
    out = hub("vm", "placement", check("name", name))
    if out.startswith("no placement record"):
        return None
    return parse(out)


def status():
    """hubctl sched list -> mode, default policy, timeout, plug-ins, tenant policies"""
    d = dict(mode=None, default=None, timeout_s=None, plugins=[], tenants={})
    section = None
    for line in hub("sched", "list").splitlines():
        f = line.split()
        if not f:
            continue
        if f[0] == "mode":
            d["mode"] = f[1]
        elif f[0] == "default":
            d["default"] = f[1]
        elif f[0] == "timeout":
            d["timeout_s"] = int(f[1].rstrip("s")) if f[1].rstrip("s").isdigit() else None
        elif f[0] == "plug-ins":
            section = "plugins"
        elif f[0] == "tenant":
            section = "tenants"
        elif section == "plugins" and line.startswith("  ") and f[0] != "(none)":
            d["plugins"].append(dict(name=f[0], file=f[1], executable="(not" not in line))
        elif section == "tenants" and line.startswith("  ") and len(f) >= 2:
            d["tenants"][f[0]] = f[1]
    return d


def log(n=50):
    """the last placement decisions (scheduler.log) as dicts"""
    out = []
    for line in hub("sched", "log", "-n", check("num", n, "n")).splitlines():
        f = line.split()
        if len(f) < 3 or "=" not in line:
            continue
        e = dict(time=f"{f[0]} {f[1]}", guest=f[2])
        for p in f[3:]:
            k, _, v = p.partition("=")
            e[k] = v.replace("_", " ") if k == "fallback" else v
        out.append(e)
    return out


def set_tenant_policy(tenant, policy):
    """policy for a tenant's guests; 'default' = SCHED_DEFAULT"""
    check("name", tenant, "tenant")
    if policy != "default":
        check("policy", policy)
    return hub("tenant", "set", tenant, "policy", policy).strip()


__all__ = ["LabError", "HINTS_MAX", "placement_args", "parse", "candidates", "of_vm", "status", "log",
           "set_tenant_policy"]
