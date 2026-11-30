/*
 * SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import Foundation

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

func craftQuery(_ arguments: [String]) async throws -> String {
    let task = Process()
    let output = Pipe()
    task.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    task.arguments = arguments
    task.standardOutput = output
    task.standardError = FileHandle.standardError
    await State.shared.register(task)
    try task.run()

    let data = output.fileHandleForReading.readDataToEndOfFile()
    task.waitUntilExit()
    let report = String(decoding: data, as: UTF8.self)
    guard task.terminationStatus == 0,
          let value = report.split(whereSeparator: \.isNewline).last else {
        throw MacCrafterError.craftError("Craft query failed with status \(task.terminationStatus). \(report)")
    }
    return String(value)
}
