"""Database, payroll engine, Excel import/export for the Timesheet & Payroll app."""
import calendar
import datetime as dt
import hashlib
import io
import os
import re
import secrets
import sqlite3
import difflib

try:  # only needed when DATABASE_URL points at Postgres / Supabase
    import psycopg
    from psycopg.rows import dict_row
except ImportError:  # pragma: no cover
    psycopg = None

DATABASE_URL = os.environ.get("DATABASE_URL", "").strip()
DB_PATH = os.environ.get("TS_DB", os.path.join(os.path.dirname(os.path.abspath(__file__)), "data", "timesheet.db"))

# code (stored in entries.status), English label, kind
# kinds: work = hours from time in/out | leave = paid day (credits a standard day)
#        off = weekly day off (any hours worked are all overtime) | absent = unpaid day (deducted)
DEFAULT_STATUSES = [
    ("عمل", "Work", "work"),
    ("عمل من المنزل", "Work from home", "work"),
    ("إذن", "Permission", "work"),
    ("غياب", "Absence", "absent"),
    ("أجازة", "Leave (unpaid)", "absent"),
    ("أجازة سنوية", "Annual leave", "leave"),
    ("أجازة رسمية", "Official holiday", "leave"),
    ("أجازة مرضية", "Sick leave", "leave"),
    ("عطلة أسبوعية", "Weekly day off", "off"),
    ("كورس ريفيت", "Revit course", "leave"),
]
DEFAULT_SETTINGS = {
    "company": "QINWAN",
    "day_hours": "9",          # standard working day; hours beyond this are overtime
    "std_hours": "192",        # standard monthly hours used for the hourly rate
    "ot_mult": "1.25",         # overtime multiplier
    "cycle_start_day": "27",   # payroll month runs from this day of previous month to the day before it
    "annual_leave_days": "21",
    "currency": "EGP",
}

SCHEMA = """
CREATE TABLE IF NOT EXISTS users(id INTEGER PRIMARY KEY, username TEXT UNIQUE, salt TEXT, pw TEXT, role TEXT, emp_id INTEGER, must_change INTEGER DEFAULT 0);
CREATE TABLE IF NOT EXISTS settings(key TEXT PRIMARY KEY, value TEXT);
CREATE TABLE IF NOT EXISTS statuses(code TEXT PRIMARY KEY, label_en TEXT, kind TEXT, sort INTEGER);
CREATE TABLE IF NOT EXISTS employees(id INTEGER PRIMARY KEY, name TEXT UNIQUE, salary REAL DEFAULT 0, health REAL DEFAULT 0,
    std_hours REAL, active INTEGER DEFAULT 1, note TEXT DEFAULT '');
CREATE TABLE IF NOT EXISTS pay_history(emp_id INTEGER, month TEXT, salary REAL, health REAL, PRIMARY KEY(emp_id, month));
CREATE TABLE IF NOT EXISTS projects(id INTEGER PRIMARY KEY, name TEXT UNIQUE, active INTEGER DEFAULT 1);
CREATE TABLE IF NOT EXISTS entries(emp_id INTEGER, date TEXT, status TEXT, time_in TEXT, time_out TEXT, note TEXT DEFAULT '',
    PRIMARY KEY(emp_id, date));
CREATE TABLE IF NOT EXISTS project_hours(emp_id INTEGER, date TEXT, project_id INTEGER, hours REAL,
    PRIMARY KEY(emp_id, date, project_id));
CREATE TABLE IF NOT EXISTS adjustments(id INTEGER PRIMARY KEY, emp_id INTEGER, month TEXT, kind TEXT, amount REAL, note TEXT DEFAULT '');
CREATE INDEX IF NOT EXISTS idx_entries_date ON entries(date);
"""


# Tables whose "INSERT OR REPLACE/IGNORE" must become "ON CONFLICT" on Postgres: name -> (columns, primary key)
_TABLES = {
    "settings": (["key", "value"], ["key"]),
    "statuses": (["code", "label_en", "kind", "sort"], ["code"]),
    "pay_history": (["emp_id", "month", "salary", "health"], ["emp_id", "month"]),
    "entries": (["emp_id", "date", "status", "time_in", "time_out", "note"], ["emp_id", "date"]),
    "project_hours": (["emp_id", "date", "project_id", "hours"], ["emp_id", "date", "project_id"]),
}
_OR = re.compile(r"INSERT OR (IGNORE|REPLACE) INTO (\w+)\s*(?:\(([^)]*)\))?\s*(VALUES.*)$", re.S | re.I)


def to_pg(sql):
    """Translate the app's SQLite-flavoured SQL to Postgres."""
    m = _OR.match(sql.strip())
    if m:
        mode, table, cols, rest = m.groups()
        known = _TABLES.get(table)
        cols_l = [c.strip() for c in cols.split(",")] if cols else (known[0] if known else None)
        base = f"INSERT INTO {table}" + (f"({','.join(cols_l)})" if cols_l else "") + f" {rest}"
        pk = known[1] if known else None
        upd = [c for c in (cols_l or []) if pk and c not in pk]
        if mode.upper() == "REPLACE" and pk and upd:
            sql = base + f" ON CONFLICT({','.join(pk)}) DO UPDATE SET " + ",".join(f"{c}=EXCLUDED.{c}" for c in upd)
        else:
            sql = base + " ON CONFLICT DO NOTHING"
    return sql.replace("?", "%s")


class Conn:
    """One connection object for both backends: SQLite (default, a local file) or
    Postgres/Supabase (set the DATABASE_URL environment variable)."""

    def __init__(self):
        self.pg = bool(DATABASE_URL)
        self.raw = None
        self.connect()

    def connect(self):
        if self.pg:
            if psycopg is None:
                raise RuntimeError('DATABASE_URL is set but the Postgres driver is missing. Run: pip install "psycopg[binary]"')
            extra = {} if "sslmode=" in DATABASE_URL else {"sslmode": "require"}
            # prepare_threshold=None keeps it compatible with Supabase's connection poolers
            self.raw = psycopg.connect(DATABASE_URL, row_factory=dict_row, connect_timeout=15,
                                       prepare_threshold=None, **extra)
        else:
            os.makedirs(os.path.dirname(DB_PATH), exist_ok=True)
            self.raw = sqlite3.connect(DB_PATH, check_same_thread=False, timeout=30)
            self.raw.row_factory = sqlite3.Row
            self.raw.execute("PRAGMA foreign_keys=ON")

    def reconnect(self):
        try:
            self.raw.close()
        except Exception:
            pass
        self.connect()

    def execute(self, sql, params=()):
        return self.raw.execute(to_pg(sql) if self.pg else sql, params)

    def executemany(self, sql, rows):
        cur = self.raw.cursor()
        cur.executemany(to_pg(sql) if self.pg else sql, rows)
        return cur

    def commit(self):
        self.raw.commit()

    def rollback(self):
        self.raw.rollback()

    def init_schema(self):
        if self.pg:
            sql = open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "supabase_schema.sql"), encoding="utf8").read()
            sql = "\n".join(l for l in sql.splitlines() if not l.strip().startswith("--"))
            for stmt in sql.split(";"):
                if stmt.strip():
                    self.raw.execute(stmt)
        else:
            self.raw.executescript(SCHEMA)
        self.raw.commit()


def connect():
    return Conn()


# errors that mean 'the connection to the database was lost' (e.g. Supabase closed an idle connection)
DB_ERRORS = (psycopg.OperationalError, psycopg.InterfaceError) if psycopg else ()


def hash_pw(pw, salt):
    return hashlib.pbkdf2_hmac("sha256", pw.encode(), salt.encode(), 120_000).hex()


def init_db(db):
    db.init_schema()
    for k, v in DEFAULT_SETTINGS.items():
        db.execute("INSERT OR IGNORE INTO settings VALUES(?,?)", (k, v))
    for i, (code, en, kind) in enumerate(DEFAULT_STATUSES):
        db.execute("INSERT OR IGNORE INTO statuses VALUES(?,?,?,?)", (code, en, kind, i))
    if not db.execute("SELECT 1 FROM users").fetchone():
        salt = secrets.token_hex(8)
        db.execute("INSERT INTO users(username,salt,pw,role,must_change) VALUES(?,?,?,?,1)", ("admin", salt, hash_pw("admin", salt), "admin"))
    db.commit()


_CACHE = {}


def invalidate_cache():
    _CACHE.clear()


def settings(db):
    if "settings" not in _CACHE:
        _CACHE["settings"] = {r["key"]: r["value"] for r in db.execute("SELECT key,value FROM settings")}
    return dict(_CACHE["settings"])


# ---------------------------------------------------------------- time helpers
def parse_t(s):
    if not s:
        return None
    h, m = str(s).split(":")[:2]
    return int(h) * 60 + int(m)


def fmt_t(minutes):
    return f"{minutes // 60:02d}:{minutes % 60:02d}"


def worked_minutes(tin, tout):
    a, b = parse_t(tin), parse_t(tout)
    if a is None or b is None:
        return 0
    if b < a:  # worked past midnight
        b += 24 * 60
    return b - a


def period_for(month, cycle_day):
    """Return (start, end) dates for payroll month 'YYYY-MM'."""
    y, m = int(month[:4]), int(month[5:7])
    cycle_day = int(cycle_day)
    if cycle_day <= 1:
        return dt.date(y, m, 1), dt.date(y, m, calendar.monthrange(y, m)[1])
    py, pm = (y, m - 1) if m > 1 else (y - 1, 12)
    start = dt.date(py, pm, min(cycle_day, calendar.monthrange(py, pm)[1]))
    end = dt.date(y, m, min(cycle_day, calendar.monthrange(y, m)[1])) - dt.timedelta(days=1)
    return start, end


def day_calc(status_kind, tin, tout, day_hours):
    """Per-day figures in hours: worked, overtime, paid leave credit, absent flag."""
    h = worked_minutes(tin, tout) / 60
    if status_kind == "work":
        return dict(hours=h, overtime=max(0.0, h - day_hours), credit=0.0, absent=0)
    if status_kind == "off":
        return dict(hours=h, overtime=h, credit=0.0, absent=0)
    if status_kind == "leave":
        return dict(hours=0.0, overtime=0.0, credit=day_hours, absent=0)
    if status_kind == "absent":
        return dict(hours=0.0, overtime=0.0, credit=0.0, absent=1)
    return dict(hours=h, overtime=0.0, credit=0.0, absent=0)


def kinds(db):
    if "kinds" not in _CACHE:
        _CACHE["kinds"] = {r["code"]: r["kind"] for r in db.execute("SELECT code,kind FROM statuses")}
    return dict(_CACHE["kinds"])


def timesheet(db, emp_id, start, end, rows=None, with_projects=True):
    st = settings(db)
    dh = float(st["day_hours"])
    kmap = kinds(db)
    if rows is None:
        rows = {r["date"]: dict(r) for r in db.execute(
            "SELECT * FROM entries WHERE emp_id=? AND date BETWEEN ? AND ?", (emp_id, start.isoformat(), end.isoformat()))}
    ph = {}
    if with_projects:
        for r in db.execute("SELECT date,project_id,hours FROM project_hours WHERE emp_id=? AND date BETWEEN ? AND ?",
                            (emp_id, start.isoformat(), end.isoformat())):
            ph.setdefault(r["date"], {})[str(r["project_id"])] = r["hours"]
    out = []
    d = start
    while d <= end:
        iso = d.isoformat()
        e = rows.get(iso, {})
        status = e.get("status") or ""
        c = day_calc(kmap.get(status), e.get("time_in"), e.get("time_out"), dh) if status else \
            dict(hours=0.0, overtime=0.0, credit=0.0, absent=0)
        out.append(dict(date=iso, dow=d.strftime("%a"), status=status, time_in=e.get("time_in") or "",
                        time_out=e.get("time_out") or "", note=e.get("note") or "", projects=ph.get(iso, {}), **c))
        d += dt.timedelta(days=1)
    return out


def pay_for(hist, emp, month):
    """hist: {emp_id: [(month, salary, health), ...] sorted by month}."""
    rows = hist.get(emp["id"])
    if not rows:
        return emp["salary"], emp["health"]
    before = [r for r in rows if r[0] <= month]
    if before:
        return before[-1][1], before[-1][2]
    return 0.0, 0.0  # has pay history, but none yet for this month


def payroll(db, month):
    st = settings(db)
    dh, std, mult = float(st["day_hours"]), float(st["std_hours"]), float(st["ot_mult"])
    start, end = period_for(month, st["cycle_start_day"])
    adj = {}
    for a in db.execute("SELECT * FROM adjustments WHERE month=? ORDER BY id", (month,)):
        adj.setdefault(a["emp_id"], []).append(dict(a))
    # a few bulk queries instead of several per employee (matters when the database is remote)
    by_emp = {}
    for r in db.execute("SELECT * FROM entries WHERE date BETWEEN ? AND ?", (start.isoformat(), end.isoformat())):
        by_emp.setdefault(r["emp_id"], {})[r["date"]] = dict(r)
    hist = {}
    for r in db.execute("SELECT emp_id,month,salary,health FROM pay_history ORDER BY month"):
        hist.setdefault(r["emp_id"], []).append((r["month"], r["salary"], r["health"]))
    res = []
    for emp in db.execute("SELECT * FROM employees ORDER BY active DESC, name").fetchall():
        ts = timesheet(db, emp["id"], start, end, rows=by_emp.get(emp["id"], {}), with_projects=False)
        has_data = any(t["status"] for t in ts)
        if not emp["active"] and not has_data:
            continue
        salary, health = pay_for(hist, emp, month)
        if not has_data and not salary:
            continue
        hrs = sum(t["hours"] for t in ts)
        ot = sum(t["overtime"] for t in ts)
        credit = sum(t["credit"] for t in ts)
        absent = sum(t["absent"] for t in ts)
        sh = emp["std_hours"] or std
        rate = salary / sh if sh else 0
        ot_pay = ot * rate * mult
        absent_ded = absent * dh * rate
        cr = sum(a["amount"] for a in adj.get(emp["id"], []) if a["kind"] == "credit")
        de = sum(a["amount"] for a in adj.get(emp["id"], []) if a["kind"] in ("debit", "advance"))
        net = salary + health + ot_pay - absent_ded + cr - de
        res.append(dict(emp_id=emp["id"], name=emp["name"], active=emp["active"], salary=salary, health=health,
                        std_hours=sh, hours=round(hrs, 4), leave_credit=round(credit, 2), total_hours=round(hrs + credit, 4),
                        overtime=round(ot, 4), absent_days=absent, rate=rate, overtime_pay=round(ot_pay, 2),
                        absence_deduction=round(absent_ded, 2), credits=round(cr, 2), debits=round(de, 2),
                        net=round(net, 2), adjustments=adj.get(emp["id"], []), has_data=has_data))
    return dict(month=month, start=start.isoformat(), end=end.isoformat(), rows=res)


def project_report(db, start, end):
    q = """SELECT e.name emp, p.name project, SUM(h.hours) hours FROM project_hours h
           JOIN employees e ON e.id=h.emp_id JOIN projects p ON p.id=h.project_id
           WHERE h.date BETWEEN ? AND ? GROUP BY e.id,p.id ORDER BY p.name,e.name"""
    return [dict(r) for r in db.execute(q, (start, end))]


# ---------------------------------------------------------------- Excel import
def _tstr(v):
    if v is None or v == "":
        return ""
    if isinstance(v, dt.datetime):
        v = v.time()
    if isinstance(v, dt.time):
        return f"{v.hour:02d}:{v.minute:02d}"
    if isinstance(v, dt.timedelta):
        m = int(v.total_seconds() // 60)
        return fmt_t(m % (24 * 60))
    return ""


def _hours(v):
    if isinstance(v, dt.timedelta):
        return v.total_seconds() / 3600
    if isinstance(v, dt.time):
        return v.hour + v.minute / 60
    if isinstance(v, (int, float)):
        return float(v) * 24 if 0 < v < 1 else float(v)
    return 0.0


def import_timesheet(db, data, only_data_after=None):
    """Import a workbook in the company's timesheet layout (one sheet per employee, header on row 13)."""
    import openpyxl
    import warnings
    warnings.simplefilter("ignore")
    wb = openpyxl.load_workbook(io.BytesIO(data), data_only=True)
    known = set(kinds(db))
    stats = dict(employees=0, entries=0, project_rows=0, skipped_sheets=[], new_statuses=[])
    for ws in wb.worksheets:
        if ws["A13"].value != "Month" or ws["D13"].value != "Status":
            stats["skipped_sheets"].append(ws.title)
            continue
        name = ws.title.strip()
        emp = db.execute("SELECT id FROM employees WHERE lower(name)=lower(?)", (name,)).fetchone()
        if not emp:
            db.execute("INSERT INTO employees(name,active) VALUES(?,?)", (name, 0 if ws.sheet_state != "visible" else 1))
            emp = db.execute("SELECT id FROM employees WHERE name=?", (name,)).fetchone()
            stats["employees"] += 1
        eid = emp["id"]
        proj_cols = {}
        for c in range(8, 14):
            pn = ws.cell(13, c).value
            if pn and not str(pn).strip().lower().startswith(("project ", "prohect ")):
                row = db.execute("SELECT id FROM projects WHERE name=?", (str(pn).strip(),)).fetchone()
                if not row:
                    db.execute("INSERT INTO projects(name) VALUES(?)", (str(pn).strip(),))
                    row = db.execute("SELECT id FROM projects WHERE name=?", (str(pn).strip(),)).fetchone()
                proj_cols[c] = row["id"]
        entry_rows, ph_rows = [], []
        for r in range(14, ws.max_row + 1):
            d = ws.cell(r, 2).value
            if not isinstance(d, (dt.datetime, dt.date)):
                continue
            d = d.date() if isinstance(d, dt.datetime) else d
            status = ws.cell(r, 4).value
            if not status:
                continue
            status = str(status).strip()
            if status not in known:
                db.execute("INSERT INTO statuses VALUES(?,?,?,?)", (status, status, "work", 99))
                known.add(status)
                stats["new_statuses"].append(status)
            entry_rows.append((eid, d.isoformat(), status, _tstr(ws.cell(r, 5).value), _tstr(ws.cell(r, 6).value)))
            stats["entries"] += 1
            for c, pid in proj_cols.items():
                h = _hours(ws.cell(r, c).value)
                if h > 0:
                    ph_rows.append((eid, d.isoformat(), pid, round(h, 2)))
                    stats["project_rows"] += 1
        if entry_rows:  # batched: far fewer round trips to a remote database
            db.executemany("INSERT OR REPLACE INTO entries(emp_id,date,status,time_in,time_out) VALUES(?,?,?,?,?)", entry_rows)
        if ph_rows:
            db.executemany("INSERT OR REPLACE INTO project_hours VALUES(?,?,?,?)", ph_rows)
    db.commit()
    invalidate_cache()
    return stats


# Salary-file names -> timesheet names (spelling differs between the two workbooks)
NAME_ALIASES = {"gehad rizk": "Gehad Rezk", "zeiad": "Zeyad Ashraf", "ibrahiem attalah": "Ebrahim Atallah",
                "basma elbehery": "Basma Mohamed"}


def import_salaries(db, data, month_sheets=None):
    """Read monthly 'SALARY' and 'HEALTH' columns from the salary workbook into pay_history."""
    import openpyxl
    import warnings
    warnings.simplefilter("ignore")
    wb = openpyxl.load_workbook(io.BytesIO(data), data_only=True)
    names = {r["name"].lower(): r["id"] for r in db.execute("SELECT id,name FROM employees")}
    months = ["JAN", "FEB", "MARCH", "APRIL", "MAY", "JUNE", "JULY", "AUG", "SEP", "OCT", "NOV", "DEC"]
    created, n = set(), 0
    unmatched = set()
    for i, mname in enumerate(months, 1):
        ws = next((w for w in wb.worksheets if w.title.upper().startswith(mname + " ") or w.title.upper() == mname), None)
        if not ws:
            continue
        for r in range(4, ws.max_row + 1):
            nm, sal, health = ws.cell(r, 2).value, ws.cell(r, 3).value, ws.cell(r, 4).value
            if not nm or not isinstance(sal, (int, float)) or r > 40:
                continue
            key = str(nm).strip().lower()
            if re.search(r"[\u0600-\u06FF]", key) or key.startswith("home"):
                continue  # expense lines (rent, bills...) and status legend rows are not staff
            key = NAME_ALIASES.get(key, key).lower()
            eid = names.get(key)
            if not eid:
                m = difflib.get_close_matches(key, list(names), n=1, cutoff=0.8)
                eid = names[m[0]] if m else None
            if not eid:
                # staff who appear in the salary file but have no timesheet sheet
                db.execute("INSERT OR IGNORE INTO employees(name,active) VALUES(?,1)", (str(nm).strip().title(),))
                eid = db.execute("SELECT id FROM employees WHERE name=?", (str(nm).strip().title(),)).fetchone()["id"]
                names[key] = eid
                created.add(str(nm).strip().title())
            db.execute("INSERT OR REPLACE INTO pay_history VALUES(?,?,?,?)",
                       (eid, f"2026-{i:02d}", float(sal), float(health) if isinstance(health, (int, float)) else 0.0))
            db.execute("UPDATE employees SET salary=?, health=? WHERE id=?",
                       (float(sal), float(health) if isinstance(health, (int, float)) else 0.0, eid))
            n += 1
    db.commit()
    return dict(pay_rows=n, employees_created=sorted(created))


# ---------------------------------------------------------------- Excel export
def export_payroll(db, month):
    import openpyxl
    from openpyxl.styles import Font, PatternFill, Alignment
    p = payroll(db, month)
    wb = openpyxl.Workbook()
    ws = wb.active
    ws.title = f"Payroll {month}"
    ws.append([f"Payroll {month}  ({p['start']} to {p['end']})"])
    ws["A1"].font = Font(bold=True, size=13)
    hdr = ["Employee", "Salary", "Health", "Worked hrs", "Leave credit hrs", "Overtime hrs", "Hourly rate", "Overtime pay",
           "Absent days", "Absence deduction", "Credits", "Debits/advances", "Net salary"]
    ws.append(hdr)
    for c in ws[2]:
        c.font = Font(bold=True, color="FFFFFF")
        c.fill = PatternFill("solid", fgColor="1F4E78")
        c.alignment = Alignment(horizontal="center", wrap_text=True)
    first = 3
    for i, r in enumerate(p["rows"]):
        n = first + i
        ws.append([r["name"], r["salary"], r["health"], r["hours"], r["leave_credit"], r["overtime"], None, None,
                   r["absent_days"], None, r["credits"], r["debits"], None])
        ws[f"G{n}"] = f"=B{n}/{r['std_hours']}"
        ws[f"H{n}"] = f"=F{n}*G{n}*{settings(db)['ot_mult']}"
        ws[f"J{n}"] = f"=I{n}*{settings(db)['day_hours']}*G{n}"
        ws[f"M{n}"] = f"=B{n}+C{n}+H{n}-J{n}+K{n}-L{n}"
    last = first + len(p["rows"]) - 1
    tot = last + 1
    ws[f"A{tot}"] = "Total"
    for col in "BCDEFHIJKLM":
        ws[f"{col}{tot}"] = f"=SUM({col}{first}:{col}{last})"
        ws[f"{col}{tot}"].font = Font(bold=True)
    ws[f"A{tot}"].font = Font(bold=True)
    for row in ws.iter_rows(min_row=first, max_row=tot, min_col=2, max_col=13):
        for c in row:
            c.number_format = "#,##0.00"
    ws.column_dimensions["A"].width = 24
    for col in "BCDEFGHIJKLM":
        ws.column_dimensions[col].width = 15
    ws.freeze_panes = "B3"
    bio = io.BytesIO()
    wb.save(bio)
    return bio.getvalue()


def export_timesheet(db, emp_id, month):
    import openpyxl
    from openpyxl.styles import Font, PatternFill
    st = settings(db)
    start, end = period_for(month, st["cycle_start_day"])
    emp = db.execute("SELECT * FROM employees WHERE id=?", (emp_id,)).fetchone()
    projs = list(db.execute("SELECT * FROM projects ORDER BY name"))
    ts = timesheet(db, emp_id, start, end)
    wb = openpyxl.Workbook()
    ws = wb.active
    ws.title = emp["name"][:30]
    ws.append([st["company"], "Report Working Hours", emp["name"], month])
    ws.append([])
    ws.append(["Date", "Day", "Status", "Time in", "Time out", "Worked hrs", "Overtime hrs"] + [p["name"] for p in projs])
    for c in ws[3]:
        c.font = Font(bold=True, color="FFFFFF")
        c.fill = PatternFill("solid", fgColor="1F4E78")
    for t in ts:
        ws.append([t["date"], t["dow"], t["status"], t["time_in"], t["time_out"], round(t["hours"], 2), round(t["overtime"], 2)]
                  + [t["projects"].get(str(p["id"]), None) for p in projs])
    n = len(ts) + 3
    ws.append(["Total", "", "", "", "", f"=SUM(F4:F{n})", f"=SUM(G4:G{n})"] +
              [f"=SUM({openpyxl.utils.get_column_letter(8 + i)}4:{openpyxl.utils.get_column_letter(8 + i)}{n})" for i in range(len(projs))])
    ws.column_dimensions["C"].width = 18
    bio = io.BytesIO()
    wb.save(bio)
    return bio.getvalue()


def export_projects(db, start, end):
    import openpyxl
    from openpyxl.styles import Font
    rows = project_report(db, start, end)
    wb = openpyxl.Workbook()
    ws = wb.active
    ws.title = "Project hours"
    ws.append(["Project", "Employee", "Hours"])
    for c in ws[1]:
        c.font = Font(bold=True)
    for r in rows:
        ws.append([r["project"], r["emp"], r["hours"]])
    ws.append(["Total", "", f"=SUM(C2:C{len(rows) + 1})"])
    ws.column_dimensions["A"].width = 28
    ws.column_dimensions["B"].width = 24
    bio = io.BytesIO()
    wb.save(bio)
    return bio.getvalue()
