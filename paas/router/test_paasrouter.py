import importlib.util
import os
import threading
import unittest
from unittest.mock import Mock, patch


SPEC = importlib.util.spec_from_file_location(
    "paasrouter",
    os.path.join(os.path.dirname(__file__), "paasrouter.py"),
)
paasrouter = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(paasrouter)


class PureHelperTest(unittest.TestCase):
    def test_router_name(self):
        self.assertEqual(paasrouter.router_name("demo"), "demo-router")

    def test_is_replica(self):
        self.assertTrue(paasrouter.is_replica("demo", "demo-12"))
        self.assertFalse(paasrouter.is_replica("demo", "demo-router"))

    def test_upstreams_conf(self):
        self.assertEqual(
            paasrouter.upstreams_conf(["10.0.0.2:8080", "10.0.0.3:8080"]),
            "server 10.0.0.2:8080 max_fails=1 fail_timeout=10s;\n"
            "server 10.0.0.3:8080 max_fails=1 fail_timeout=10s;\n",
        )

    def test_upstreams_conf_is_valid_when_empty(self):
        self.assertIn("127.0.0.1:9 down", paasrouter.upstreams_conf([]))

    def test_free_index_fills_gap(self):
        self.assertEqual(paasrouter.free_index("demo", ["demo", "demo-1", "demo-3"]), 2)

    def test_rate_between_ignores_counter_reset_and_status_request(self):
        self.assertIsNone(paasrouter.rate_between(((10, 1.0)), ((5, 2.0))))
        self.assertEqual(paasrouter.rate_between(((10, 1.0)), ((20, 2.0))), 9.0)


class PlacementApprovalTest(unittest.TestCase):
    def test_full_unused_group_host_does_not_bypass_new_host_approval(self):
        api = Mock()
        api.call.side_effect = [
            [
                {
                    "name": "ctr-1",
                    "status": "ready",
                    "free_mb": 32,
                    "placement": {"group": "paas-demo"},
                    "containers": [],
                    "stacks": [],
                }
            ],
            [],
            [
                {
                    "name": "ctr-1",
                    "status": "ready",
                    "free_mb": 32,
                    "placement": {"group": "paas-demo"},
                    "containers": [],
                    "stacks": [],
                }
            ],
        ]
        spec = {
            "placement_group": "paas-demo",
            "mem_mb": 64,
            "image": "nginx:alpine",
            "port": 80,
        }

        with self.assertRaisesRegex(paasrouter.Fail, "needs 1 new container host"):
            paasrouter.add_replicas(api, "demo", 1, spec, allow_new_hosts=False)

        self.assertFalse(any(call.args[0] == "POST" for call in api.call.call_args_list))


class FakeAddon:
    """the container service in memory, with its placement rules (pick_host, host_or_new)"""

    def __init__(self, max_hosts=2, quota_hosts=99, host_mb=768):
        self.max_hosts, self.quota_hosts, self.host_mb = max_hosts, quota_hosts, host_mb
        self.hosts, self.cs, self.lost, self.lock = {}, {}, set(), threading.RLock()
        self.fewest = None                       # the fewest answering replicas seen

    def free(self, h):
        return self.host_mb - sum(c["mem_mb"] for c in self.cs.values() if c["host"] == h)

    def add_host(self, group=None):
        if len(self.hosts) >= self.max_hosts:
            raise paasrouter.Fail(f"the tenant has the most hosts allowed ({self.max_hosts})")
        if len(self.hosts) >= self.quota_hosts:
            raise paasrouter.Fail("quota exceeded")
        name = next(f"ctr-{i}" for i in range(1, 99) if f"ctr-{i}" not in self.hosts)
        placement = {"group": group, "scheduler": dict(policy="spread", mode="active", by="plugin")} if group else {}
        self.hosts[name] = dict(name=name, status="ready", placement=placement, error=None, stacks=[])
        return name

    def create(self, b):
        group = (b.get("placement") or {}).get("group")
        used = {c["host"] for c in self.cs.values() if group and c["placement"].get("group") == group}
        fits = [n for n, h in self.hosts.items() if self.free(n) >= b["mem_mb"] and n not in used
                and (not group or h["placement"].get("group") == group)]
        host = min(fits, key=self.free) if fits else self.add_host(group)
        if "bad" in b["image"]:
            raise paasrouter.Fail("job container-create: manifest unknown")
        self.cs[b["name"]] = dict(b, host=host, status="running", address=host, env=b["env"],
                                  placement={"group": group} if group else {},
                                  ports=[{"port": b["ports"][0], "host_port": len(self.cs) + 20000}])

    def call(self, method, path, body=None, ok404=False):
        with self.lock:
            path = path.replace(paasrouter.ADDON, "")
            if path == "/tenant/vms?state=true":
                return [dict(name=n, state="shut off" if n in self.lost else "running") for n in self.hosts]
            if path == "/config":
                return dict(max_hosts=self.max_hosts)
            if method == "GET" and path == "/hosts":
                return [dict(h, free_mb=self.free(n), containers=[c for c in self.cs if self.cs[c]["host"] == n])
                        for n, h in self.hosts.items()]
            if method == "GET" and path == "":
                return [dict(c) for c in self.cs.values()]
            if method == "POST" and path == "":
                return self.create(body)
            if method == "DELETE" and path.startswith("/hosts/"):
                return self.hosts.pop(path[7:]) and None
            if method == "DELETE":
                self.cs.pop(path[1:], None)
                return None
            raise AssertionError(f"{method} {path}")

    def wait(self, answer, timeout=0):
        return answer

    def on(self, app="demo"):
        return [c["host"] for c in paasrouter.replicas_of(app, list(self.cs.values()))]


class SpreadTest(unittest.TestCase):
    SPEC = dict(image="app:1", command=[], env={}, cpus=0.25, mem_mb=64, port=80, placement_group="paas-demo")

    def setUp(self):
        def healthy(c, vms):
            return vms.get(c["host"]) == "running"

        def sync(api, app, cs=None, vms=None, exclude=()):
            up = [c for c in paasrouter.replicas_of(app, list(api.cs.values()))
                  if c["name"] not in exclude and c["host"] not in api.lost]
            api.fewest = len(up) if api.fewest is None else min(api.fewest, len(up))

        for name, value in (("healthy", healthy), ("sync", sync), ("log", lambda *_: None)):
            p = patch.object(paasrouter, name, value)
            p.start()
            self.addCleanup(p.stop)
        p = patch.object(paasrouter.time, "sleep")
        p.start()
        self.addCleanup(p.stop)

    def app(self, n, **kw):
        api = FakeAddon(**kw)
        self.assertEqual(len(paasrouter.add_replicas(api, "demo", n, self.SPEC, True)), n)
        api.create(dict(name="demo-router", image="nginx", env={}, mem_mb=64, ports=[80]))
        return api

    def test_first_replicas_get_different_hosts(self):
        self.assertEqual(len(set(self.app(2).on())), 2)

    def test_scales_past_the_number_of_hosts(self):
        api = self.app(2)
        paasrouter.scale(api, "demo", 8, allow_new_hosts=True)
        self.assertEqual(len(api.on()), 8)
        self.assertEqual(len(api.hosts), 2)

    def test_hosts_follow_up_and_down(self):
        api = self.app(1)
        self.assertEqual(len(api.hosts), 1)
        paasrouter.scale(api, "demo", 8, allow_new_hosts=True)
        self.assertEqual(len(api.hosts), 2)
        for n in range(7, 0, -1):
            paasrouter.scale(api, "demo", n, yes=True)
            if n >= 2:
                self.assertEqual(len(set(api.on())), 2)
        paasrouter.scale_down_hosts(api, keep=0)
        self.assertEqual(len(api.hosts), 1)

    def test_quota_smaller_than_max_hosts_shares_a_host(self):
        self.assertEqual(len(self.app(3, max_hosts=4, quota_hosts=2).on()), 3)

    def test_scale_without_approval_uses_existing_room_only(self):
        api = self.app(1, host_mb=256)            # the router and one replica: room for 2 more
        paasrouter.scale(api, "demo", 3)
        self.assertEqual(len(api.hosts), 1)
        with self.assertRaisesRegex(paasrouter.Fail, "allow-new-hosts"):
            paasrouter.scale(api, "demo", 4)

    def test_heal_replaces_replicas_of_a_lost_host(self):
        for n in (2, 8):
            with self.subTest(replicas=n):
                api = self.app(2)
                if n > 2:
                    paasrouter.scale(api, "demo", n, allow_new_hosts=True)
                router_host = api.cs["demo-router"]["host"]
                lost = next(h for h in api.hosts if h != router_host)
                api.lost.add(lost)
                real = api.call

                def call(method, path, body=None, ok404=False):
                    if method == "DELETE" and path.endswith("/hosts/" + lost):
                        api.lost.discard(lost)     # a new host may get the old name
                    return real(method, path, body, ok404)

                api.call = call
                self.assertTrue(paasrouter.heal(api, "demo"))
                self.assertEqual(len(api.on()), n)
                self.assertEqual(len(set(api.on())), 2)
                self.assertFalse(api.lost)

    def test_rollout_needs_no_extra_host_and_stays_spread(self):
        api = self.app(2)
        api.fewest = None
        paasrouter.rollout(api, "demo", "app:2")
        self.assertEqual({c["image"] for n, c in api.cs.items() if n != "demo-router"}, {"app:2"})
        self.assertEqual(len(api.on()), 2)
        self.assertEqual(len(set(api.on())), 2)
        self.assertEqual(len(api.hosts), 2)
        self.assertGreaterEqual(api.fewest, 2)

    def test_rollout_of_a_bad_image_keeps_the_old_replicas(self):
        api = self.app(3)
        before = sorted(api.cs)
        with self.assertRaisesRegex(paasrouter.Fail, "stopped after 0 of 3"):
            paasrouter.rollout(api, "demo", "app:bad")
        self.assertEqual(sorted(api.cs), before)



class ViaCampusTest(unittest.TestCase):
    """VDC_ROUTER_VIA=campus: run from a machine that can't reach the tenant's internal addresses"""

    VMS = {"ctr-1": "running"}

    def setUp(self):
        self.env("campus")
        p = patch.object(paasrouter.time, "sleep")
        p.start()
        self.addCleanup(p.stop)

    def env(self, value):
        p = patch.dict(os.environ, {"VDC_ROUTER_VIA": value})
        p.start()
        self.addCleanup(p.stop)

    @staticmethod
    def container(name="demo-1", state="running"):
        return dict(name=name, host="ctr-1", status="running", state=state, address="10.0.0.2",
                    ports=[{"port": 80, "host_port": 20000}], env={"ROUTER_KEY": "k"})

    def test_docker_state_counts_and_no_internal_address_is_used(self):
        with patch.object(paasrouter, "tcp_ok", side_effect=AssertionError("internal address used")):
            self.assertTrue(paasrouter.healthy(self.container(), self.VMS))
            for state in ("exited", "restarting", "unknown", None):
                self.assertFalse(paasrouter.healthy(self.container(state=state), self.VMS))
            self.assertFalse(paasrouter.healthy(self.container(), {"ctr-1": "shut off"}))

    def test_on_the_hub_the_port_is_still_checked(self):
        self.env("")
        for answer in (True, False):
            with patch.object(paasrouter, "tcp_ok", return_value=answer) as tcp:
                self.assertEqual(paasrouter.healthy(self.container(state="unknown"), self.VMS), answer)
                tcp.assert_called_once_with("10.0.0.2:20000")

    def test_live_state_is_asked_for_only_via_campus(self):
        api = Mock()
        paasrouter.containers(api)
        self.env("")
        paasrouter.containers(api)
        self.assertEqual([c.args[1] for c in api.call.call_args_list],
                         [paasrouter.ADDON + "?state=true", paasrouter.ADDON])

    def test_a_crash_loop_is_not_taken_for_answering(self):
        states = iter(["running", "restarting"] * 500)
        clock = iter(range(0, 10000, 2))
        with patch.object(paasrouter, "containers", lambda api: [self.container(state=next(states))]), \
                patch.object(paasrouter, "host_states", lambda api: self.VMS), \
                patch.object(paasrouter.time, "time", lambda: next(clock)):
            self.assertEqual(paasrouter.wait_answering(Mock(), ["demo-1"]), [])

    def test_a_steady_container_is_taken(self):
        with patch.object(paasrouter, "containers", lambda api: [self.container()]), \
                patch.object(paasrouter, "host_states", lambda api: self.VMS):
            self.assertEqual(paasrouter.wait_answering(Mock(), ["demo-1"]), ["demo-1"])

    def test_router_is_reached_at_its_campus_port_and_may_still_be_starting(self):
        api = Mock()
        api.call.return_value = [{"target": "ctr-1", "port": 20000, "connect": "lab-pc.example:47100"}]
        answer = Mock()
        answer.__enter__ = lambda s: Mock(read=lambda: b"ok")
        answer.__exit__ = lambda *a: False
        with patch.object(paasrouter.urllib.request, "urlopen",
                          side_effect=[paasrouter.urllib.error.URLError("refused"), answer]) as urlopen:
            self.assertEqual(paasrouter.router_http(api, self.container("demo-router"), "GET", "/x"), "ok")
        self.assertEqual({c.args[0].full_url for c in urlopen.call_args_list}, {"http://lab-pc.example:47100/x"})

    def test_router_without_campus_port_says_so(self):
        api = Mock()
        api.call.return_value = []
        with self.assertRaisesRegex(paasrouter.Fail, "no campus port"):
            paasrouter.router_http(api, self.container("demo-router"), "GET", "/x")


if __name__ == "__main__":
    unittest.main()
