#!/bin/sh
# SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
# SPDX-License-Identifier: GPL-2.0-or-later

set -eu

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

mkdir -m 700 "$test_directory/home" "$test_directory/tmp"

# Qt and Foundation resolve the home directory independently.
HOME="$test_directory/home" \
CFFIXED_USER_HOME="$test_directory/home" \
TMPDIR="$test_directory/tmp" \
    "$@"
