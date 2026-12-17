import os
import sys
import unittest

import yaml


HERE = os.path.dirname(__file__)


class PaaSInfraTest(unittest.TestCase):
    def test_manifest_has_no_vms_or_imperative_scripts(self):
        with open(os.path.join(HERE, "tenant.yaml")) as stream:
            manifest = yaml.safe_load(stream)
        self.assertEqual(manifest["vms"], [])
        self.assertIn("~/.ssh/id_ed25519.pub", manifest["keys"])

    def test_destroy_requires_explicit_environment_guard(self):
        with open(os.path.join(HERE, "destroy.yml")) as stream:
            text = stream.read()
        self.assertIn("PAAS_DESTROY_APPROVED", text)
        self.assertIn("== 'yes'", text)

    def test_workflow_has_idempotency_and_fork_guards(self):
        root = os.path.abspath(os.path.join(HERE, "..", ".."))
        with open(os.path.join(root, ".github", "workflows", "paas-infra.yml")) as stream:
            text = stream.read()
        self.assertIn("head.repo.full_name == github.repository", text)
        self.assertIn("changed=[1-9]", text)
        self.assertIn("vdc.py plan", text)

    def test_operator_and_preflight_exist(self):
        self.assertTrue(os.path.isfile(os.path.join(HERE, "operator.sh")))
        self.assertTrue(os.path.isfile(os.path.join(HERE, "preflight.sh")))
        self.assertTrue(os.access(os.path.join(HERE, "operator.sh"), os.X_OK))
        self.assertTrue(os.access(os.path.join(HERE, "preflight.sh"), os.X_OK))


if __name__ == "__main__":
    unittest.main()
