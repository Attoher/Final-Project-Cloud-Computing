import importlib.util
import os
import unittest
from unittest.mock import Mock, patch


SPEC = importlib.util.spec_from_file_location("paas_cli", os.path.join(os.path.dirname(__file__), "paas.py"))
paas = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(paas)


class LoginTest(unittest.TestCase):
    @patch("urllib.request.build_opener")
    def test_login_uses_environment_credentials_and_api(self, build_opener):
        class Response:
            def __enter__(self):
                return self

            def __exit__(self, *args):
                return False

            def read(self):
                return b'{"access_token":"test-token"}'

        opener = Mock()
        opener.open.side_effect = [
            Response(),
            type("MeResponse", (Response,), {
                "read": lambda self: b'{"role":"consumer","tenant":"test"}'
            })(),
        ]
        build_opener.return_value = opener
        with patch.dict(os.environ, {"VDC_API": "http://caas.local:36100", "VDC_USER": "tenant",
                                     "VDC_PASS": "secret"}, clear=True):
            api = paas.API(*paas.api_urls())
            api.login(non_interactive=True)

        self.assertEqual(api.token, "test-token")
        request_url = opener.open.call_args_list[0].args[0].full_url
        self.assertEqual(request_url, "http://caas.local:36100/auth/token")


class EndpointConfigTest(unittest.TestCase):
    def test_repository_endpoint_names_remain_supported(self):
        with patch.dict(os.environ, {
            "VDC_API": "https://cloud.example",
            "VDC_CONTAINERS": "https://caas.example",
        }, clear=True):
            self.assertEqual(
                paas.api_urls(),
                ("https://cloud.example", "https://caas.example"),
            )

    def test_final_cli_endpoint_names_take_precedence(self):
        with patch.dict(os.environ, {
            "VDC_API_URL": "https://new-cloud.example",
            "VDC_CAAS_URL": "https://new-caas.example",
            "VDC_API": "https://old-cloud.example",
            "VDC_CONTAINERS": "https://old-caas.example",
        }, clear=True):
            self.assertEqual(
                paas.api_urls(),
                ("https://new-cloud.example", "https://new-caas.example"),
            )


class ParserTest(unittest.TestCase):
    def test_delete_is_non_interactive_and_requires_explicit_approval(self):
        args = paas.make_parser().parse_args(["delete", "demo", "--non-interactive", "--yes"])
        self.assertTrue(args.yes)
        self.assertTrue(args.non_interactive)
        self.assertEqual(args.app, "demo")

    def test_scale_requires_replicas(self):
        args = paas.make_parser().parse_args(["scale", "demo", "--replicas", "3"])
        self.assertEqual(args.replicas, 3)

    def test_deploy_ensures_router_and_fixed_campus_url(self):
        args = paas.make_parser().parse_args([
            "deploy", "demo", "nginx:alpine", "--port", "8080", "--replicas", "3",
            "--mem", "128", "--cpus", "0.5", "--campus-port", "47100",
            "--allow-new-hosts", "--env", "MODE=demo",
        ])
        self.assertEqual(
            paas.routed_command(args),
            [
                "ensure", "demo", "nginx:alpine", "--port", "8080", "--replicas", "3",
                "--mem", "128", "--cpus", "0.5", "--campus-port", "47100",
                "--env", "MODE=demo", "--allow-new-hosts",
            ],
        )

    @patch("subprocess.run")
    def test_routed_cli_uses_split_tenant_api_endpoints(self, run):
        run.return_value.returncode = 0
        args = paas.make_parser().parse_args([
            "ensure", "demo", "nginx:alpine", "--non-interactive",
        ])
        with patch.dict(os.environ, {
            "VDC_API_URL": "https://cloud.example",
            "VDC_CAAS_URL": "https://caas.example",
            "VDC_USER": "tenant",
            "VDC_PASS": "secret",
        }, clear=True):
            self.assertEqual(paas.run_routed_command(args), 0)

        command = run.call_args.args[0]
        environment = run.call_args.kwargs["env"]
        self.assertIn(os.path.join(os.path.dirname(__file__), "router", "paasrouter.py"), command)
        self.assertEqual(environment["VDC_API_URL"], "https://cloud.example")
        self.assertEqual(environment["VDC_CAAS_URL"], "https://caas.example")
        self.assertEqual(environment["PAAS_NON_INTERACTIVE"], "1")


if __name__ == "__main__":
    unittest.main()
