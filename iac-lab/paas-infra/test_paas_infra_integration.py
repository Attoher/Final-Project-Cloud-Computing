import json
import os
import shutil
import subprocess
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
        if self.path == "/auth/token":
            credentials = urllib.parse.parse_qs(raw)
            if credentials.get("username") != ["test-tenant"] or credentials.get("password") != [SECRET]:
                return self.respond(401, {"detail": "bad credentials"})
            return self.respond(200, {"access_token": "fixture-token"})
        if self.path != "/addon/containers":
            return self.respond(404, {"detail": "not found"})
        if self.headers.get("Authorization") != "Bearer fixture-token":
            return self.respond(401, {"detail": "not authenticated"})

        payload = json.loads(raw)
        if not payload.get("ports") or not isinstance(payload["ports"][0], int):
            return self.respond(422, {"detail": "ports must be a JSON integer"})
        self.server.state.creates += 1
        self.server.state.jobs["fixture-job"] = self.server.state.job_state
        if not self.server.state.hosts:
            self.server.state.hosts.append({
                "name": "ctr-test-1",
                "status": "ready",
                "containers": [],
                "stacks": [],
            })
        self.server.state.containers.append({
            "name": payload["name"],
            "host": "ctr-test-1",
            "image": payload["image"],
            "cpus": float(payload["cpus"]),
            "mem_mb": int(payload["mem_mb"]),
            "expose": payload["expose"],
            "ports": [{
                "port": int(payload["ports"][0]),
                "protocol": "tcp",
                "host_port": self.server.state.web_port,
            }],
            "status": "running" if self.server.state.job_state == "finished" else "error",
            "state": "running" if self.server.state.job_state == "finished" else "exited",
            "address": "127.0.0.1",
        })
        self.server.state.hosts[0]["containers"].append(payload["name"])
        return self.respond(202, {"job": "fixture-job", "status_url": "/addon/containers/jobs/fixture-job"})

    def do_GET(self):
        if self.path == "/addon/containers?state=true" or self.path == "/addon/containers":
            if self.headers.get("Authorization") != "Bearer fixture-token":
                return self.respond(401, {"detail": "not authenticated"})
            return self.respond(200, self.server.state.containers)
        if self.path == "/addon/containers/jobs/fixture-job":
            if self.headers.get("Authorization") != "Bearer fixture-token":
                return self.respond(401, {"detail": "not authenticated"})
            return self.respond(200, {"id": "fixture-job", "state": self.server.state.jobs["fixture-job"]})
        if self.path.startswith("/addon/containers/jobs/"):
            job_id = self.path.rsplit("/", 1)[1]
            return self.respond(200, {"id": job_id, "state": self.server.state.jobs[job_id]})
        if self.path == "/addon/containers/hosts":
            if self.headers.get("Authorization") != "Bearer fixture-token":
                return self.respond(401, {"detail": "not authenticated"})
            return self.respond(200, self.server.state.hosts)
        return self.respond(404, {"detail": "not found"})

    def do_DELETE(self):
        if self.headers.get("Authorization") != "Bearer fixture-token":
            return self.respond(401, {"detail": "not authenticated"})
        if self.path.startswith("/addon/containers/hosts/"):
            host = self.path.rsplit("/", 1)[1]
            self.server.state.hosts = [h for h in self.server.state.hosts if h["name"] != host]
            self.server.state.jobs["delete-host-job"] = "finished"
            return self.respond(202, {
                "job": "delete-host-job",
                "status_url": "/addon/containers/jobs/delete-host-job",
            })
        if self.path.startswith("/addon/containers/"):
            name = self.path.rsplit("/", 1)[1]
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
        body = b"Hostname: fixture-app\n"
        self.send_response(200)
        self.send_header("Content-Type", "text/plain")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


class PaaSInfraIntegrationTest(unittest.TestCase):
    @classmethod
    def setUpClass(cls):
        cls.ansible_playbook = shutil.which("ansible-playbook")
        if not cls.ansible_playbook:
            raise unittest.SkipTest("ansible-playbook is required for PaaS IaC integration tests")

    def setUp(self):
        self.web_server = ThreadingHTTPServer(("127.0.0.1", 0), WebHandler)
        self.web_thread = threading.Thread(target=self.web_server.serve_forever, daemon=True)
        self.web_thread.start()
        self.state = FixtureState(self.web_server.server_address[1])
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
        result.update({
            "VDC_API": f"http://127.0.0.1:{self.api_server.server_address[1]}",
            "VDC_CONTAINERS": f"http://127.0.0.1:{self.api_server.server_address[1]}",
            "VDC_USER": "test-tenant",
            "VDC_PASS": SECRET,
            "VDC_PREFIX": "test-",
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

    def test_empty_tenant_create_http_smoke_and_idempotent_rerun(self):
        first = self.run_playbook()
        self.assertEqual(first.returncode, 0, first.stdout + first.stderr)
        self.assertEqual(self.state.creates, 1)

        smoke = self.run_playbook(filename="smoke.yml")
        self.assertEqual(smoke.returncode, 0, smoke.stdout + smoke.stderr)

        second = self.run_playbook()
        self.assertEqual(second.returncode, 0, second.stdout + second.stderr)
        self.assertIn("changed=0", second.stdout)
        self.assertEqual(self.state.creates, 1)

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
        self.assertEqual(self.state.creates, 1)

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
        self.assertEqual(self.state.creates, 2)


if __name__ == "__main__":
    unittest.main()
