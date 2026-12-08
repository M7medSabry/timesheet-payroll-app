@echo off
cd /d "%~dp0"
set HOST=0.0.0.0
set PORT=8000
rem Optional: put your Supabase connection string on one line in database_url.txt to use Supabase instead of the local file
if exist database_url.txt set /p DATABASE_URL=<database_url.txt
echo ==========================================================
echo  Timesheet and Payroll
echo  On this PC:        http://localhost:%PORT%
echo  From other PCs on the same network, use one of:
for /f "tokens=2 delims=:" %%a in ('ipconfig ^| findstr /c:"IPv4"') do echo      http://%%a:%PORT%
echo  (ignore the spaces before the number)
echo  Keep this window open. Closing it stops the app.
echo ==========================================================
start "" http://localhost:%PORT%
python server.py
if errorlevel 1 py server.py
pause
