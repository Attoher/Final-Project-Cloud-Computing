import importlib.util
import os
import unittest
from unittest.mock import patch


SPEC = importlib.util.spec_from_file_location("paas_cli", os.path.join(os.path.dirname(__file__), "paas.py"))
paas = importlib.util.module_from_spec(SPEC)
SPEC.loader.exec_module(paas)


class LoginTest(unittest.TestCase):
    @patch("urllib.request.urlopen")
    def test_login_uses_environment_credentials_and_api(self, urlopen):
        class Response:
            def __enter__(self):
                return self

            def __exit__(self, *args):
                return False

            def read(self):
                return b'{"access_token":"test-token"}'

        urlopen.return_value = Response()
        with patch.dict(os.environ, {"VDC_API": "http://caas.local:36100", "VDC_USER": "tenant",
                                     "VDC_PASS": "secret"}, clear=True):
            token = paas.login()

        self.assertEqual(token, "test-token")
        request_url = urlopen.call_args.args[0]
        self.assertEqual(request_url, "http://caas.local:36100/auth/token")


class ParserTest(unittest.TestCase):
    def test_json_delete_is_non_interactive_and_requires_name(self):
        parser = paas.build_parser()
        args = parser.parse_args(["delete", "demo", "--yes", "--json"])
        self.assertTrue(args.yes)
        self.assertTrue(args.json)
        self.assertEqual(args.app, "demo")

    def test_scale_requires_replicas(self):
        args = paas.build_parser().parse_args(["scale", "demo", "--replicas", "3", "--json"])
        self.assertEqual(args.replicas, 3)


if __name__ == "__main__":
    unittest.main()
