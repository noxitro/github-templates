@echo off
rem template-status: writes the template status table as HTML and opens it (needs gh login).
rem Keep this file ASCII only: cmd.exe misreads multibyte text in .bat files. Details: README.
chcp 65001 >nul
set PYTHONUTF8=1
where py >nul 2>nul
if %errorlevel%==0 (
  py -3 "%~dp0template-status.py" --format html --open %*
) else (
  python "%~dp0template-status.py" --format html --open %*
)
if errorlevel 1 pause
