/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "shareextensionrequest.h"

#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QSet>

using namespace Qt::StringLiterals;

namespace OCC::Mac
{

namespace
{

bool isPlainFileName(const QString &name)
{
    return !name.isEmpty() && name != "."_L1 && name != ".."_L1 && !name.contains(u'/') && !name.contains(QChar::Null);
}

std::optional<ShareExtensionRequest> fail(QString *errorMessage, const QString &message)
{
    if (errorMessage) {
        *errorMessage = message;
    }
    return std::nullopt;
}

}

std::optional<ShareExtensionRequest> ShareExtensionRequest::fromDirectory(const QString &requestDirectory, QString *errorMessage)
{
    const QDir directory(requestDirectory);
    QFile manifest(directory.filePath(QString::fromLatin1(manifestFileName)));
    if (!manifest.open(QIODevice::ReadOnly)) {
        return fail(errorMessage, u"cannot read %1: %2"_s.arg(manifest.fileName(), manifest.errorString()));
    }

    QJsonParseError parseError;
    const auto document = QJsonDocument::fromJson(manifest.readAll(), &parseError);
    if (parseError.error != QJsonParseError::NoError || !document.isObject()) {
        return fail(errorMessage, u"malformed manifest: %1"_s.arg(parseError.errorString()));
    }

    const auto object = document.object();
    if (object.value("version"_L1).toInt() != formatVersion) {
        return fail(errorMessage, u"unsupported manifest version %1"_s.arg(object.value("version"_L1).toInt()));
    }

    ShareExtensionRequest request;
    request.targetFolderAlias = object.value("target"_L1).toString();
    request.copyLink = object.value("copyLink"_L1).toBool();
    if (request.targetFolderAlias.isEmpty()) {
        return fail(errorMessage, u"no target folder"_s);
    }

    const auto files = object.value("files"_L1).toArray();
    if (files.isEmpty()) {
        return fail(errorMessage, u"no files"_s);
    }

    const QDir filesDirectory(directory.filePath(QString::fromLatin1(filesDirectoryName)));
    QSet<QString> seen;
    for (const auto &entry : files) {
        const auto name = entry.toString();
        if (!isPlainFileName(name)) {
            return fail(errorMessage, u"invalid file name \"%1\""_s.arg(name));
        }
        if (seen.contains(name)) {
            return fail(errorMessage, u"duplicate file name \"%1\""_s.arg(name));
        }
        const QFileInfo info(filesDirectory.filePath(name));
        if (info.isSymLink() || !info.isFile()) {
            return fail(errorMessage, u"\"%1\" is not a regular file"_s.arg(name));
        }
        seen.insert(name);
        request.fileNames.append(name);
    }

    return request;
}

}
