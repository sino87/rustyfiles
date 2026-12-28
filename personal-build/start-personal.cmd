@echo off
setlocal
set "RUSTYFILES_CONFIG_DIR=%~dp0data"
set "RUSTYFILES_INSTANCE=personal-build"
set "RUSTYFILES_MULTI_INSTANCE="
start "" "%~dp0rustyfiles.exe" %*
