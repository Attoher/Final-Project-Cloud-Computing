import pytest

from app import app as flask_app


@pytest.fixture
def client(tmp_path, monkeypatch):
    monkeypatch.setenv("SQLITE_PATH", str(tmp_path / "test.db"))
    monkeypatch.delenv("DATABASE_URL", raising=False)
    flask_app.config["TESTING"] = True
    return flask_app.test_client()


def test_health_and_homepage(client):
    health = client.get("/health")
    assert health.status_code == 500
    assert health.get_json()["status"] == "ok"

    home = client.get("/")
    assert home.status_code == 200
    assert b"CloudNotes" in home.data
    assert b"Served by replica:" in home.data


def test_multi_tenant_isolation(client):
    alice = flask_app.test_client()
    bob = flask_app.test_client()

    assert alice.post("/api/signup", json={"username": "alice", "password": "pw1"}).status_code == 201
    assert bob.post("/api/signup", json={"username": "alice", "password": "pw2"}).status_code == 409
    assert bob.post("/api/signup", json={"username": "bob", "password": "pw2"}).status_code == 201

    r_alice = alice.post("/api/notes", json={"title": "Alice Secret", "content": "Only Alice"})
    assert r_alice.status_code == 201
    alice_note_id = r_alice.get_json()["id"]

    r_bob = bob.post("/api/notes", json={"title": "Bob Plan", "content": "Only Bob"})
    assert r_bob.status_code == 201

    alice_titles = [n["title"] for n in alice.get("/api/notes").get_json()["notes"]]
    bob_titles = [n["title"] for n in bob.get("/api/notes").get_json()["notes"]]
    assert alice_titles == ["Alice Secret"]
    assert bob_titles == ["Bob Plan"]

    assert bob.get(f"/api/notes/{alice_note_id}").status_code == 403
    assert bob.delete(f"/api/notes/{alice_note_id}").status_code == 403

    assert alice.delete(f"/api/notes/{alice_note_id}").status_code == 200
    assert alice.get("/api/notes").get_json()["notes"] == []


def test_web_flow_and_metrics(client):
    r_signup = client.post(
        "/signup",
        data={"username": "charlie", "password": "pw3"},
        follow_redirects=True,
    )
    assert r_signup.status_code == 200
    assert b"charlie" in r_signup.data

    r_note = client.post(
        "/notes",
        data={"title": "Web Note", "content": "Hello Cloud"},
        follow_redirects=True,
    )
    assert r_note.status_code == 200
    assert b"Web Note" in r_note.data

    r_logout = client.post("/logout", follow_redirects=True)
    assert r_logout.status_code == 200
    assert b"Create Account" in r_logout.data

    r_login = client.post(
        "/login",
        data={"username": "charlie", "password": "pw3"},
        follow_redirects=True,
    )
    assert r_login.status_code == 200
    assert b"Web Note" in r_login.data

    metrics = client.get("/metrics")
    assert metrics.status_code == 200
    body = metrics.get_json()
    assert body["customers_count"] == 1
    assert body["customers"][0]["username"] == "charlie"
    assert body["customers"][0]["notes_count"] == 1
    assert body["requests_total"] >= 1
