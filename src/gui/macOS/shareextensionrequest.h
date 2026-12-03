/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include <QString>
#include <QStringList>

#include <optional>

namespace OCC::Mac
{

/**
 * @brief An upload request handed over by the macOS Share extension.
 *
 * The extension writes each request as a directory in the share extension inbox:
 * a `request.json` manifest next to a `files` directory with the shared files.
 * The manifest is `{"version": 1, "target": "<folder alias>", "copyLink": <bool>,
 * "files": ["<file name>", ...]}` and must agree with StagedUpload.swift in
 * shell_integration/MacOSX/NextcloudIntegration/ShareExt.
 */
struct ShareExtensionRequest {
    static constexpr auto formatVersion = 1;
    static constexpr auto manifestFileName = "request.json";
    static constexpr auto filesDirectoryName = "files";

    /// Alias of the sync folder the files go to.
    QString targetFolderAlias;
    /// Plain file names inside the request's `files` directory.
    QStringList fileNames;
    bool copyLink = false;

    /**
     * @brief Read and validate the request stored in @p requestDirectory.
     *
     * Every listed file has to be a regular file directly inside the `files` directory;
     * names with path separators, symbolic links and duplicates are rejected.
     *
     * @return The request, or no value with @p errorMessage set when it is invalid.
     */
    [[nodiscard]] static std::optional<ShareExtensionRequest> fromDirectory(const QString &requestDirectory, QString *errorMessage);
};

}
