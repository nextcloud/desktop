/*
 * SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

func archToCraftTarget(_ arch: String) -> String {
    return arch == "arm64" ? "macos-clang-arm64" : "macos-64-clang"
}

func craftBlueprintRepository(_ url: String, branch: String?, revision: String?) -> String {
    if let branch {
        return "\(url)|\(branch)|"
    }
    guard let revision else {
        return url
    }

    let branchPrefix = "refs/heads/"
    if revision.hasPrefix(branchPrefix) {
        return "\(url)|\(revision.dropFirst(branchPrefix.count))|"
    }
    let isObjectID = revision.wholeMatch(of: #/[0-9a-fA-F]{40}|[0-9a-fA-F]{64}/#) != nil
    if revision.hasPrefix("refs/tags/") || isObjectID {
        return "\(url)||\(revision)"
    }
    return "\(url)|\(revision)|"
}
