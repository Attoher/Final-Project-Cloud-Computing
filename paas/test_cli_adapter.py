import os
import sys
import unittest
from unittest.mock import Mock

sys.path.insert(0, os.path.dirname(__file__))
from cli_adapter import CliCommandError, RahmanCliAdapter


class AdapterContractTest(unittest.TestCase):
    def setUp(self):
        self.runner = Mock(return_value=type("Result", (), {
            "returncode": 0, "stdout": "URL http://campus.example:47100/\n"
        })())
        self.adapter = RahmanCliAdapter(executable="python3", runner=self.runner)

    def test_deploy_uses_argument_array_and_explicit_non_interactive_mode(self):
        result = self.adapter.deploy(
            "demo", "registry/image:sha", allow_new_hosts=True, campus_port=47100
        )
        command = self.runner.call_args.args[0]

        self.assertIn("deploy", command)
        self.assertIn("demo", command)
        self.assertIn("registry/image:sha", command)
        self.assertIn("--non-interactive", command)
        self.assertIn("--allow-new-hosts", command)
        self.assertIn("47100", command)
        self.assertEqual(self.runner.call_args.kwargs["check"], False)
        self.assertEqual(result.status, "succeeded")
        self.assertEqual(result.url, "http://campus.example:47100/")

    def test_deploy_requires_app_and_image(self):
        with self.assertRaises(ValueError):
            self.adapter.deploy("demo", "")
        self.runner.assert_not_called()

    def test_deploy_passes_environment_values_to_the_routed_cli(self):
        self.adapter.deploy(
            "cloudnotes",
            "registry/cloudnotes:sha",
            env=["SECRET_KEY=test-secret", "DATABASE_URL=mysql://db/cloudnotes"],
        )
        command = self.runner.call_args.args[0]
        self.assertIn("--env", command)
        self.assertIn("SECRET_KEY=test-secret", command)
        self.assertIn("DATABASE_URL=mysql://db/cloudnotes", command)

    def test_nonzero_cli_exit_is_reported(self):
        self.runner.return_value.returncode = 1
        with self.assertRaisesRegex(CliCommandError, "status 1"):
            self.adapter.deploy("demo", "registry/image:sha")

    def test_delete_requires_explicit_confirmation(self):
        self.adapter.delete("demo")
        command = self.runner.call_args.args[0]
        self.assertNotIn("--yes", command)

        self.adapter.delete("demo", yes=True)
        command = self.runner.call_args.args[0]
        self.assertIn("--yes", command)

    def test_list_parses_machine_readable_output(self):
        self.runner.return_value.stdout = "[]"
        self.assertEqual(self.adapter.list(), [])
        self.assertIn("--json", self.runner.call_args.args[0])

    def test_list_rejects_unexpected_json_shape(self):
        self.runner.return_value.stdout = '{"name":"demo"}'
        with self.assertRaisesRegex(CliCommandError, "unexpected list format"):
            self.adapter.list()

    def test_status_matches_only_the_app_and_numbered_replicas(self):
        self.runner.return_value.stdout = '[{"app":"demo","url":"http://campus/"}]'
        self.assertEqual(self.adapter.status("demo")["url"], "http://campus/")

    def test_rollback_deploys_the_previous_image(self):
        self.runner.return_value.stdout = "URL http://campus.example:47100/\n"
        result = self.adapter.rollback("demo", "registry/image:previous")
        command = self.runner.call_args.args[0]
        self.assertIn("registry/image:previous", command)
        self.assertEqual(result.image, "registry/image:previous")

    def test_deploy_requires_cli_to_report_the_real_url(self):
        self.runner.return_value.stdout = "Deployment succeeded\n"
        with self.assertRaisesRegex(CliCommandError, "without reporting"):
            self.adapter.deploy("demo", "registry/image:sha")


if __name__ == "__main__":
    unittest.main()
