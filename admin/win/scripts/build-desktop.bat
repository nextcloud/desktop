@echo off
REM SPDX-FileCopyrightText: 2019 Michael Schuster
REM SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
REM SPDX-License-Identifier: GPL-2.0-or-later
setlocal EnableDelayedExpansion

Rem ********************************************************************************************
rem     "desktop - Build for Windows 64-bit and/or 32-bit"
Rem ********************************************************************************************

call "%~dp0/defaults.inc.bat" %1

rem Clone once before any architecture can clean build outputs in the source tree.
if "%TAG%" == "" set "TAG=%TAG_DESKTOP%"
if "%CHECKOUT_DESKTOP%" == "1" if not "%TEST_RUN%" == "1" (
    rem A final backslash would escape the closing quote in Git's argument list.
    set "DESKTOP_REPO_PATH=!DESKTOP_REPO_PATH:\=/!"
    git clone --depth=1 --branch="%TAG%" https://github.com/nextcloud/desktop "!DESKTOP_REPO_PATH!"
    if errorlevel 1 exit /b 1
)

Rem ********************************************************************************************

rem Reference: https://ss64.com/nt/setlocal.html
rem Reference: https://ss64.com/nt/start.html

for %%G in (%BUILD_TARGETS%) do (
    if "%BUILD_TYPE%" == "Debug" (
        set "DLL_SUFFIX=d"
    ) else (
        set "DLL_SUFFIX="
    )

    echo "**** build desktop for %%G (%~nx0)."
    start "single-build-desktop.bat %BUILD_TYPE% %%G" /D "%PROJECT_PATH%/" /B /wait "%~dp0/single-build-desktop.bat" %BUILD_TYPE% %%G

    if !ERRORLEVEL! neq 0 exit !ERRORLEVEL!
)

Rem ********************************************************************************************

exit 0
