#!/bin/sh
# SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
# SPDX-License-Identifier: GPL-2.0-or-later

set -eu

# Qt test-mode settings and the client's socket need separate paths for each test.
test_directory=$(mktemp -d /tmp/nextcloud-test.XXXXXX)

cleanup()
{
    if ! rm -rf -- "$test_directory" 2>/dev/null; then
        # Some tests leave read-only fixture directories behind.
        find "$test_directory" -type d -exec chmod u+rwx {} \;
        rm -rf -- "$test_directory"
    fi
}
trap cleanup EXIT

mkdir -m 700 "$test_directory/home" "$test_directory/tmp" "$test_directory/runtime"
unset XDG_CACHE_HOME XDG_CONFIG_HOME XDG_DATA_HOME XDG_STATE_HOME

HOME="$test_directory/home" \
TMPDIR="$test_directory/tmp" \
XDG_RUNTIME_DIR="$test_directory/runtime" \
    xvfb-run -a "$@"
