<!--
SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
SPDX-License-Identifier: GPL-2.0-or-later
-->

# Documentation asset capture

Connect NextcloudDev to the intended test server, let it sync, and quit all
Nextcloud clients. From this checkout, run:

```sh
./tools/docassets/run.sh
```

No arguments or environment variables are required. The script expects
`/Applications/NextcloudDev.app/Contents/MacOS/NextcloudDev`. The capture tool
reads the server and user from the existing `nextclouddev.cfg` and reuses its
saved login. The profile must contain exactly one account. You are responsible
for ensuring it is the intended test account.

The tool locates the configuration in the NextcloudDev preferences directory,
including the macOS application container. It refuses ambiguous duplicate
profiles. It does not provision another account or export Keychain credentials.

Assets are always exported by the script to a new
`~/Downloads/Nextcloud-doc-assets-<UTC time>-<UUID>` folder. Completed assets
from a partially failed export are retained in a folder containing
`-incomplete-`.

Each run also saves terminal diagnostics to `~/Downloads/Nextcloud-doc-assets-log-*`.
The script prints the log path before building. Attach that file when reporting
a capture failure; it can contain account names, server addresses and share data.

## Build prerequisite

The script finds the configured CMake build under this checkout's `build`
directory and builds the standalone `DocAssetsCapture` target. Build
NextcloudDev from this checkout first if no configured build exists.
The capture target must use NextcloudDev branding to read the same configuration
and Keychain credentials. The installed application alone does not contain
the capture executable.

## Screens and test data

The capture target is a separate `DocAssetsCapture.app` in the build directory.
Its bundle identity is required by the macOS notification API used during account
startup. The script checks notification initialization before exporting. Always
use `run.sh`; an older loose `bin/DocAssetsCapture` executable may still exist
after upgrading the build and must not be used.

The catalogue in `tools/docassets/catalogue.cpp` covers wizard states, Settings,
Activities, Search, Sharing, User Status, and Assistant. Wizard states use local
fixtures. Account screens open the production windows with the saved account.

For Sharing, enable unified sharing and use `Nextcloud.png` in the account root. Share it with a user or group and create a public link.
The exporter checks the first 100 shares. Details shows the recipient share and
Advanced shows the public link. Failed captures produce a terminal warning.
The capture does not create or edit shares. Search uses the term
`Nextcloud`. The account needs representative activities and enabled Search,
User Status features. Assistant is captured only when enabled for the account;
otherwise it is reported as skipped and does not fail the export.
Missing data is reported for the affected
capture. Sharing discovery works independently of File Provider domain access.

The exporter also renders 18 bundled sync status and tray icons as PNG files.
Browser login pages, OS file pickers, and OS File Provider indicators are
outside the catalogue.

## Runtime behavior

Each account capture starts the real application with a temporary copy of the
NextcloudDev configuration. The copy selects English regardless of the saved
or system language. Server content and user data retain their original language.
The worker removes the copy on normal exit. It still uses the real Keychain,
sync folders and server account, so synchronization and platform integration
can occur. Use a test account.

The normal client must be stopped because the macOS single instance socket
is shared. Capture workers block physical input and external HTTP/HTTPS URL
opening while taking screenshots.

## Validation

The tests in `test/docassets/` cover notification initialization, account
configuration and matching, wizard capture, icons, and failed or partial exports.
Enable `BUILD_DOC_ASSETS_TESTS=ON` in the client build to run them independently
of the main test suite.

```sh
build_dir="$(./tools/docassets/compile.sh --print-build-dir)"
cmake --build "$build_dir" --target DocAssetsCaptureTest
ctest --test-dir "$build_dir" -R '^DocAssetsCaptureTest$' --output-on-failure
```

A complete live export requires the prepared test account and a logged-in
macOS desktop session. Inspect the output for clipping, correct data, and
native control rendering; successful PNG decoding is not visual validation.
