# Timesheet & Payroll

A web app that replaces the Excel timesheet and salary workbooks: employees enter their working hours and project hours, and payroll is calculated automatically.

It has **no server to run**. `index.html` is a static page (hosted on GitHub Pages) that talks to a Supabase database. Every PC just opens the web address.

## Open it
`https://m7medsabry.github.io/timesheet-payroll-app/` (after enabling Pages: repo **Settings → Pages → Deploy from branch → main / (root)**).

## Signing in
- **Name + PIN**: type the employee name (or username) and PIN.
- **Personal link**: `…/timesheet-payroll-app/#k=KEY` signs in directly. Admin/HR create these from *Employees → Create / reset sign-in* (the PIN and link are shown once).
- First login always asks the person to choose their own PIN (min 6 characters). 5 wrong PINs lock the account for 15 minutes.
- Roles: **admin** (everything, settings, users, Excel import), **hr** (all employees, payroll, adjustments), **employee** (only their own timesheet and salary).

## Payroll rules
- Hourly rate = salary / 192. Overtime = hours beyond 9 per day × rate × 1.25; every hour on a weekly day off is overtime.
- Hours worked on an official holiday (`أجازة رسمية`) count twice, in their own "Holiday hrs ×2" column. They are not in the worked hours or the overtime; they are added to the regular hours (worked − overtime + paid leave) and paid at the normal rate, also when the month passes 192 hours. A holiday without in/out times is a paid 9-hour day.
- Arriving after 09:15 on a day with the status `عمل` (Work), Sunday to Thursday only: the minutes since 09:00 count twice and are deducted from the regular hours, in their own "Late ded. hrs ×2" column (09:30 → 1 h; 09:15 → nothing). Worked hours and overtime stay as recorded, and the deduction is never more than the day's regular hours. Permission, work from home, holidays and days off have no late deduction. It starts with the January 2027 payroll month (27 December 2026). The values are in `LATE` in `index.html`.
- Permission is paid; absence and plain leave are unpaid (9 h × rate deducted per day).
- Net = salary + health + overtime − absence deduction + credits − advances & deductions.
- Project hours for a day must add up to that day's worked hours. Each day has one line per project in the *Projects* column; the **+** button adds another project to the day.
- Payroll month runs from the 27th of the previous month to the 26th (Admin → Settings).
- Admin can set a "lock entries up to" date so employees can't change old days.

## Tasks
- **Tasks**: Admin/HR schedule tasks per employee on a weekly grid (repeat, drag to move). Employees see only their own tasks, log hours and submit them.
- **Task review**: Admin/HR approve a submitted task, return it with remarks, or reopen an approved one.
- Task hours never change pay. Payroll uses only the daily in/out times and statuses.
- Needs `supabase/10_tasks.sql` in the database. Until it has been run, the task pages show a message and everything else works.

## Annual leave balance
- Each employee has a number of annual leave days per year (*Employees → Annual leave*). Empty means the company default (21).
- Every day saved with the status `أجازة سنوية` (Annual leave) uses one day; changing or clearing it gives the day back. Unpaid leave, sick leave and official holidays do not use the balance.
- The balance covers the 12 payroll months of a year and starts again the next year; unused days are not carried over. Going past the balance is not blocked: it shows as a negative number in red.
- Needs `supabase/11_annual_leave.sql` in the database. Until it has been run, the balance is hidden and everything else works.

## Positions, permissions and leave approval
- *Employees* holds each person's **job position**, their **team leader** (another employee) and three permissions: fill in their own timesheet, see their own salary and payroll, and (for a team leader) read the team's timesheets. They apply to `employee` sign-ins; admin and HR are not limited by them.
- **Leave requests**: an employee asks for annual leave days; the request counts only once an admin, HR or that employee's team leader accepts it. Accepting writes the days into the timesheet, which takes them off the balance. A waiting or rejected request changes nothing. An accepted leave can be cancelled by the same people, which gives the days back.
- Nobody but an admin can accept their own request. An employee (and HR for their own days) can't set the status `أجازة سنوية` in the timesheet without an accepted request; the database checks this. Admin and HR can still enter it directly for other people. Annual leave saved earlier stays.
- Needs `supabase/16_positions_leave_approval.sql` in the database. Until it has been run, everything works as before. Run it again if `07_payments.sql` or `15_history.sql` is ever run again.

## Overhead expenses
- *Overhead* lists the month's expenses. One marked **Fixed every month** appears in every following month by itself; one that is not marked belongs to its own month only.
- Changing a fixed expense's name or amount applies to that month and the ones after it. Earlier months, and later months that already have a saved record, keep theirs. Note and Paid belong to one month.
- Deleting a fixed expense removes it from that month and later ones (later months already marked paid stay).
- Needs `supabase/12_fixed_overheads.sql` in the database, which also makes the December 2026 expenses fixed. Until it has been run, the page works as before.
- Expenses of earlier months that were never marked paid show in a notice at the top of the page once their month has ended. Each can be marked as paid in its own month, or carried to the month on screen.
- A carried amount is added to *Left to pay*, not to *Total overhead*: it was already counted in its own month, so project costs count it once. An expense with nothing paid is never carried automatically.
- *Paid amount* records what was really paid in a month. If it is less than the amount, the rest moves to the next month automatically, and again from there if it is paid in part. Needs `supabase/14_overhead_part_payments.sql`.
- The notice needs `supabase/13_overhead_unpaid.sql`. Until it has been run, the page works as before.

## History
- **Past months**: six months side by side; choosing one shows each person's hours, pay and payments, the month's overhead expenses, and a person's days. It is worked out from the saved records with today's rules and settings. Employees see only their own.
- **Change log** (Admin/HR): who added, changed or deleted something and when, with the values before and after. Sign-in accounts show to admins only. PINs and personal links are never stored in it.
- The log needs `supabase/15_history.sql` and starts when that is run. Run it again if `01_auth.sql` is ever run again. Past months work without it.

## Importing the old Excel files
Admin → Import: upload a timesheet workbook (one sheet per employee) and the salaries workbook.

## How the data is protected
The page is public, the data is not. Tables have row-level security with no policies, so nothing can be read directly; the page can only call the `app_*` database functions (`supabase/*.sql`), and each one checks the signed-in person's key and role. The publishable key in `index.html` is public by design.

## Files
- `index.html`, `logo.png`: the app.
- `test/payroll.test.js`: checks of the payroll arithmetic (`node --test test/payroll.test.js`).
- `supabase/01_auth.sql … 16_positions_leave_approval.sql`: database schema and functions, applied in order.
- `legacy-python-server/`: the earlier Python/SQLite version. It does **not** match the Supabase schema; keep it only for reference.
