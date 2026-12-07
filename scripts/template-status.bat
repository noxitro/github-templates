@echo off
rem 各リポジトリへの雛形の適用状態を一覧表にして開く (scripts	emplate-status.py)。gh でログインしておく。
chcp 65001 >nul
set PYTHONUTF8=1
where py >nul 2>nul && (py -3 "%~dp0template-status.py" --open %*) || (python "%~dp0template-status.py" --open %*)
if errorlevel 1 pause
