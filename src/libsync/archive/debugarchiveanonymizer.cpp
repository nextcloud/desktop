/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "archive/debugarchiveanonymizer.h"

#include "archive/anonymizer.h"

#include <zlib.h>

#include <QFile>
#include <QMap>
#include <QSaveFile>
#include <QStringList>
#include <QTextStream>

#include <array>

namespace
{
bool isCredentialKey(const QString &key)
{
    // "pass" also covers password, passwd, apppassword and the proxy key "Proxy/pass".
    static const QStringList credentialMarkers = {
        QStringLiteral("pass"),
        QStringLiteral("token"),
        QStringLiteral("secret"),
        QStringLiteral("credential"),
    };
    const auto loweredKey = key.toLower();
    for (const auto &marker : credentialMarkers) {
        if (loweredKey.contains(marker)) {
            return true;
        }
    }
    return false;
}
}

namespace OCC
{

namespace DebugArchiveAnonymizer
{

bool anonymizeLogFile(Anonymizer &anonymizer, const QString &sourcePath, const QString &destinationPath)
{
    QSaveFile destinationFile(destinationPath);
    if (!destinationFile.open(QIODevice::WriteOnly)) {
        return false;
    }
    QTextStream destinationStream(&destinationFile);

    if (sourcePath.endsWith(QStringLiteral(".gz"))) {
        const auto gzipFile = gzopen(sourcePath.toUtf8().constData(), "rb");
        if (!gzipFile) {
            return false;
        }
        std::array<char, 8192> buffer{};
        // Bytes are collected until the line is complete, because a chunk can end inside a multibyte character.
        QByteArray pendingLine;
        while (gzgets(gzipFile, buffer.data(), static_cast<int>(buffer.size()))) {
            pendingLine += buffer.data();
            if (pendingLine.endsWith('\n')) {
                destinationStream << anonymizer.anonymizeText(QString::fromUtf8(pendingLine));
                pendingLine.clear();
            }
        }
        if (!pendingLine.isEmpty()) {
            destinationStream << anonymizer.anonymizeText(QString::fromUtf8(pendingLine));
        }

        // gzgets returns null at the end of the file and on an error, so ask which one it was.
        auto gzipErrorCode = Z_OK;
        gzerror(gzipFile, &gzipErrorCode);
        gzclose(gzipFile);
        if (gzipErrorCode != Z_OK && gzipErrorCode != Z_STREAM_END) {
            return false;
        }
    } else {
        QFile sourceFile(sourcePath);
        if (!sourceFile.open(QIODevice::ReadOnly)) {
            return false;
        }
        QTextStream sourceStream(&sourceFile);
        while (!sourceStream.atEnd()) {
            const auto line = sourceStream.readLine();
            destinationStream << anonymizer.anonymizeText(line) << '\n';
        }
    }

    destinationStream.flush();
    return destinationFile.commit();
}

bool anonymizeConfigFile(Anonymizer &anonymizer, const QString &sourcePath, const QString &destinationPath)
{
    QFile sourceFile(sourcePath);
    if (!sourceFile.open(QIODevice::ReadOnly)) {
        return false;
    }
    QSaveFile destinationFile(destinationPath);
    if (!destinationFile.open(QIODevice::WriteOnly)) {
        return false;
    }

    QTextStream sourceStream(&sourceFile);
    QTextStream destinationStream(&destinationFile);
    while (!sourceStream.atEnd()) {
        const auto line = sourceStream.readLine();
        const auto separatorIndex = line.indexOf(QLatin1Char('='));
        if (separatorIndex > 0 && isCredentialKey(line.left(separatorIndex))) {
            continue;
        }
        destinationStream << anonymizer.anonymizeText(line) << '\n';
    }

    destinationStream.flush();
    return destinationFile.commit();
}

bool writeLookupTable(const Anonymizer &anonymizer, const QString &destinationPath)
{
    QSaveFile destinationFile(destinationPath);
    if (!destinationFile.open(QIODevice::WriteOnly)) {
        return false;
    }
    QTextStream destinationStream(&destinationFile);
    destinationStream << "# real\tanonymized\n";
    destinationStream << "# Keep this file private. Do not share it with the archive.\n";
    const auto table = anonymizer.mapping();
    for (auto iterator = table.cbegin(); iterator != table.cend(); ++iterator) {
        destinationStream << iterator.key() << '\t' << iterator.value() << '\n';
    }
    destinationStream.flush();
    return destinationFile.commit();
}

} // namespace DebugArchiveAnonymizer

} // namespace OCC
