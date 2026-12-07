# Timesheet & Payroll

Replaces the monthly Excel timesheets + salary workbook.

## Run
    python3 server.py            # http://127.0.0.1:8000
    PORT=8080 HOST=0.0.0.0 python3 server.py   # make it reachable on your office network

Needs Python 3.9+ and `openpyxl` (only for Excel import/export): `pip install openpyxl`.
Data lives in `data/timesheet.db` (SQLite) - back up that one file.

First login: `admin` / `admin` (you must change the password immediately).
For internet access put it behind HTTPS (e.g. Caddy/nginx reverse proxy); the app itself serves plain HTTP.

## First-time setup
1. Admin > Import: upload `Time Sheet Jan 2026.xlsx` (and the other months), then `Salaries -2026.xlsx`.
2. Employees: check salaries; "Reset login" gives each employee a username and a one-time password.
3. Admin > Settings: check the rules below.

## Rules (all editable in Admin > Settings)
- Hourly rate = salary / 192.  Overtime = hours beyond 9 in a day x 1.25 x rate (all hours on a weekly day off are overtime).
- Net = salary + health + overtime pay - absence deduction + credits - advances/deductions.
- Status types: work (hours from in/out, includes Permission), paid day (holiday, annual/sick leave, Revit course), weekly day off, unpaid (Absence, plain Leave: deducted 9h x rate per day).
- Payroll month runs from the 27th of the previous month to the 26th (as in your January sheet). Set to 1 for calendar months.
- Project hours for a day must add up to that day's worked hours.
- Employees see/edit only their own timesheet and payroll row; `hr` manages everyone's data; `admin` also manages settings/users/import.

## Easy start on Windows
Double-click `start.bat` (starts the server, opens the browser and prints the address other PCs on your network can use, e.g. `http://192.168.1.20:8000`; only the server PC needs the files). To start with Windows, put a shortcut to it in the folder opened by `Win+R` > `shell:startup`.

## Using Supabase (online Postgres database) instead of the local file
By default data is stored in `data/timesheet.db`. To store it in Supabase instead:

1. In Supabase open your project -> **Connect** -> **Session pooler** and copy the connection string
   (`postgresql://postgres.<project-ref>:[YOUR-PASSWORD]@...pooler.supabase.com:5432/postgres`).
   Use the *Session pooler* (works over IPv4, which most office networks need), not the "Direct connection".
   Set/reset the database password under Project Settings -> Database. If the password has special characters
   (`@ : / # ?`) URL-encode them (e.g. `@` -> `%40`).
2. On the server PC: `pip install "psycopg[binary]"`
3. Save the connection string, on one line, in a file named `database_url.txt` next to `start.bat`
   (it is git-ignored - never commit it, it contains the password). `start.bat` picks it up automatically.
   Or set it manually: `set DATABASE_URL=postgresql://...` then `python server.py`.
4. Start the app. The window shows `Database: Supabase/Postgres`. The tables are created automatically
   (`supabase_schema.sql`, row-level security on, so salaries are not readable through Supabase's public API).
5. Existing data: either re-import your Excel files in Admin > Import, or copy the local database up once with
   `python migrate_to_supabase.py` (with `DATABASE_URL` set; the Supabase database must still be empty).

Remove `database_url.txt` to go back to the local file. Back-ups: Supabase keeps daily backups on paid plans;
on the free plan export regularly (Dashboard -> Database -> Backups, or `pg_dump`).
