import os
import unittest

import yaml


HERE = os.path.dirname(__file__)


class PaaSInfraTest(unittest.TestCase):
    def test_paas_infrastructure_workflow_targets_mainline_and_preserves_feature_validation(self):
        root = os.path.abspath(os.path.join(HERE, "..", ".."))
        workflows = {
            "paas-infra.yml": {
                "push": ["main", "master", "feature/paas-infra-pipeline"],
                "pull_request": ["main", "master"],
                "paths": {"iac-lab/paas-infra/**", "paas/**", "vdc-containers/**"},
            },
            "paas.yml": {
                "push": ["feature/paas-infra-pipeline"],
                "pull_request": ["master"],
                "paths": {"paas/**"},
            },
            "paas-app.yml": {
                "push": ["feature/paas-infra-pipeline"],
                "pull_request": ["master"],
                "paths": {"Dockerfile", "src/**", "app/**"},
            },
        }
        for filename, expected in workflows.items():
            path = os.path.join(root, ".github", "workflows", filename)
            with self.subTest(workflow=filename), open(path) as stream:
                workflow = yaml.load(stream, Loader=yaml.BaseLoader)
                triggers = workflow["on"]
                self.assertEqual(
                    triggers["push"]["branches"],
                    expected["push"],
                )
                self.assertEqual(
                    triggers["pull_request"]["branches"],
                    expected["pull_request"],
                )
                self.assertTrue(expected["paths"].issubset(set(triggers["push"]["paths"])))
                self.assertTrue(expected["paths"].issubset(set(triggers["pull_request"]["paths"])))

    def test_infrastructure_apply_runs_on_mainline_push_and_manual_dispatch(self):
        root = os.path.abspath(os.path.join(HERE, "..", ".."))
        path = os.path.join(root, ".github", "workflows", "paas-infra.yml")
        with open(path) as stream:
            workflow = yaml.load(stream, Loader=yaml.BaseLoader)
        apply_condition = workflow["jobs"]["apply"]["if"]
        self.assertIn("refs/heads/main", apply_condition)
        self.assertIn("refs/heads/master", apply_condition)
        self.assertIn("workflow_dispatch", apply_condition)
        self.assertIn("github.ref == 'refs/heads/feature/paas-infra-pipeline'", apply_condition)
        self.assertEqual(workflow["on"]["workflow_dispatch"]["inputs"]["action"]["default"], "drift")
        self.assertIn("inputs.confirm_destroy == 'destroy'", workflow["jobs"]["destroy"]["if"])

    def test_pull_request_plan_is_posted_to_pr_and_artifacts_are_uploaded(self):
        root = os.path.abspath(os.path.join(HERE, "..", ".."))
        path = os.path.join(root, ".github", "workflows", "paas-infra.yml")
        with open(path) as stream:
            workflow = yaml.load(stream, Loader=yaml.BaseLoader)
        plan_steps = workflow["jobs"]["plan"]["steps"]
        comment = next(step for step in plan_steps if step.get("name") == "Post plan output to pull request")
        self.assertEqual(comment["uses"], "actions/github-script@v7")
        self.assertEqual(workflow["permissions"]["issues"], "write")
        self.assertTrue(any(step.get("uses") == "actions/upload-artifact@v4" for step in plan_steps))

    def test_feature_push_runs_staging_job(self):
        root = os.path.abspath(os.path.join(HERE, "..", ".."))
        with open(os.path.join(root, ".github", "workflows", "paas-app.yml")) as stream:
            workflow = yaml.load(stream, Loader=yaml.BaseLoader)
        self.assertIn("refs/heads/feature/paas-infra-pipeline", workflow["jobs"]["staging"]["if"])
        self.assertIn("refs/heads/master", workflow["jobs"]["production"]["if"])
        self.assertNotIn(
            "refs/heads/feature/paas-infra-pipeline",
            workflow["jobs"]["production"]["if"],
        )

    def test_site_ensures_a_routed_spread_app_through_the_tenant_cli(self):
        with open(os.path.join(HERE, "site.yml")) as stream:
            playbook = yaml.safe_load(stream)
        tasks = playbook[0]["tasks"]
        ensure = next(task for task in tasks if task["name"].startswith("Ensure app replicas"))
        command = ensure["ansible.builtin.command"]
        self.assertIn("paas.py", command["argv"])
        self.assertIn("'ensure'", command["argv"])
        self.assertIn("'--campus-port'", command["argv"])
        self.assertIn("Changed: yes", ensure["changed_when"])
        self.assertIn("PAAS_NON_INTERACTIVE", ensure["environment"])

    def test_smoke_playbook_checks_the_campus_url_and_spread(self):
        with open(os.path.join(HERE, "smoke.yml")) as stream:
            playbook = yaml.safe_load(stream)
        tasks = playbook[0]["tasks"]
        request = next(task for task in tasks if task["name"] == "Open the app through its campus URL from this runner")
        self.assertIn("paas_campus_endpoint.connect", request["ansible.builtin.uri"]["url"])
        self.assertEqual(request["ansible.builtin.uri"]["status_code"], 200)
        self.assertIn("Require active spread placement on every replica host", [task["name"] for task in tasks])
        self.assertIn("Report tenant-API placement evidence for the demo", [task["name"] for task in tasks])
        self.assertIn("Report the verified campus URL", [task["name"] for task in tasks])

    def test_destroy_playbook_removes_the_routed_app_and_empty_hosts(self):
        with open(os.path.join(HERE, "destroy.yml")) as stream:
            playbook = yaml.safe_load(stream)
        names = [task["name"] for task in playbook[0]["tasks"]]
        self.assertIn("Delete routed app replicas, router and campus URL through the tenant CLI", names)
        self.assertIn("Delete empty hosts in the dedicated PaaS tenant", names)

    def test_check_mode_runs_only_the_read_only_cli_plan(self):
        with open(os.path.join(HERE, "site.yml")) as stream:
            playbook = yaml.safe_load(stream)
        ensure = next(task for task in playbook[0]["tasks"] if task["name"].startswith("Ensure app replicas"))
        self.assertIn("['--check'] if ansible_check_mode else []", ensure["ansible.builtin.command"]["argv"])
        self.assertFalse(ensure["ansible.builtin.command"].get("creates"))
        self.assertFalse(ensure.get("when"))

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
