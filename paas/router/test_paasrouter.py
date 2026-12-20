import importlib.util
import os
import unittest
from unittest.mock import Mock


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


if __name__ == "__main__":
    unittest.main()
