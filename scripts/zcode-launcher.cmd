@echo off
setlocal DisableDelayedExpansion
"%~dp0..\runtime\node.exe" "%~dp0zcode.mjs" %*
exit /b %errorlevel%
