@echo off
chcp 65001 >nul
cd /d "%~dp0"
echo 启动局域网阅读服务（只读）...
python reader.py
pause
