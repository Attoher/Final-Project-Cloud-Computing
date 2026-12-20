from pathlib import Path


ROOT = Path(__file__).resolve().parents[2]
WORKFLOW = ROOT / ".github" / "workflows" / "saas-cicd.yml"
GENERIC_WORKFLOW = ROOT / ".github" / "workflows" / "paas-app.yml"


def test_canonical_workflow_tests_before_build_and_deploy():
    text = WORKFLOW.read_text()
    assert "needs: test" in text
    assert "ruff check saas/app.py saas/tests" in text
    assert "pytest -q saas/tests" in text
    assert text.index("name: Build and push immutable image") > text.index("name: Lint and unit tests")
    assert text.index("name: Deploy to staging") > text.index("name: Build and push immutable image")
    assert text.index("name: Rolling deploy to production") > text.index("name: Deploy to staging")


def test_canonical_workflow_has_immutable_staging_production_and_rollback():
    text = WORKFLOW.read_text()
    assert 'IMAGE="${IMAGE_NAME,,}:${SHA}"' in text
    assert "Smoke-test staging health and real page" in text
    assert "Smoke-test production health and real page" in text
    assert "Roll back to last known-good production SHA" in text
    assert "SAAS_LAST_GOOD_SHA" in text
    assert "UPDATE" not in text  # no SQL-based substitute for the last-good release
    assert "HEAD^" not in text
    assert "group: cloudnotes-production" in text


def test_canonical_workflow_is_default_branch_only_for_deployments():
    text = WORKFLOW.read_text()
    assert "github.ref_name == github.event.repository.default_branch" in text
    assert "- main" in text
    assert "- master" in text


def test_generic_paas_workflow_is_explicitly_not_canonical_saas():
    text = GENERIC_WORKFLOW.read_text()
    assert "Generic PaaS app example" in text
    assert "not the canonical SaaS pipeline" in text
    assert "Production deployment is intentionally disabled" in text
