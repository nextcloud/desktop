/*
 * SPDX-FileCopyrightText: 2024 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import Foundation

func archToCraftTarget(_ arch: String) -> String {
    return arch == "arm64" ? "macos-clang-arm64" : "macos-64-clang"
}

func craftGitURL(_ url: String) -> String {
    url.replacingOccurrences(of: "[git]", with: "")
}

func craftBlueprintRepository(
    _ url: String,
    branch: String?,
    revision: String?,
    offline: Bool = false,
    probeURL: String? = nil,
    checkout: URL? = nil
) async throws -> String {
    if let branch {
        return "\(url)|\(branch)|"
    }
    guard let revision else {
        return "\(url)|master|"
    }

    let branchPrefix = "refs/heads/"
    if revision.hasPrefix(branchPrefix) {
        return "\(url)|\(revision.dropFirst(branchPrefix.count))|"
    }
    let tagPrefix = "refs/tags/"
    let isObjectID = revision.wholeMatch(of: #/[0-9a-fA-F]{40}|[0-9a-fA-F]{64}/#) != nil
    let pinnedRepository = "\(url)||\(revision)"
    if offline || revision.hasPrefix(tagPrefix) || isObjectID {
        return pinnedRepository
    }

    let existingCheckout = checkout.flatMap { directory in
        let gitPath = directory.appendingPathComponent(".git").path
        return FileManager.default.fileExists(atPath: gitPath) ? directory : nil
    }
    let branchRef = "\(branchPrefix)\(revision)"
    let tagRef = "\(tagPrefix)\(revision)"
    var arguments = ["--exit-code", "--refs"]
    if existingCheckout == nil {
        arguments += ["--", craftGitURL(probeURL ?? url), branchRef, tagRef]
    }

    // Omitting the remote in an existing checkout picks the same default as git fetch.
    let result = try await gitRemoteOutput(arguments, in: existingCheckout)
    guard result.status == 0 || result.status == 2 else {
        throw MacCrafterError.gitError("Unable to resolve blueprint revision \(revision). Git exited with status \(result.status).")
    }

    let refs = result.output.split(separator: "\n")
    if refs.contains(where: { $0.hasSuffix("\t\(tagRef)") }) {
        return "\(url)||\(tagRef)"
    }
    if refs.contains(where: { $0.hasSuffix("\t\(branchRef)") }) {
        return "\(url)|\(revision)|"
    }
    return pinnedRepository
}

private func gitRemoteOutput(_ arguments: [String], in directory: URL?) async throws -> (output: String, status: Int32) {
    let task = Process()
    let output = Pipe()
    task.executableURL = URL(fileURLWithPath: "/usr/bin/env")
    task.arguments = ["git", "ls-remote"] + arguments
    task.currentDirectoryURL = directory
    task.standardOutput = output
    task.standardError = FileHandle.standardError
    await State.shared.register(task)
    try task.run()

    let data = output.fileHandleForReading.readDataToEndOfFile()
    task.waitUntilExit()
    return (String(decoding: data, as: UTF8.self), task.terminationStatus)
}
