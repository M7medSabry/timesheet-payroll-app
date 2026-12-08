#!/usr/bin/env python3
"""Copy an existing SQLite database (data/timesheet.db) into Supabase/Postgres.

    set DATABASE_URL=postgresql://...        (Windows)   |   export DATABASE_URL=...   (Mac/Linux)
    python migrate_to_supabase.py [path\\to\\timesheet.db]

The target must be empty (only the default settings/statuses/admin that the app creates on first start are replaced).
"""
import os
import sqlite3
import sys

os.environ.setdefault("TS_DB", "")
import core  # noqa: E402

if not core.DATABASE_URL:
    sys.exit("Set DATABASE_URL first (see README).")
src_path = sys.argv[1] if len(sys.argv) > 1 else core.DB_PATH
if not os.path.exists(src_path):
    sys.exit(f"SQLite file not found: {src_path}")

src = sqlite3.connect(src_path)
src.row_factory = sqlite3.Row
dst = core.connect()
dst.init_schema()

if dst.execute("SELECT 1 FROM entries LIMIT 1").fetchone() or dst.execute("SELECT 1 FROM employees LIMIT 1").fetchone():
    sys.exit("The Supabase database already has employees/entries - refusing to overwrite. Use an empty project.")

# order matters: parents before children
TABLES = [("employees", True), ("projects", True), ("statuses", False), ("settings", False), ("users", True),
          ("pay_history", False), ("entries", False), ("project_hours", False), ("adjustments", True)]
for t in ("users", "settings", "statuses"):   # drop defaults created by init so the copy is exact
    dst.execute(f"DELETE FROM {t}")
for table, has_identity in TABLES:
    rows = [dict(r) for r in src.execute(f"SELECT * FROM {table}")]
    if not rows:
        print(f"{table:14s} 0")
        continue
    cols = list(rows[0].keys())
    sql = f"INSERT INTO {table}({','.join(cols)}) VALUES({','.join('?' * len(cols))})"
    if dst.pg and has_identity:
        sql = sql.replace(") VALUES", ") OVERRIDING SYSTEM VALUE VALUES")
    dst.executemany(sql, [tuple(r[c] for c in cols) for r in rows])
    if dst.pg and has_identity:
        dst.execute(f"SELECT setval(pg_get_serial_sequence('{table}','id'), (SELECT max(id) FROM {table}))")
    print(f"{table:14s} {len(rows)}")
dst.commit()
print("Done. Start the app with DATABASE_URL set and log in with your existing accounts.")
