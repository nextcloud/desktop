#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
# SPDX-License-Identifier: GPL-2.0-or-later

set -eo pipefail
build=${NEXTCLOUD_BUILD_DIR:-$1}
[[ -d $build ]] || exit 0

diff=(git --literal-pathspecs diff --cached --no-color --no-ext-diff --no-textconv --find-renames)
"${diff[@]}" --quiet -- src && exit 0

[[ $OSTYPE == darwin* ]] && export SDKROOT="${SDKROOT:-$(xcrun --sdk macosx --show-sdk-path)}"
tidy=("$2" -p "$build" --quiet --warnings-as-errors='*')

"${diff[@]}" --name-status -z --diff-filter=AMRT -- src |
while IFS= read -r -d '' status && IFS= read -r -d '' file; do
    old=$file
    [[ $status == R* ]] && IFS= read -r -d '' file
    [[ $file =~ \.(c|cc|cpp|cxx|h|hh|hpp|hxx|m|mm)$ && ! -L $file ]] || continue

    # Convert each +start,count hunk to clang-tidy's inclusive [start,end] range.
    ranges=$("${diff[@]}" -U0 --inter-hunk-context=0 -- "$old" "$file" | awk '/^@@ / {
        count = split(substr($3, 2), hunk, ",") == 1 ? 1 : hunk[2]
        if (count > 0) printf "[%d,%d],", hunk[1], hunk[1] + count - 1
    }')
    [[ -n $ranges ]] || continue
    if [[ ! -f $build/compile_commands.json ]]; then
        echo "Missing $build/compile_commands.json. Reconfigure CMake." >&2
        exit 1
    fi

    args=("--line-filter=[{name: '${file//\'/\'\'}', lines: [${ranges%,}]}]")
    if [[ $OSTYPE == darwin* && $file == *.h && ( $file == src/gui/macOS/* || -f ${file%.h}.mm ) ]]; then
        args+=(--extra-arg=-xobjective-c++ --extra-arg=-fobjc-arc)
    fi
    "${tidy[@]}" "${args[@]}" "$file" 2>&1 | sed -E '/^[0-9]+ warnings? generated\.$/d'
done
