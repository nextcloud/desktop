@echo off
rem SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
rem SPDX-License-Identifier: GPL-2.0-or-later
setlocal DisableDelayedExpansion
git --version || exit /b 1
set "scripts=%~dp0..\..\admin\win\scripts"
set "PROJECT_PATH=%TEMP%\desktop-checkout-%RANDOM%-%RANDOM%"
mkdir "%PROJECT_PATH%" || exit /b 1
pushd "%PROJECT_PATH%" || exit /b 1

rem Replace the build with a recorder so a failing test cannot run cleanup.
copy "%scripts%\build-desktop.bat" . >nul || exit /b 1
copy "%scripts%\defaults.inc.bat" . >nul || exit /b 1
>datetime.inc.bat echo @exit /b 0
>single-build-desktop.bat echo @^>^> "%PROJECT_PATH%\builds.txt" echo %%2
>>single-build-desktop.bat echo @exit 0
set "USE_BRANDING=0"
set "BUILD_TARGETS=Win64,Win32"
set "DESKTOP_REPO_PATH=%PROJECT_PATH%\working copy"
set "GIT_ALLOW_PROTOCOL=file"
mkdir "%DESKTOP_REPO_PATH%\build" || exit /b 1
echo local edit>"%DESKTOP_REPO_PATH%\uncommitted.txt"
echo previous build>"%DESKTOP_REPO_PATH%\build\output.txt"

set "TEST_RUN=0"
set "CHECKOUT_DESKTOP=1"
for %%P in (0 1) do (
    set "PULL_DESKTOP=%%P"
    cmd /d /c build-desktop.bat
    if not errorlevel 1 exit /b 1
    if exist builds.txt exit /b 1
    if not exist "%DESKTOP_REPO_PATH%\uncommitted.txt" exit /b 1
    if not exist "%DESKTOP_REPO_PATH%\build\output.txt" exit /b 1
)

set "CHECKOUT_DESKTOP=0"
cmd /d /c build-desktop.bat || exit /b 1
findstr /x Win64 builds.txt >nul || exit /b 1
findstr /x Win32 builds.txt >nul || exit /b 1

set "TEST_RUN=1"
set "CHECKOUT_DESKTOP=1"
cmd /d /c build-desktop.bat || exit /b 1

rem Exercise Git's Windows argument parsing against a local repository.
git init -q -b fixture origin || exit /b 1
git -C origin -c user.name=Fixture -c user.email=fixture@example.invalid -c commit.gpgsign=false commit -q --allow-empty -m fixture || exit /b 1
git -C origin bundle create ../fixture.bundle --all || exit /b 1
set "GIT_CONFIG_COUNT=1"
set "GIT_CONFIG_KEY_0=url.fixture.bundle.insteadOf"
set "GIT_CONFIG_VALUE_0=https://github.com/nextcloud/desktop"
set "TAG=fixture"
set "TEST_RUN=0"
set "DESKTOP_REPO_PATH=%PROJECT_PATH%\fresh! copy\"
cmd /d /c build-desktop.bat || exit /b 1
if not exist "%DESKTOP_REPO_PATH%.git\HEAD" exit /b 1
popd
rmdir /s /q "%PROJECT_PATH%"
