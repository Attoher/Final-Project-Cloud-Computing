import base64
import hashlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import unittest
import urllib.parse
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer


IAC = os.path.abspath(os.path.join(os.path.dirname(__file__), ".."))
ROOT = os.path.dirname(IAC)
PLAYBOOK = os.path.join(IAC, "paas-infra", "site.yml")
SECRET = "fixture-password-not-for-logs"


class FixtureState:
    def __init__(self, web_port, job_state="finished", containers=None):
        self.web_port = web_port
        self.job_state = job_state
        self.containers = containers or []
        self.creates = 0
        self.jobs = {}
        self.hosts = []
        self.ports = []
        self.router_key = None
        self.upstreams = ""
        self.tenant_keys = []
        self.tenant_vms = []
        self.cloud_jobs = {}
        self.cloud_job_number = 0


class ApiHandler(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def respond(self, status, value):
        data = json.dumps(value).encode()
        self.send_response(status)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(data)))
        self.end_headers()
        self.wfile.write(data)

    def do_POST(self):
        length = int(self.headers.get("Content-Length", "0"))
        raw = self.rfile.read(length).decode()
        path = urllib.parse.urlsplit(self.path).path
        if path == "/auth/token":
            credentials = urllib.parse.parse_qs(raw)
            if credentials.get("username") != ["test-tenant"] or credentials.get("password") != [SECRET]:
                return self.respond(401, {"detail": "bad credentials"})
            return self.respond(200, {"access_token": "fixture-token"})
        if self.headers.get("Authorization") != "Bearer fixture-token":
            return self.respond(401, {"detail": "not authenticated"})

        payload = json.loads(raw)
        if path == "/tenant/keys":
            key = payload["key"]
            fingerprint = "SHA256:" + base64.b64encode(
                hashlib.sha256(base64.b64decode(key.split()[1])).digest()
            ).decode().rstrip("=")
            existing = next(
                (row for row in self.server.state.tenant_keys if row["fingerprint"] == fingerprint),
                None,
            )
            if existing:
                return self.respond(409, {"detail": "key already exists"})
            row = {
                "id": f"fixture-key-{len(self.server.state.tenant_keys) + 1}",
                "fingerprint": fingerprint,
                "comment": key.split()[-1],
            }
            self.server.state.tenant_keys.append(row)
            return self.respond(201, row)
        if path == "/tenant/vms":
            name = payload["name"]
            if any(row["name"] == name for row in self.server.state.tenant_vms):
                return self.respond(409, {"detail": "VM already exists"})
            self.server.state.tenant_vms.append({
                "name": name,
                "flavor": payload["flavor"],
                "image": payload["image"],
                "status": "active",
                "state": "running",
                "ip": "192.0.2.10",
                "ssh": None,
            })
            self.server.state.cloud_job_number += 1
            job_id = f"fixture-cloud-job-{self.server.state.cloud_job_number}"
            self.server.state.cloud_jobs[job_id] = {
                "id": job_id, "kind": "vm-create", "target": name,
                "state": "finished", "error": None,
            }
            return self.respond(202, {
                "job": job_id,
                "status_url": f"/tenant/jobs/{job_id}",
            })
        if path == "/tenant/ports":
            port = {
                **payload,
                "campus_port": payload.get("campus_port", 47100),
                "connect": f"127.0.0.1:{self.server.state.web_port}",
            }
            self.server.state.ports = [
                row for row in self.server.state.ports
                if row["campus_port"] != port["campus_port"]
            ]
            self.server.state.ports.append(port)
            return self.respond(201, port)
        if path != "/addon/containers":
            return self.respond(404, {"detail": "not found"})
        if not payload.get("ports") or not isinstance(payload["ports"][0], int):
            return self.respond(422, {"detail": "ports must be a JSON integer"})

        self.server.state.creates += 1
        job_id = f"fixture-job-{self.server.state.creates}"
        self.server.state.jobs[job_id] = self.server.state.job_state
        placement = payload.get("placement") or {}
        group = placement.get("group")
        if group:
            host_name = f"ctr-{self.server.state.creates}"
            scheduler = {"policy": "spread", "mode": "active", "by": "plugin"}
            host_placement = {"group": group, "scheduler": scheduler}
        else:
            host_name = "ctr-router"
            host_placement = {}
        host = next((h for h in self.server.state.hosts if h["name"] == host_name), None)
        if not host:
            host = {
                "name": host_name, "status": "ready", "containers": [], "stacks": [],
                "placement": host_placement,
            }
            self.server.state.hosts.append(host)
        if payload["name"].endswith("-router"):
            self.server.state.router_key = payload.get("env", {}).get("ROUTER_KEY")
            router_script = " ".join(payload.get("command", []))
            match = re.search(
                r"echo ([A-Za-z0-9+/=]+) \| base64 -d > /var/lib/__router/upstreams.conf",
                router_script,
            )
            if match:
                self.server.state.upstreams = base64.b64decode(match.group(1)).decode()
        row = {
            "name": payload["name"],
            "host": host_name,
            "image": payload["image"],
            "command": payload.get("command", []),
            "env": payload.get("env", {}),
            "cpus": float(payload["cpus"]),
            "mem_mb": int(payload["mem_mb"]),
            "expose": payload["expose"],
            "placement": {"group": group} if group else {},
            "ports": [{
                "port": int(payload["ports"][0]),
                "protocol": "tcp",
                "host_port": self.server.state.web_port,
            }],
            "status": "running" if self.server.state.job_state == "finished" else "error",
            "state": "running" if self.server.state.job_state == "finished" else "exited",
            "address": "127.0.0.1",
        }
        self.server.state.containers.append(row)
        host["containers"].append(payload["name"])
        return self.respond(202, {
            "job": job_id,
            "status_url": f"/addon/containers/jobs/{job_id}",
        })

    def do_GET(self):
        path = urllib.parse.urlsplit(self.path).path
        if path == "/tenant/keys":
            if self.headers.get("Authorization") != "Bearer fixture-token":
                return self.respond(401, {"detail": "not authenticated"})
            return self.respond(200, self.server.state.tenant_keys)
        if path == "/tenant/vms":
            if self.headers.get("Authorization") != "Bearer fixture-token":
                return self.respond(401, {"detail": "not authenticated"})
            host_vms = [
                {
                    "name": host["name"],
                    "flavor": "medium",
                    "image": "alpine",
                    "status": "active",
                    "state": "running",
                    "ip": "192.0.2.20",
                    "ssh": None,
                }
                for host in self.server.state.hosts
            ]
            return self.respond(200, self.server.state.tenant_vms + host_vms)
        if path.startswith("/tenant/jobs/"):
            job_id = path.rsplit("/", 1)[1]
            return self.respond(200, self.server.state.cloud_jobs.get(job_id, {
                "id": job_id, "kind": "unknown", "target": "unknown",
                "state": "unknown", "error": None,
            }))
        if path in ("/addon/containers", "/addon/containers/jobs"):
            if self.headers.get("Authorization") != "Bearer fixture-token":
                return self.respond(401, {"detail": "not authenticated"})
            return self.respond(200, self.server.state.containers)
        if path == "/addon/containers" and urllib.parse.urlsplit(self.path).query:
            return self.respond(200, self.server.state.containers)
        if path.startswith("/addon/containers/jobs/"):
            if self.headers.get("Authorization") != "Bearer fixture-token":
                return self.respond(401, {"detail": "not authenticated"})
            job_id = path.rsplit("/", 1)[1]
            return self.respond(200, {
                "id": job_id,
                "state": self.server.state.jobs[job_id],
                "kind": "create",
                "target": "fixture-container",
                "error": "fixture job failure" if self.server.state.job_state == "failed" else None,
                "result": {"placement": {"policy": "spread", "mode": "active", "by": "plugin"}},
            })
        if path == "/addon/containers/hosts":
            if self.headers.get("Authorization") != "Bearer fixture-token":
                return self.respond(401, {"detail": "not authenticated"})
            return self.respond(200, self.server.state.hosts)
        if path == "/addon/containers/config":
            return self.respond(200, {"max_hosts": 4})
        if path.startswith("/addon/containers/"):
            name = path.rsplit("/", 1)[1]
            row = next((c for c in self.server.state.containers if c["name"] == name), None)
            return self.respond(200, row or {})
        if path == "/tenant/vms":
            return self.respond(200, [
                {"name": host["name"], "state": "running"} for host in self.server.state.hosts
            ])
        if path == "/tenant/ports":
            return self.respond(200, self.server.state.ports)
        return self.respond(404, {"detail": "not found"})

    def do_DELETE(self):
        if self.headers.get("Authorization") != "Bearer fixture-token":
            return self.respond(401, {"detail": "not authenticated"})
        path = urllib.parse.urlsplit(self.path).path
        if path.startswith("/tenant/keys/"):
            key_id = path.rsplit("/", 1)[1]
            self.server.state.tenant_keys = [
                row for row in self.server.state.tenant_keys if row["id"] != key_id
            ]
            return self.respond(200, {})
        if path.startswith("/tenant/vms/"):
            name = path.rsplit("/", 1)[1]
            self.server.state.tenant_vms = [
                row for row in self.server.state.tenant_vms if row["name"] != name
            ]
            self.server.state.cloud_job_number += 1
            job_id = f"fixture-cloud-job-{self.server.state.cloud_job_number}"
            self.server.state.cloud_jobs[job_id] = {
                "id": job_id, "kind": "vm-delete", "target": name,
                "state": "finished", "error": None,
            }
            return self.respond(202, {
                "job": job_id,
                "status_url": f"/tenant/jobs/{job_id}",
            })
        if path.startswith("/tenant/ports/"):
            port = int(path.rsplit("/", 1)[1])
            self.server.state.ports = [
                row for row in self.server.state.ports if row["campus_port"] != port
            ]
            return self.respond(200, {})
        if path.startswith("/addon/containers/hosts/"):
            host = path.rsplit("/", 1)[1]
            self.server.state.hosts = [h for h in self.server.state.hosts if h["name"] != host]
            self.server.state.jobs["delete-host-job"] = "finished"
            return self.respond(202, {
                "job": "delete-host-job",
                "status_url": "/addon/containers/jobs/delete-host-job",
            })
        if path.startswith("/addon/containers/"):
            name = path.rsplit("/", 1)[1]
            self.server.state.containers = [
                c for c in self.server.state.containers if c["name"] != name
            ]
            for host in self.server.state.hosts:
                host["containers"] = [c for c in host["containers"] if c != name]
            self.server.state.jobs["delete-container-job"] = "finished"
            return self.respond(202, {
                "job": "delete-container-job",
                "status_url": "/addon/containers/jobs/delete-container-job",
            })
        return self.respond(404, {"detail": "not found"})


class WebHandler(BaseHTTPRequestHandler):
    def log_message(self, *_):
        pass

    def do_GET(self):
        if self.path == "/__router/status":
            if self.headers.get("X-Router-Key") != self.server.state.router_key:
                self.send_response(403)
                self.end_headers()
                return
            body = b"Active connections: 1\nserver accepts handled requests\n1 1 1\nReading: 0 Writing: 1 Waiting: 0\n"
            self.send_response(200)
            self.send_header("Content-Length", str(len(body)))
            self.end_headers()
            self.wfile.write(body)
            return
        if self.path.startswith("/__router/"):
            return self.send_response(404)
        if not self.server.state.upstreams:
            return self.send_response(503)
        body = b"Hostname: fixture-app\n"
        self.send_response(200)
        self.send_header("Content-Type", "text/plain")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)

    def do_PUT(self):
        length = int(self.headers.get("Content-Length", "0"))
        body = self.rfile.read(length).decode()
        if self.headers.get("X-Router-Key") != self.server.state.router_key:
            return self.send_response(403)
        self.server.state.upstreams = body
        self.send_response(200)
        self.end_headers()


class PaaSInfraIntegrationTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.ansible_playbook = shutil.which("ansible-playbook")
        if not cls.ansible_playbook:
            raise unittest.SkipTest("ansible-playbook is required for PaaS IaC integration tests")

    def setUp(self):
        self.web_server = ThreadingHTTPServer(("127.0.0.1", 0), WebHandler)
        self.state = FixtureState(self.web_server.server_address[1])
        self.web_server.state = self.state
        self.web_thread = threading.Thread(target=self.web_server.serve_forever, daemon=True)
        self.web_thread.start()
        self.api_server = ThreadingHTTPServer(("127.0.0.1", 0), ApiHandler)
        self.api_server.state = self.state
        self.api_thread = threading.Thread(target=self.api_server.serve_forever, daemon=True)
        self.api_thread.start()

    def tearDown(self):
        self.api_server.shutdown()
        self.api_server.server_close()
        self.web_server.shutdown()
        self.web_server.server_close()
        self.api_thread.join(timeout=2)
        self.web_thread.join(timeout=2)

    def env(self):
        result = os.environ.copy()
        for key in ("VDC_URL", "VDC_API_URL", "VDC_CAAS_URL", "PAAS_NON_INTERACTIVE"):
            result.pop(key, None)
        result.update({
            "VDC_API": f"http://127.0.0.1:{self.api_server.server_address[1]}",
            "VDC_CONTAINERS": f"http://127.0.0.1:{self.api_server.server_address[1]}",
            "VDC_USER": "test-tenant",
            "VDC_PASS": SECRET,
            "VDC_PREFIX": "test-",
            "PAAS_BOOTSTRAP_CAMPUS_PORT": "47100",
            "PAAS_ALLOW_NEW_HOSTS": "true",
        })
        return result

    def run_playbook(self, *args, filename="site.yml"):
        return subprocess.run(
            [self.ansible_playbook, os.path.join(os.path.dirname(PLAYBOOK), filename), *args],
            cwd=IAC,
            env=self.env(),
            capture_output=True,
            text=True,
            timeout=60,
        )

    def run_cli(self, *args):
        return subprocess.run(
            [sys.executable, os.path.join(ROOT, "paas", "paas.py"), *args],
            cwd=ROOT,
            env=self.env(),
            capture_output=True,
            text=True,
            timeout=60,
        )

    def prepare_operator_workspace(self, directory):
        project = os.path.join(directory, "project")
        iac_copy = os.path.join(project, "iac-lab")
        os.makedirs(iac_copy)
        shutil.copytree(
            os.path.join(IAC, "paas-infra"),
            os.path.join(iac_copy, "paas-infra"),
            ignore=shutil.ignore_patterns("__pycache__", "*.pyc", ".vdc-state.json"),
        )
        for filename in ("vdc.py", "vdc_api.py"):
            shutil.copy2(os.path.join(IAC, filename), os.path.join(iac_copy, filename))
        shutil.copytree(
            os.path.join(ROOT, "paas"),
            os.path.join(project, "paas"),
            ignore=shutil.ignore_patterns("__pycache__", "*.pyc"),
        )

        home = os.path.join(directory, "home")
        ssh_directory = os.path.join(home, ".ssh")
        os.makedirs(ssh_directory)
        key_blob = base64.b64encode(b"fixture-public-key").decode()
        with open(os.path.join(ssh_directory, "id_ed25519.pub"), "w", encoding="utf-8") as key_file:
            key_file.write(f"ssh-ed25519 {key_blob} idempotence-fixture\n")
        environment = self.env()
        environment["HOME"] = home
        operator = os.path.join(iac_copy, "paas-infra", "operator.sh")
        state_file = os.path.join(iac_copy, "paas-infra", ".vdc-state.json")
        return operator, environment, state_file

    def test_operator_apply_then_rerun_is_clean_for_full_paas_state(self):
        repository_state = os.path.join(IAC, "paas-infra", ".vdc-state.json")
        original_repository_state = None
        if os.path.exists(repository_state):
            with open(repository_state, "rb") as state_file:
                original_repository_state = state_file.read()
        with tempfile.TemporaryDirectory(prefix="paas-operator-idempotence-") as directory:
            operator, environment, state_file = self.prepare_operator_workspace(directory)

            applied = subprocess.run(
                [operator, "apply"],
                cwd=os.path.dirname(operator),
                env=environment,
                capture_output=True,
                text=True,
                timeout=90,
            )
            self.assertEqual(applied.returncode, 0, applied.stdout + applied.stderr)
            self.assertTrue(os.path.isfile(state_file))
            self.assertEqual(len(self.state.tenant_keys), 1)
            self.assertEqual(self.state.creates, 3)
            self.assertEqual(len(self.state.ports), 1)
            self.assertEqual(self.state.ports[0]["campus_port"], 47100)

            rerun = subprocess.run(
                [operator, "rerun"],
                cwd=os.path.dirname(operator),
                env=environment,
                capture_output=True,
                text=True,
                timeout=90,
            )
            self.assertEqual(rerun.returncode, 0, rerun.stdout + rerun.stderr)
            self.assertIn("no changes: the tenant matches the file", rerun.stdout)
            self.assertIn("changed=0", rerun.stdout)
            self.assertEqual(len(self.state.tenant_keys), 1)
            self.assertEqual(self.state.creates, 3)
            self.assertEqual(len(self.state.containers), 3)
            self.assertEqual(
                {container["name"] for container in self.state.containers},
                {"test-paas-smoke-1", "test-paas-smoke-2", "test-paas-smoke-router"},
            )
            self.assertEqual(len(self.state.ports), 1)
            self.assertEqual(self.state.ports[0]["campus_port"], 47100)

        if original_repository_state is None:
            self.assertFalse(os.path.exists(repository_state))
        else:
            with open(repository_state, "rb") as state_file:
                self.assertEqual(state_file.read(), original_repository_state)

    def test_deploy_cli_creates_router_and_returns_fixed_campus_url(self):
        args = [
            "deploy", "demo", "nginx:alpine", "--replicas", "2",
            "--campus-port", "47100", "--allow-new-hosts", "--non-interactive",
        ]
        first = self.run_cli(*args)
        self.assertEqual(first.returncode, 0, first.stdout + first.stderr)
        self.assertIn("URL http://127.0.0.1:", first.stdout)
        self.assertIn("Changed: yes", first.stdout)
        self.assertEqual(
            {container["name"] for container in self.state.containers},
            {"demo-1", "demo-2", "demo-router"},
        )

        second = self.run_cli(*args)
        self.assertEqual(second.returncode, 0, second.stdout + second.stderr)
        self.assertIn("Changed: no", second.stdout)
        self.assertEqual(self.state.creates, 3)

    def test_empty_tenant_create_http_smoke_and_idempotent_rerun(self):
        first = self.run_playbook()
        self.assertEqual(first.returncode, 0, first.stdout + first.stderr)
        self.assertEqual(self.state.creates, 3)
        endpoint = f"127.0.0.1:{self.state.web_port}"
        self.assertGreaterEqual(self.state.upstreams.count(endpoint), 2)

        smoke = self.run_playbook(filename="smoke.yml")
        self.assertEqual(smoke.returncode, 0, smoke.stdout + smoke.stderr)

        checked = self.run_playbook("--check", "--diff")
        self.assertEqual(checked.returncode, 0, checked.stdout + checked.stderr)
        self.assertIn("changed=0", checked.stdout)

        second = self.run_playbook()
        self.assertEqual(second.returncode, 0, second.stdout + second.stderr)
        self.assertIn("changed=0", second.stdout)
        self.assertEqual(self.state.creates, 3)

    def test_check_mode_reports_create_without_mutating_caas(self):
        checked = self.run_playbook("--check", "--diff")
        self.assertEqual(checked.returncode, 0, checked.stdout + checked.stderr)
        self.assertIn("changed=1", checked.stdout)
        self.assertEqual(self.state.creates, 0)

    def test_failed_caas_job_fails_playbook_without_leaking_credentials(self):
        self.state.job_state = "failed"
        failed = self.run_playbook()
        self.assertNotEqual(failed.returncode, 0)
        self.assertNotIn(SECRET, failed.stdout + failed.stderr)
        self.assertEqual(self.state.creates, 2)

    def test_guarded_destroy_removes_container_and_empty_host_for_rebuild(self):
        applied = self.run_playbook()
        self.assertEqual(applied.returncode, 0, applied.stdout + applied.stderr)
        env = self.env()
        env["PAAS_DESTROY_APPROVED"] = "yes"
        destroyed = subprocess.run(
            [self.ansible_playbook, os.path.join(os.path.dirname(PLAYBOOK), "destroy.yml")],
            cwd=IAC,
            env=env,
            capture_output=True,
            text=True,
            timeout=60,
        )
        self.assertEqual(destroyed.returncode, 0, destroyed.stdout + destroyed.stderr)
        self.assertEqual(self.state.containers, [])
        self.assertEqual(self.state.hosts, [])

        rebuilt = self.run_playbook()
        self.assertEqual(rebuilt.returncode, 0, rebuilt.stdout + rebuilt.stderr)
        self.assertEqual(self.state.creates, 6)


if __name__ == "__main__":
    unittest.main()
