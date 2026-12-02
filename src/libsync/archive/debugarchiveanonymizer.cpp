/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "archive/debugarchiveanonymizer.h"

#include "archive/anonymizer.h"
#include "common/syncjournaldb.h"
#include "common/syncjournalfilerecord.h"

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

// QSettings serialises binary values as @ByteArray(...) or @Variant(...). Their bytes can embed real
// paths, volume names and identifiers that string based anonymization cannot reach, so they are dropped.
bool isBinaryBlobValue(const QString &value)
{
    const auto trimmed = value.trimmed();
    return trimmed.contains(QLatin1String("@ByteArray(")) || trimmed.contains(QLatin1String("@Variant("));
}
// zlib reads a narrow path in the ANSI code page on Windows, which breaks for a non ASCII user name.
gzFile openGzip(const QString &path, const char *mode)
{
#ifdef Q_OS_WIN
    return gzopen_w(reinterpret_cast<const wchar_t *>(path.utf16()), mode);
#else
    return gzopen(path.toUtf8().constData(), mode);
#endif
}

// Writes anonymized text as UTF-8, gzip compressed when the path ends in .gz.
// Large logs stay small on disk this way, instead of piling up as plain text next to each other.
class LogOutput
{
public:
    explicit LogOutput(const QString &path)
        : _path(path)
        , _isGzip(path.endsWith(QStringLiteral(".gz")))
    {
        if (_isGzip) {
            _gzipFile = openGzip(path, "wb");
            _ownsGzipFile = _gzipFile != nullptr;
        } else {
            _plainFile.setFileName(path);
            _plainFileOpen = _plainFile.open(QIODevice::WriteOnly);
        }
    }

    ~LogOutput()
    {
        if (_gzipFile) {
            gzclose(_gzipFile);
        }
        // A QSaveFile discards itself, a gzip file has to be removed or a partial log stays behind.
        if (_ownsGzipFile && !_succeeded) {
            QFile::remove(_path);
        }
    }

    LogOutput(const LogOutput &) = delete;
    LogOutput &operator=(const LogOutput &) = delete;

    [[nodiscard]] bool isOpen() const
    {
        return _isGzip ? _gzipFile != nullptr : _plainFileOpen;
    }

    void write(const QString &text)
    {
        const auto bytes = text.toUtf8();
        if (_isGzip) {
            _writeFailed = _writeFailed || gzwrite(_gzipFile, bytes.constData(), static_cast<unsigned>(bytes.size())) != bytes.size();
        } else {
            _writeFailed = _writeFailed || _plainFile.write(bytes) != bytes.size();
        }
    }

    [[nodiscard]] bool finish()
    {
        if (_isGzip) {
            const auto closeResult = gzclose(_gzipFile);
            _gzipFile = nullptr;
            _succeeded = closeResult == Z_OK && !_writeFailed;
            return _succeeded;
        }
        return !_writeFailed && _plainFile.commit();
    }

private:
    QString _path;
    bool _isGzip = false;
    gzFile _gzipFile = nullptr;
    bool _ownsGzipFile = false;
    bool _succeeded = false;
    QSaveFile _plainFile;
    bool _plainFileOpen = false;
    bool _writeFailed = false;
};
}

namespace OCC
{

namespace DebugArchiveAnonymizer
{

bool anonymizeLogFile(Anonymizer &anonymizer, const QString &sourcePath, const QString &destinationPath)
{
    LogOutput output(destinationPath);
    if (!output.isOpen()) {
        return false;
    }

    if (sourcePath.endsWith(QStringLiteral(".gz"))) {
        const auto gzipFile = openGzip(sourcePath, "rb");
        if (!gzipFile) {
            return false;
        }
        std::array<char, 8192> buffer{};
        // Bytes are collected until the line is complete, because a chunk can end inside a multibyte character.
        QByteArray pendingLine;
        while (gzgets(gzipFile, buffer.data(), static_cast<int>(buffer.size()))) {
            pendingLine += buffer.data();
            if (pendingLine.endsWith('\n')) {
                output.write(anonymizer.anonymizeText(QString::fromUtf8(pendingLine)));
                pendingLine.clear();
            }
        }
        if (!pendingLine.isEmpty()) {
            output.write(anonymizer.anonymizeText(QString::fromUtf8(pendingLine)));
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
            output.write(anonymizer.anonymizeText(line) + QLatin1Char('\n'));
        }
    }

    return output.finish();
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
        if (isBinaryBlobValue(line.mid(separatorIndex + 1))) {
            continue; // binary blobs (e.g. macOS bookmarks) embed real paths that text scrubbing cannot reach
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
    destinationStream << "##################################################################\n";
    destinationStream << "# Keep this file private. Do not share it with the debug archive #\n";
    destinationStream << "##################################################################\n";
    destinationStream << "\n--- real value --> anonymized\n";
    const auto table = anonymizer.mapping();
    auto lineNumber = 1;
    for (auto iterator = table.cbegin(); iterator != table.cend(); ++iterator) {
        destinationStream << lineNumber++ << " - " << iterator.key() << " --> " << iterator.value() << "\n";
    }
    destinationStream.flush();
    return destinationFile.commit();
}

bool readJournalNames(SyncJournalDb &journal, QList<JournalName> &names)
{
    // The journal stays locked while the callback runs, so copy bytes only and decode later.
    return journal.getFilesBelowPath({}, [&names](const SyncJournalFileRecord &record) {
        const auto separatorIndex = record._path.lastIndexOf('/');
        names.append({record._path.mid(separatorIndex + 1), record.isDirectory()});
    });
}

void seedJournalNames(Anonymizer &anonymizer, const QList<JournalName> &names)
{
    for (const auto &journalName : names) {
        anonymizer.seedName(QString::fromUtf8(journalName.name), journalName.isDirectory);
    }
}

} // namespace DebugArchiveAnonymizer

} // namespace OCC
