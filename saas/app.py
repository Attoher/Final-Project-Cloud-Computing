from datetime import datetime, timezone
import os
import socket
import sqlite3
import threading
from urllib.parse import urlparse

from flask import Flask, jsonify, redirect, render_template_string, request, session, url_for
from werkzeug.security import check_password_hash, generate_password_hash

app = Flask(__name__)
app.secret_key = os.environ.get("SECRET_KEY", "dev-cloudnotes-secret-key")

_db_lock = threading.Lock()
_db_ready_target = None

_metrics_lock = threading.Lock()
_requests_total = 0
_customer_requests = {}

HTML_PAGE = """<!doctype html>
<html lang="en">
<head>
  <meta charset="utf-8">
  <title>CloudNotes SaaS</title>
  <style>
    body { font-family: system-ui, sans-serif; max-width: 760px; margin: 2rem auto; padding: 0 1rem; color: #1f2937; }
    .card { border: 1px solid #d1d5db; border-radius: 8px; padding: 1rem 1.25rem; margin-bottom: 1rem; background: #fff; }
    .grid { display: grid; grid-template-columns: 1fr 1fr; gap: 1rem; }
    input, textarea { width: 100%; box-sizing: border-box; padding: 0.5rem; margin: 0.35rem 0 0.75rem; border: 1px solid #cbd5e1; border-radius: 6px; }
    button { background: #2563eb; color: #fff; border: 0; padding: 0.5rem 0.9rem; border-radius: 6px; cursor: pointer; }
    button.danger { background: #dc2626; }
    .msg { padding: 0.6rem 0.8rem; border-radius: 6px; margin-bottom: 1rem; background: #fef2f2; color: #991b1b; border: 1px solid #fecaca; }
    .meta { color: #6b7280; font-size: 0.85rem; }
    .topbar { display: flex; justify-content: space-between; align-items: center; margin-bottom: 1rem; }
  </style>
</head>
<body>
  <div class="topbar">
    <h1>CloudNotes TES BANG (Multi-Tenant SaaS)</h1>
    {% if user %}
      <form method="post" action="/logout">
        <span>Customer: <strong>{{ user["username"] }}</strong></span>
        <button type="submit">Logout</button>
      </form>
    {% endif %}
  </div>

  {% if msg %}
    <div class="msg">{{ msg }}</div>
  {% endif %}

  {% if not user %}
    <div class="grid">
      <div class="card">
        <h2>Login</h2>
        <form method="post" action="/login">
          <label>Username</label>
          <input name="username" required>
          <label>Password</label>
          <input name="password" type="password" required>
          <button type="submit">Login</button>
        </form>
      </div>
      <div class="card">
        <h2>Sign Up (Customer Baru)</h2>
        <form method="post" action="/signup">
          <label>Username</label>
          <input name="username" required>
          <label>Password</label>
          <input name="password" type="password" required>
          <button type="submit">Create Account</button>
        </form>
      </div>
    </div>
  {% else %}
    <div class="card">
      <h2>New Note</h2>
      <form method="post" action="/notes">
        <label>Title</label>
        <input name="title" required>
        <label>Content</label>
        <textarea name="content" rows="3" required></textarea>
        <button type="submit">Save Note</button>
      </form>
    </div>

    <div class="card">
      <h2>Your Private Notes ({{ notes|length }})</h2>
      {% if not notes %}
        <p class="meta">Belum ada catatan untuk akun ini.</p>
      {% endif %}
      {% for note in notes %}
        <div class="card">
          <strong>{{ note["title"] }}</strong>
          <p>{{ note["content"] }}</p>
          <div class="meta">Created: {{ note["created_at"] }}</div>
          <form method="post" action="/notes/{{ note['id'] }}/delete" style="margin-top: 0.5rem;">
            <button type="submit" class="danger">Delete</button>
          </form>
        </div>
      {% endfor %}
    </div>
  {% endif %}

  <p class="meta">Served by replica: <code>{{ replica }}</code></p>
</body>
</html>
"""


def _db_url():
    return os.environ.get("DATABASE_URL", "").strip()


def _is_mysql():
    return _db_url().startswith(("mysql://", "mysql+pymysql://"))


def _db_target():
    if _is_mysql():
        return _db_url()
    return os.environ.get("SQLITE_PATH", "/tmp/cloudnotes.db")


def _connect():
    if _is_mysql():
        import pymysql

        normalized = _db_url().replace("mysql+pymysql://", "mysql://", 1)
        parsed = urlparse(normalized)
        return pymysql.connect(
            host=parsed.hostname or "127.0.0.1",
            port=parsed.port or 3306,
            user=parsed.username or "root",
            password=parsed.password or "",
            database=parsed.path.lstrip("/") or "cloudnotes",
            cursorclass=pymysql.cursors.DictCursor,
            autocommit=True,
        )

    conn = sqlite3.connect(_db_target(), timeout=10)
    conn.row_factory = sqlite3.Row
    return conn


def _sql(query):
    return query.replace("?", "%s") if _is_mysql() else query


def _query(query, params=(), *, fetchone=False, fetchall=False, commit=False):
    conn = _connect()
    try:
        cur = conn.cursor()
        cur.execute(_sql(query), params)
        result = None
        if fetchone:
            result = cur.fetchone()
        elif fetchall:
            result = cur.fetchall()
        elif commit:
            if not _is_mysql():
                conn.commit()
            result = cur.lastrowid
        return result
    finally:
        conn.close()


def init_db():
    global _db_ready_target
    target = _db_target()
    if _db_ready_target == target:
        return
    with _db_lock:
        if _db_ready_target == target:
            return
        conn = _connect()
        try:
            cur = conn.cursor()
            if _is_mysql():
                cur.execute(
                    """
                    CREATE TABLE IF NOT EXISTS users (
                        id INT AUTO_INCREMENT PRIMARY KEY,
                        username VARCHAR(64) UNIQUE NOT NULL,
                        password_hash VARCHAR(255) NOT NULL
                    )
                    """
                )
                cur.execute(
                    """
                    CREATE TABLE IF NOT EXISTS notes (
                        id INT AUTO_INCREMENT PRIMARY KEY,
                        user_id INT NOT NULL,
                        title VARCHAR(200) NOT NULL,
                        content TEXT NOT NULL,
                        created_at VARCHAR(64) NOT NULL
                    )
                    """
                )
            else:
                cur.execute(
                    """
                    CREATE TABLE IF NOT EXISTS users (
                        id INTEGER PRIMARY KEY AUTOINCREMENT,
                        username TEXT UNIQUE NOT NULL,
                        password_hash TEXT NOT NULL
                    )
                    """
                )
                cur.execute(
                    """
                    CREATE TABLE IF NOT EXISTS notes (
                        id INTEGER PRIMARY KEY AUTOINCREMENT,
                        user_id INTEGER NOT NULL,
                        title TEXT NOT NULL,
                        content TEXT NOT NULL,
                        created_at TEXT NOT NULL
                    )
                    """
                )
                conn.commit()
            _db_ready_target = target
        finally:
            conn.close()


def _current_user():
    user_id = session.get("user_id")
    username = session.get("username")
    if not user_id or not username:
        return None
    row = _query("SELECT id, username FROM users WHERE id = ?", (user_id,), fetchone=True)
    if not row:
        return None
    return {"id": int(row["id"]), "username": row["username"]}


def _register_user(username, password):
    username = (username or "").strip()
    if not username or not password:
        return None, "Username and password are required"
    existing = _query("SELECT id FROM users WHERE username = ?", (username,), fetchone=True)
    if existing:
        return None, "Username already exists"
    pw_hash = generate_password_hash(password)
    user_id = _query(
        "INSERT INTO users (username, password_hash) VALUES (?, ?)",
        (username, pw_hash),
        commit=True,
    )
    return {"id": int(user_id), "username": username}, None


def _authenticate(username, password):
    username = (username or "").strip()
    row = _query(
        "SELECT id, username, password_hash FROM users WHERE username = ?",
        (username,),
        fetchone=True,
    )
    if not row or not check_password_hash(row["password_hash"], password or ""):
        return None
    return {"id": int(row["id"]), "username": row["username"]}


def _note_to_dict(row):
    return {
        "id": int(row["id"]),
        "user_id": int(row["user_id"]),
        "title": row["title"],
        "content": row["content"],
        "created_at": row["created_at"],
    }


@app.before_request
def _before_request():
    global _requests_total
    init_db()
    username = session.get("username")
    with _metrics_lock:
        _requests_total += 1
        if username:
            _customer_requests[username] = _customer_requests.get(username, 0) + 1


@app.get("/health")
def health():
    try:
        _query("SELECT 1", fetchone=True)
        return jsonify({"status": "ok", "replica": socket.gethostname()}), 200
    except Exception as exc:
        return jsonify({"status": "error", "detail": str(exc)}), 500


@app.get("/metrics")
def metrics():
    rows = _query(
        """
        SELECT u.username, COUNT(n.id) AS notes_count
        FROM users u
        LEFT JOIN notes n ON u.id = n.user_id
        GROUP BY u.id, u.username
        ORDER BY u.username
        """,
        fetchall=True,
    )
    with _metrics_lock:
        total = _requests_total
        cust_reqs = dict(_customer_requests)

    return (
        jsonify(
            {
                "app": "cloudnotes",
                "replica": socket.gethostname(),
                "requests_total": total,
                "customers_count": len(rows),
                "customers": [
                    {
                        "username": row["username"],
                        "notes_count": int(row["notes_count"]),
                        "requests": cust_reqs.get(row["username"], 0),
                    }
                    for row in rows
                ],
            }
        ),
        200,
    )


@app.get("/")
def index():
    user = _current_user()
    notes = []
    if user:
        rows = _query(
            "SELECT id, user_id, title, content, created_at FROM notes WHERE user_id = ? ORDER BY id DESC",
            (user["id"],),
            fetchall=True,
        )
        notes = [_note_to_dict(r) for r in rows]
    return render_template_string(
        HTML_PAGE,
        user=user,
        notes=notes,
        msg=request.args.get("msg", ""),
        replica=socket.gethostname(),
    )


@app.post("/signup")
def web_signup():
    user, err = _register_user(request.form.get("username"), request.form.get("password"))
    if err:
        return redirect(url_for("index", msg=err))
    session["user_id"] = user["id"]
    session["username"] = user["username"]
    return redirect(url_for("index"))


@app.post("/login")
def web_login():
    user = _authenticate(request.form.get("username"), request.form.get("password"))
    if not user:
        return redirect(url_for("index", msg="Invalid username or password"))
    session["user_id"] = user["id"]
    session["username"] = user["username"]
    return redirect(url_for("index"))


@app.post("/logout")
def web_logout():
    session.clear()
    return redirect(url_for("index"))


@app.post("/notes")
def web_create_note():
    user = _current_user()
    if not user:
        return redirect(url_for("index", msg="Please login first"))
    title = (request.form.get("title") or "").strip()
    content = (request.form.get("content") or "").strip()
    if not title or not content:
        return redirect(url_for("index", msg="Title and content are required"))
    now = datetime.now(timezone.utc).isoformat()
    _query(
        "INSERT INTO notes (user_id, title, content, created_at) VALUES (?, ?, ?, ?)",
        (user["id"], title, content, now),
        commit=True,
    )
    return redirect(url_for("index"))


@app.post("/notes/<int:note_id>/delete")
def web_delete_note(note_id):
    user = _current_user()
    if not user:
        return redirect(url_for("index", msg="Please login first"))
    _query("DELETE FROM notes WHERE id = ? AND user_id = ?", (note_id, user["id"]), commit=True)
    return redirect(url_for("index"))


@app.post("/api/signup")
def api_signup():
    data = request.get_json(silent=True) or {}
    user, err = _register_user(data.get("username"), data.get("password"))
    if err:
        code = 409 if "exists" in err else 400
        return jsonify({"error": err}), code
    session["user_id"] = user["id"]
    session["username"] = user["username"]
    return jsonify(user), 201


@app.post("/api/login")
def api_login():
    data = request.get_json(silent=True) or {}
    user = _authenticate(data.get("username"), data.get("password"))
    if not user:
        return jsonify({"error": "invalid credentials"}), 401
    session["user_id"] = user["id"]
    session["username"] = user["username"]
    return jsonify(user), 200


@app.post("/api/logout")
def api_logout():
    session.clear()
    return jsonify({"status": "logged_out"}), 200


@app.get("/api/notes")
def api_list_notes():
    user = _current_user()
    if not user:
        return jsonify({"error": "authentication required"}), 401
    rows = _query(
        "SELECT id, user_id, title, content, created_at FROM notes WHERE user_id = ? ORDER BY id DESC",
        (user["id"],),
        fetchall=True,
    )
    return jsonify(
        {
            "customer": user["username"],
            "replica": socket.gethostname(),
            "notes": [_note_to_dict(r) for r in rows],
        }
    ), 200


@app.post("/api/notes")
def api_create_note():
    user = _current_user()
    if not user:
        return jsonify({"error": "authentication required"}), 401
    data = request.get_json(silent=True) or {}
    title = (data.get("title") or "").strip()
    content = (data.get("content") or "").strip()
    if not title or not content:
        return jsonify({"error": "title and content are required"}), 400
    now = datetime.now(timezone.utc).isoformat()
    note_id = _query(
        "INSERT INTO notes (user_id, title, content, created_at) VALUES (?, ?, ?, ?)",
        (user["id"], title, content, now),
        commit=True,
    )
    row = _query(
        "SELECT id, user_id, title, content, created_at FROM notes WHERE id = ?",
        (note_id,),
        fetchone=True,
    )
    return jsonify(_note_to_dict(row)), 201


@app.get("/api/notes/<int:note_id>")
def api_get_note(note_id):
    user = _current_user()
    if not user:
        return jsonify({"error": "authentication required"}), 401
    row = _query(
        "SELECT id, user_id, title, content, created_at FROM notes WHERE id = ?",
        (note_id,),
        fetchone=True,
    )
    if not row:
        return jsonify({"error": "not found"}), 404
    if int(row["user_id"]) != user["id"]:
        return jsonify({"error": "forbidden"}), 403
    return jsonify(_note_to_dict(row)), 200


@app.delete("/api/notes/<int:note_id>")
def api_delete_note(note_id):
    user = _current_user()
    if not user:
        return jsonify({"error": "authentication required"}), 401
    row = _query("SELECT id, user_id FROM notes WHERE id = ?", (note_id,), fetchone=True)
    if not row:
        return jsonify({"error": "not found"}), 404
    if int(row["user_id"]) != user["id"]:
        return jsonify({"error": "forbidden"}), 403
    _query("DELETE FROM notes WHERE id = ?", (note_id,), commit=True)
    return jsonify({"deleted": note_id}), 200


if __name__ == "__main__":
    init_db()
    port = int(os.environ.get("PORT", "5000"))
    app.run(host="0.0.0.0", port=port)
