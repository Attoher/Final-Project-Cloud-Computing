#!/usr/bin/env python3
"""Check the PaaS control plane: Cloud API login, CaaS add-on, hosts, and jobs."""
import json
import os
import sys
import urllib.parse
import urllib.request


def call(url, token=None, timeout=10):
    req = urllib.request.Request(url)
    if token:
        req.add_header("Authorization", "Bearer " + token)
    with urllib.request.urlopen(req, timeout=timeout) as response:
        return json.loads(response.read().decode())


def main():
    api = os.environ.get("VDC_API", "http://127.0.0.1:36100").rstrip("/")
    containers = os.environ.get("VDC_CONTAINERS", "http://127.0.0.1:8091").rstrip("/")
    user = os.environ.get("VDC_USER")
    password = os.environ.get("VDC_PASS")
    if not user or not password:
        print(json.dumps({"ok": False, "error": "set VDC_USER and VDC_PASS"}))
        return 2

    try:
        body = urllib.parse.urlencode({"username": user, "password": password}).encode()
        with urllib.request.urlopen(api + "/auth/token", data=body, timeout=10) as response:
            token = json.loads(response.read().decode())["access_token"]

        hosts = call(containers + "/addon/containers/hosts", token)
        service = call(containers + "/addon/containers", token)
        result = {
            "ok": True,
            "api": api,
            "containers": containers,
            "tenant": user,
            "hosts": len(hosts),
            "host_states": sorted(set(h.get("status", "unknown") for h in hosts)),
            "containers_count": len(service),
        }
        print(json.dumps(result))
        return 0
    except Exception as error:
        print(json.dumps({"ok": False, "error": str(error)}))
        return 1


if __name__ == "__main__":
    raise SystemExit(main())
