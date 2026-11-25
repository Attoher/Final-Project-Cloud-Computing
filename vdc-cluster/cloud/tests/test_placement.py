# Placement through the API: the hub's scheduler decides (hubctl vm add / place); the API passes a
# tenant's group and hints, previews, sets tenant policies and shows how a VM was placed.
from tests.conftest import login, run_jobs

H = {}


def test_setup_tenant_and_users(client):
    H["admin"] = login(client, "admin", "admin-pass-123")
    r = client.post("/provider/tenants", headers=H["admin"], json=dict(
        name="tenant-s", admin_username="sam", admin_password="sam-pass-123"))
    assert r.status_code == 201, r.text
    H["sam"] = login(client, "sam", "sam-pass-123")
    r = client.post("/provider/users", headers=H["admin"], json=dict(username="sid", password="sid-pass-12", role="auditor"))
    assert r.status_code == 201
    H["sid"] = login(client, "sid", "sid-pass-12")


def test_provider_sees_the_scheduler(client):
    st = client.get("/provider/placement", headers=H["admin"]).json()
    assert st["mode"] == "shadow" and st["default"] == "spread" and st["timeout_s"] == 5
    assert {p["name"] for p in st["plugins"]} == {"spread", "firstfit"}


def test_tenant_policy_is_set_on_the_hub_and_audited(client, hub):
    r = client.put("/provider/tenants/tenant-s/placement", headers=H["admin"], json=dict(policy="firstfit"))
    assert r.status_code == 200, r.text
    assert "hubctl tenant set tenant-s policy firstfit" in hub.calls
    assert client.get("/provider/placement", headers=H["admin"]).json()["tenants"] == {"tenant-s": "firstfit"}
    r = client.put("/provider/tenants/tenant-s/placement", headers=H["admin"], json=dict(policy="nosuch"))
    assert r.status_code in (404, 409) and "no plug-in" in r.json()["detail"]
    r = client.put("/provider/tenants/tenant-s/placement", headers=H["admin"], json=dict(policy="Bad Name"))
    assert r.status_code == 422
    ev = client.get("/audit/events?action=tenant.placement", headers=H["sid"]).json()
    assert ev and ev[0]["target"] == "tenant-s" and "firstfit" in ev[0]["detail"]


def test_tenant_creates_vms_in_a_group_with_hints(client, hub):
    for name in ("s1", "s2"):
        r = client.post("/tenant/vms", headers=H["sam"], json=dict(
            name=name, flavor="small", placement=dict(group="web", hints=dict(prefer_host="2"))))
        assert r.status_code == 202, r.text
        run_jobs()
        j = client.get(r.json()["status_url"], headers=H["sam"]).json()
        assert j["state"] == "finished", j
        assert j["result"]["placement"]["policy"] == "firstfit"
    assert hub.last_add == dict(group="web", hints=["prefer_host=2"], policy=None)   # the tenant names no policy
    assert any("--group web --hint prefer_host=2" in c for c in hub.calls)
    ev = client.get("/audit/events?action=vm.create", headers=H["sid"]).json()
    assert any("group web" in e["detail"] for e in ev if e["target"] == "s1")


def test_bad_placement_input_is_refused_before_the_hub(client, hub):
    n = len(hub.calls)
    for bad in (dict(group="Web Servers"), dict(hints={"Bad-Key": "x"}), dict(hints={"k": "a b"}),
                dict(hints={f"k{i}": "v" for i in range(5)})):
        r = client.post("/tenant/vms", headers=H["sam"], json=dict(name="sx", flavor="small", placement=bad))
        assert r.status_code == 422, (bad, r.text)
    assert len(hub.calls) == n


def test_tenant_preview_says_fits_without_naming_nodes(client):
    r = client.post("/tenant/placement/preview", headers=H["sam"], json=dict(flavor="small", placement=dict(group="web")))
    assert r.status_code == 200, r.text
    p = r.json()
    assert p["fits"] is True and p["policy"] == "firstfit" and p["mode"] == "shadow"
    assert "node" not in p and "rank" not in p                                    # tenants do not see nodes


def test_provider_candidates_rank_and_none(client, hub):
    r = client.post("/provider/placement/candidates", headers=H["admin"], json=dict(
        mem_mb=1024, vcpus=2, tenant="tenant-s", policy="spread", placement=dict(group="web")))
    assert r.status_code == 200, r.text
    p = r.json()
    assert p["node"] and p["by"] == "builtin" and p["policy"] == "spread"
    assert [x["node"] for x in p["rank"]][0] == p["choice"] and p["rank"][0]["parts"]["mem"] == 60.0
    assert hub.last_place[-1] == "--explain" and "--group" in hub.last_place
    p = client.post("/provider/placement/candidates", headers=H["admin"], json=dict(mem_mb=8000)).json()
    assert p["node"] is None and p["by"] == "none" and "no node fits" in p["none"] and len(p["skip"]) == 2


def test_how_a_vm_was_placed_and_the_log(client):
    p = client.get("/provider/vms/s1/placement", headers=H["admin"]).json()
    assert p["guest"] == "s1" and p["policy"] == "firstfit" and p["by"] == "builtin" and p["rank"]
    assert client.get("/provider/vms/nope/placement", headers=H["admin"]).status_code == 404
    log = client.get("/provider/placement/log?n=10", headers=H["admin"]).json()
    assert {e["guest"] for e in log} >= {"s1", "s2"} and all("place" in e for e in log)
    assert client.get("/audit/placement", headers=H["sid"]).json() == log      # the auditor reads it too


def test_tenants_cannot_use_provider_placement(client):
    assert client.get("/provider/placement", headers=H["sam"]).status_code == 403
    assert client.post("/provider/placement/candidates", headers=H["sam"], json=dict(mem_mb=256)).status_code == 403
    assert client.get("/audit/placement", headers=H["sam"]).status_code == 403


def test_openapi_lists_placement(client):
    paths = client.get("/openapi.json").json()["paths"]
    assert {"/tenant/placement/preview", "/provider/placement", "/provider/placement/candidates",
            "/provider/placement/log", "/provider/tenants/{name}/placement", "/provider/vms/{name}/placement",
            "/audit/placement"} <= set(paths)
