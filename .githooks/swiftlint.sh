#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
# SPDX-License-Identifier: GPL-2.0-or-later

set -eo pipefail
swiftlint=$1
diff=(git --literal-pathspecs diff --cached --no-color --no-ext-diff --no-textconv --find-renames)

"${diff[@]}" --name-status -z --diff-filter=AMRT |
while IFS= read -r -d '' status && IFS= read -r -d '' file; do
    old=$file
    [[ $status == R* ]] && IFS= read -r -d '' file
    [[ $file == *.swift && ! -L $file ]] || continue

    # Let only diagnostics on staged lines fail the commit.
    {
        "${diff[@]}" -U0 --inter-hunk-context=0 -- "$old" "$file"
        "$swiftlint" lint --no-cache --quiet --lenient --reporter xcode "./$file"
    } | awk '
        /^@@ / {
            count = split(substr($3, 2), hunk, ",") == 1 ? 1 : hunk[2]
            for (i = 0; i < count; i++) changed[hunk[1] + i] = 1
        }
        /^\// && match($0, /:[0-9]+:([0-9]+:)? (warning|error): /) {
            line = substr($0, RSTART + 1) + 0
            if (line in changed) {
                print
                failed = 1
            }
        }
        END { exit failed }
    '
done
