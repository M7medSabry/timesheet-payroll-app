#!/usr/bin/env python3
"""Timesheet & Payroll web app. Run:  python3 server.py   then open http://localhost:8000"""
import datetime as dt
import json
import mimetypes
import os
import re
import secrets
import sys
import threading
from http.cookies import SimpleCookie
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from urllib.parse import urlparse, parse_qs

import core

STATIC = os.path.join(os.path.dirname(os.path.abspath(__file__)), "static")
SESSIONS = {}          # token -> user dict
LOCK = threading.Lock()
DB = core.connect()
core.init_db(DB)

ROLES = ("admin", "hr", "employee")


def new_user(username, password, role, emp_id=None, must_change=0):
    salt = secrets.token_hex(8)
    DB.execute("INSERT INTO users(username,salt,pw,role,emp_id,must_change) VALUES(?,?,?,?,?,?)",
               (username, salt, core.hash_pw(password, salt), role, emp_id, must_change))
    DB.commit()


class Err(Exception):
    def __init__(self, code, msg):
        self.code, self.msg = code, msg


class H(BaseHTTPRequestHandler):
    server_version = "Timesheet/1.0"

    def log_message(self, *a):
        pass

    # ---------- plumbing
    def send(self, code, body, ctype="application/json", headers=None):
        if isinstance(body, (dict, list)):
            body = json.dumps(body, ensure_ascii=False).encode()
        elif isinstance(body, str):
            body = body.encode()
        self.send_response(code)
        self.send_header("Content-Type", ctype)
        self.send_header("Content-Length", str(len(body)))
        self.send_header("X-Content-Type-Options", "nosniff")
        self.send_header("Cache-Control", "no-store")
        for k, v in (headers or {}).items():
            self.send_header(k, v)
        self.end_headers()
        self.wfile.write(body)

    def user(self):
        c = SimpleCookie(self.headers.get("Cookie", ""))
        t = c.get("sid")
        return SESSIONS.get(t.value) if t else None

    def body(self):
        if not hasattr(self, "_body"):
            n = int(self.headers.get("Content-Length") or 0)
            self._body = self.rfile.read(n) if n else b""
        return self._body

    def json_body(self):
        try:
            return json.loads(self.body() or b"{}")
        except ValueError:
            raise Err(400, "invalid JSON")

    def handle_any(self, method):
        u = urlparse(self.path)
        q = {k: v[0] for k, v in parse_qs(u.query).items()}
        try:
            if u.path.startswith("/api/"):
                with LOCK:
                    try:
                        self.api(method, u.path[5:], q)
                    except core.DB_ERRORS:  # connection dropped: reconnect and retry once
                        DB.reconnect()
                        self.api(method, u.path[5:], q)
                    DB.commit()  # ends the read transaction (writes already committed)
            elif method == "GET":
                self.static(u.path)
            else:
                raise Err(405, "method not allowed")
        except Err as e:
            self.rollback_quietly()
            self.send(e.code, {"error": e.msg})
        except Exception as e:  # noqa
            self.rollback_quietly()
            self.send(500, {"error": f"server error: {e}"})

    def rollback_quietly(self):
        try:
            DB.rollback()
        except Exception:
            pass

    do_GET = lambda s: s.handle_any("GET")
    do_POST = lambda s: s.handle_any("POST")
    do_PUT = lambda s: s.handle_any("PUT")
    do_DELETE = lambda s: s.handle_any("DELETE")

    def static(self, path):
        path = "/index.html" if path in ("/", "") else path
        full = os.path.normpath(os.path.join(STATIC, path.lstrip("/")))
        if not full.startswith(STATIC) or not os.path.isfile(full):
            raise Err(404, "not found")
        with open(full, "rb") as f:
            self.send(200, f.read(), mimetypes.guess_type(full)[0] or "application/octet-stream")

    # ---------- authorization helpers
    def need(self, *roles):
        u = self.user()
        if not u:
            raise Err(401, "login required")
        if roles and u["role"] not in roles:
            raise Err(403, "not allowed")
        return u

    def own_emp(self, u, emp_id):
        """Employees may only touch their own data."""
        if u["role"] == "employee" and u["emp_id"] != int(emp_id):
            raise Err(403, "you can only access your own timesheet")

    # ---------- API
    def api(self, m, route, q):
        db = DB
        if route == "login" and m == "POST":
            b = self.json_body()
            r = db.execute("SELECT * FROM users WHERE username=?", (str(b.get("username", "")).strip(),)).fetchone()
            if not r or not secrets.compare_digest(core.hash_pw(str(b.get("password", "")), r["salt"]), r["pw"]):
                raise Err(401, "wrong username or password")
            tok = secrets.token_urlsafe(24)
            SESSIONS[tok] = dict(id=r["id"], username=r["username"], role=r["role"], emp_id=r["emp_id"],
                                 must_change=r["must_change"])
            return self.send(200, SESSIONS[tok], headers={"Set-Cookie": f"sid={tok}; Path=/; HttpOnly; SameSite=Strict"})
        if route == "logout":
            c = SimpleCookie(self.headers.get("Cookie", ""))
            if c.get("sid"):
                SESSIONS.pop(c["sid"].value, None)
            return self.send(200, {"ok": True}, headers={"Set-Cookie": "sid=; Path=/; Max-Age=0"})
        u = self.need()
        if route == "me":
            return self.send(200, dict(u, settings=core.settings(db), statuses=[dict(r) for r in db.execute(
                "SELECT * FROM statuses ORDER BY sort")]))
        if route == "password" and m == "POST":
            b = self.json_body()
            if len(str(b.get("password", ""))) < 6:
                raise Err(400, "password must be at least 6 characters")
            salt = secrets.token_hex(8)
            db.execute("UPDATE users SET salt=?,pw=?,must_change=0 WHERE id=?", (salt, core.hash_pw(b["password"], salt), u["id"]))
            db.commit()
            u["must_change"] = 0
            return self.send(200, {"ok": True})

        # employees ------------------------------------------------
        if route == "employees":
            if m == "GET":
                rows = [dict(r) for r in db.execute("SELECT * FROM employees ORDER BY active DESC, name")]
                if u["role"] == "employee":
                    rows = [dict(id=r["id"], name=r["name"], active=r["active"]) for r in rows if r["id"] == u["emp_id"]]
                return self.send(200, rows)
            self.need("admin", "hr")
            b = self.json_body()
            name = str(b.get("name", "")).strip()
            if not name:
                raise Err(400, "name required")
            if m == "POST":
                try:
                    db.execute("INSERT INTO employees(name,salary,health,std_hours,active) VALUES(?,?,?,?,1)",
                               (name, float(b.get("salary") or 0), float(b.get("health") or 0), b.get("std_hours") or None))
                except Exception:
                    DB.rollback()
                    raise Err(400, "employee name already exists")
                eid = db.execute("SELECT id FROM employees WHERE name=?", (name,)).fetchone()["id"]
                login = None
                if b.get("create_login"):
                    login = self.make_login(eid, name)
                db.commit()
                return self.send(200, {"id": eid, "login": login})
            if m == "PUT":
                db.execute("UPDATE employees SET name=?,salary=?,health=?,std_hours=?,active=?,note=? WHERE id=?",
                           (name, float(b.get("salary") or 0), float(b.get("health") or 0), b.get("std_hours") or None,
                            1 if b.get("active", 1) else 0, b.get("note", ""), int(b["id"])))
                if b.get("month"):  # salary effective from a month onwards
                    db.execute("INSERT OR REPLACE INTO pay_history VALUES(?,?,?,?)",
                               (int(b["id"]), b["month"], float(b.get("salary") or 0), float(b.get("health") or 0)))
                db.commit()
                return self.send(200, {"ok": True})
        if route == "employees/login" and m == "POST":
            self.need("admin", "hr")
            b = self.json_body()
            e = db.execute("SELECT * FROM employees WHERE id=?", (int(b["emp_id"]),)).fetchone()
            if not e:
                raise Err(404, "no such employee")
            return self.send(200, self.make_login(e["id"], e["name"], reset=True))

        # projects -------------------------------------------------
        if route == "projects":
            if m == "GET":
                return self.send(200, [dict(r) for r in db.execute("SELECT * FROM projects ORDER BY active DESC, name")])
            self.need("admin", "hr")
            b = self.json_body()
            if m == "POST":
                try:
                    db.execute("INSERT INTO projects(name) VALUES(?)", (str(b.get("name", "")).strip(),))
                except Exception:
                    DB.rollback()
                    raise Err(400, "project name missing or already exists")
            elif m == "PUT":
                db.execute("UPDATE projects SET name=?,active=? WHERE id=?",
                           (str(b["name"]).strip(), 1 if b.get("active", 1) else 0, int(b["id"])))
            db.commit()
            return self.send(200, {"ok": True})

        # timesheet ------------------------------------------------
        if route == "timesheet" and m == "GET":
            emp = int(q.get("emp") or (u["emp_id"] or 0))
            self.own_emp(u, emp)
            month = q.get("month") or dt.date.today().strftime("%Y-%m")
            s = core.settings(db)
            start, end = core.period_for(month, s["cycle_start_day"])
            return self.send(200, dict(start=start.isoformat(), end=end.isoformat(), days=core.timesheet(db, emp, start, end)))
        if route == "entry" and m in ("PUT", "DELETE"):
            b = self.json_body()
            emp = int(b["emp_id"])
            self.own_emp(u, emp)
            date = dt.date.fromisoformat(b["date"]).isoformat()
            if m == "DELETE":
                db.execute("DELETE FROM entries WHERE emp_id=? AND date=?", (emp, date))
                db.execute("DELETE FROM project_hours WHERE emp_id=? AND date=?", (emp, date))
                db.commit()
                return self.send(200, {"ok": True})
            status = b.get("status") or ""
            kmap = core.kinds(db)
            if status and status not in kmap:
                raise Err(400, "unknown status")
            tin, tout = b.get("time_in") or "", b.get("time_out") or ""
            for t in (tin, tout):
                if t and not re.fullmatch(r"([01]\d|2[0-3]):[0-5]\d", t):
                    raise Err(400, "time must be HH:MM")
            projects = {int(k): float(v) for k, v in (b.get("projects") or {}).items() if v not in ("", None) and float(v) > 0}
            dh = float(core.settings(db)["day_hours"])
            day = core.day_calc(kmap.get(status), tin, tout, dh)
            total = round(sum(projects.values()), 2)
            if projects and abs(total - round(day["hours"], 2)) > 0.01:
                raise Err(400, f"project hours ({total}) must equal the day's worked hours ({round(day['hours'], 2)})")
            db.execute("INSERT OR REPLACE INTO entries(emp_id,date,status,time_in,time_out,note) VALUES(?,?,?,?,?,?)",
                       (emp, date, status, tin, tout, b.get("note", "")))
            db.execute("DELETE FROM project_hours WHERE emp_id=? AND date=?", (emp, date))
            for pid, h in projects.items():
                db.execute("INSERT INTO project_hours VALUES(?,?,?,?)", (emp, date, pid, h))
            db.commit()
            return self.send(200, dict(date=date, **day))

        # payroll & reports ---------------------------------------
        if route == "payroll" and m == "GET":
            month = q.get("month") or dt.date.today().strftime("%Y-%m")
            p = core.payroll(db, month)
            if u["role"] == "employee":
                p["rows"] = [r for r in p["rows"] if r["emp_id"] == u["emp_id"]]
            return self.send(200, p)
        if route == "adjustments":
            self.need("admin", "hr")
            if m == "POST":
                b = self.json_body()
                if b.get("kind") not in ("credit", "debit", "advance"):
                    raise Err(400, "kind must be credit, debit or advance")
                db.execute("INSERT INTO adjustments(emp_id,month,kind,amount,note) VALUES(?,?,?,?,?)",
                           (int(b["emp_id"]), b["month"], b["kind"], float(b["amount"]), b.get("note", "")))
            elif m == "DELETE":
                db.execute("DELETE FROM adjustments WHERE id=?", (int(q["id"]),))
            db.commit()
            return self.send(200, {"ok": True})
        if route == "report/projects" and m == "GET":
            self.need("admin", "hr")
            s = core.settings(db)
            if q.get("month"):
                a, b2 = core.period_for(q["month"], s["cycle_start_day"])
                start, end = a.isoformat(), b2.isoformat()
            else:
                start, end = q["from"], q["to"]
            return self.send(200, dict(start=start, end=end, rows=core.project_report(db, start, end)))
        if route.startswith("export/") and m == "GET":
            xl = "application/vnd.openxmlformats-officedocument.spreadsheetml.sheet"
            if route == "export/payroll":
                self.need("admin", "hr")
                data, name = core.export_payroll(db, q["month"]), f"payroll-{q['month']}.xlsx"
            elif route == "export/timesheet":
                self.own_emp(u, q["emp"])
                data, name = core.export_timesheet(db, int(q["emp"]), q["month"]), f"timesheet-{q['emp']}-{q['month']}.xlsx"
            elif route == "export/projects":
                self.need("admin", "hr")
                s = core.settings(db)
                a, b2 = core.period_for(q["month"], s["cycle_start_day"])
                data, name = core.export_projects(db, a.isoformat(), b2.isoformat()), f"projects-{q['month']}.xlsx"
            else:
                raise Err(404, "not found")
            return self.send(200, data, xl, {"Content-Disposition": f'attachment; filename="{name}"'})

        # admin ----------------------------------------------------
        if route == "settings":
            self.need("admin")
            if m == "PUT":
                b = self.json_body()
                for k in core.DEFAULT_SETTINGS:
                    if k in b:
                        db.execute("INSERT OR REPLACE INTO settings VALUES(?,?)", (k, str(b[k])))
                for s in b.get("statuses", []):
                    if s.get("kind") in ("work", "leave", "off", "absent"):
                        db.execute("UPDATE statuses SET kind=?,label_en=? WHERE code=?", (s["kind"], s.get("label_en", ""), s["code"]))
                db.commit()
                core.invalidate_cache()
            return self.send(200, core.settings(db))
        if route == "users":
            self.need("admin")
            if m == "GET":
                return self.send(200, [dict(r) for r in db.execute(
                    "SELECT u.id,u.username,u.role,u.emp_id,e.name emp FROM users u LEFT JOIN employees e ON e.id=u.emp_id ORDER BY u.role,u.username")])
            if m == "POST":
                b = self.json_body()
                if b.get("role") not in ROLES or len(str(b.get("password", ""))) < 6:
                    raise Err(400, "valid role and a password of 6+ characters required")
                try:
                    new_user(b["username"].strip(), b["password"], b["role"], b.get("emp_id") or None)
                except Exception:
                    DB.rollback()
                    raise Err(400, "username already exists")
                return self.send(200, {"ok": True})
            if m == "DELETE":
                if int(q["id"]) == u["id"]:
                    raise Err(400, "you cannot delete yourself")
                db.execute("DELETE FROM users WHERE id=?", (int(q["id"]),))
                db.commit()
                return self.send(200, {"ok": True})
        if route == "import" and m == "POST":
            self.need("admin")
            data = self.body()
            if q.get("kind") == "salaries":
                return self.send(200, core.import_salaries(db, data))
            return self.send(200, core.import_timesheet(db, data))
        raise Err(404, "unknown endpoint")

    def make_login(self, emp_id, name, reset=False):
        """Create (or reset) the login for an employee with a one-time temporary password."""
        base = re.sub(r"[^a-z0-9]+", ".", name.lower()).strip(".") or f"emp{emp_id}"
        tmp = secrets.token_urlsafe(6)
        row = DB.execute("SELECT id,username FROM users WHERE emp_id=?", (emp_id,)).fetchone()
        salt = secrets.token_hex(8)
        if row:
            DB.execute("UPDATE users SET salt=?,pw=?,must_change=1 WHERE id=?", (salt, core.hash_pw(tmp, salt), row["id"]))
            username = row["username"]
        else:
            username, i = base, 1
            while DB.execute("SELECT 1 FROM users WHERE username=?", (username,)).fetchone():
                i += 1
                username = f"{base}{i}"
            new_user(username, tmp, "employee", emp_id, 1)
        DB.commit()
        return {"username": username, "password": tmp}


if __name__ == "__main__":
    port = int(os.environ.get("PORT", sys.argv[1] if len(sys.argv) > 1 else 8000))
    host = os.environ.get("HOST", "127.0.0.1")
    where = "Supabase/Postgres (DATABASE_URL)" if core.DATABASE_URL else f"SQLite file {core.DB_PATH}"
    print(f"Database: {where}")
    print(f"Timesheet app running at http://{host}:{port}   (first login: admin / admin - change it!)")
    ThreadingHTTPServer((host, port), H).serve_forever()
