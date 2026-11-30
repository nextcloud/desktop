/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: CC0-1.0
 *
 * This software is in the public domain, furnished "as is", without technical
 * support, and with no warranty, express or implied, as to its usefulness for
 * any purpose.
 */

#include <QTemporaryDir>
#include <QtTest>

#include <zlib.h>

#include "archive/anonymizer.h"
#include "archive/debugarchiveanonymizer.h"
#include <array>

using namespace OCC;
using namespace Qt::StringLiterals;

namespace
{
bool writeText(const QString &path, const QString &content)
{
    QFile file(path);
    if (!file.open(QIODevice::WriteOnly)) {
        return false;
    }
    return file.write(content.toUtf8()) == content.toUtf8().size();
}

QString readText(const QString &path)
{
    QFile file(path);
    if (!file.open(QIODevice::ReadOnly)) {
        return {};
    }
    return QString::fromUtf8(file.readAll());
}

bool writeGzip(const QString &path, const QString &content)
{
    const auto gzipFile = gzopen(path.toUtf8().constData(), "wb");
    if (!gzipFile) {
        return false;
    }
    const auto utf8Bytes = content.toUtf8();
    const auto bytesWritten = gzwrite(gzipFile, utf8Bytes.constData(), static_cast<unsigned>(utf8Bytes.size()));
    gzclose(gzipFile);
    return bytesWritten == static_cast<int>(utf8Bytes.size());
}

QByteArray readGzip(const QString &path)
{
    const auto gzipFile = gzopen(path.toUtf8().constData(), "rb");
    if (!gzipFile) {
        return {};
    }
    QByteArray content;
    std::array<char, 4096> buffer{};
    for (auto bytesRead = gzread(gzipFile, buffer.data(), static_cast<unsigned>(buffer.size())); bytesRead > 0;
         bytesRead = gzread(gzipFile, buffer.data(), static_cast<unsigned>(buffer.size()))) {
        content.append(buffer.data(), bytesRead);
    }
    gzclose(gzipFile);
    return content;
}
}

class TestDebugArchiveAnonymizer : public QObject
{
    Q_OBJECT

private Q_SLOTS:
    void testAnonymizePlainLog()
    {
        QTemporaryDir temporaryDir;
        QVERIFY(temporaryDir.isValid());
        const auto sourcePath = temporaryDir.filePath(QStringLiteral("nextcloud.log"));
        const auto destinationPath = temporaryDir.filePath(QStringLiteral("out.log"));
        QVERIFY(writeText(sourcePath, QStringLiteral("sync for username at https://cloud.example.com from 192.168.1.5\n")));

        Anonymizer anonymizer;
        anonymizer.seedUser(QStringLiteral("username"));
        anonymizer.seedServer(QStringLiteral("https://cloud.example.com"));

        QVERIFY(DebugArchiveAnonymizer::anonymizeLogFile(anonymizer, sourcePath, destinationPath));
        const auto outputText = readText(destinationPath);
        QVERIFY(!outputText.contains(QLatin1String("username")));
        QVERIFY(!outputText.contains(QLatin1String("cloud.example.com")));
        QVERIFY(!outputText.contains(QLatin1String("192.168.1.5")));
        QVERIFY(outputText.contains(QLatin1String("user1")));
        QVERIFY(outputText.contains(QLatin1String("server1.example")));
        QVERIFY(outputText.contains(QLatin1String("127.0.0.1")));
    }

    void testAnonymizeGzipLog()
    {
        QTemporaryDir temporaryDir;
        QVERIFY(temporaryDir.isValid());
        const auto sourcePath = temporaryDir.filePath(QStringLiteral("nextcloud.log.1.gz"));
        const auto destinationPath = temporaryDir.filePath(QStringLiteral("out.log"));
        QVERIFY(writeGzip(sourcePath, QStringLiteral("rotated line for username at https://cloud.example.com\n")));

        Anonymizer anonymizer;
        anonymizer.seedUser(QStringLiteral("username"));
        anonymizer.seedServer(QStringLiteral("https://cloud.example.com"));

        QVERIFY(DebugArchiveAnonymizer::anonymizeLogFile(anonymizer, sourcePath, destinationPath));
        const auto outputText = readText(destinationPath);
        QVERIFY(!outputText.contains(QLatin1String("username")));
        QVERIFY(!outputText.contains(QLatin1String("cloud.example.com")));
        QVERIFY(outputText.contains(QLatin1String("user1")));
        QVERIFY(outputText.contains(QLatin1String("server1.example")));
    }

    void testGzipLongLineKeepsMultibyteCharacter()
    {
        QTemporaryDir temporaryDir;
        QVERIFY(temporaryDir.isValid());
        const auto sourcePath = temporaryDir.filePath(QStringLiteral("long.log.gz"));
        const auto destinationPath = temporaryDir.filePath(QStringLiteral("out.log"));
        // gzgets reads at most 8191 bytes, so the two byte character below is split across the first two chunks.
        const auto longLine = QString(8190, QLatin1Char('a')) + QStringLiteral("é username\n");
        QVERIFY(writeGzip(sourcePath, longLine));

        Anonymizer anonymizer;
        anonymizer.seedUser(QStringLiteral("username"));

        QVERIFY(DebugArchiveAnonymizer::anonymizeLogFile(anonymizer, sourcePath, destinationPath));
        const auto outputText = readText(destinationPath);
        QVERIFY(outputText.contains(QStringLiteral("é user1")));
        QVERIFY(!outputText.contains(QChar(0xFFFD)));
    }

    void testTruncatedGzipLogFails_data()
    {
        QTest::addColumn<QString>("destinationName");
        QTest::newRow("plain destination") << u"out.log"_s;
        QTest::newRow("gzip destination") << u"out.log.gz"_s;
    }

    void testTruncatedGzipLogFails()
    {
        QFETCH(QString, destinationName);
        QTemporaryDir temporaryDir;
        QVERIFY(temporaryDir.isValid());
        const auto sourcePath = temporaryDir.filePath(QStringLiteral("truncated.log.gz"));
        const auto destinationPath = temporaryDir.filePath(destinationName);
        QString content;
        for (auto lineNumber = 0; lineNumber < 20000; ++lineNumber) {
            content += QStringLiteral("line %1 value %2\n").arg(lineNumber).arg(lineNumber * 7919);
        }
        QVERIFY(writeGzip(sourcePath, content));

        QFile gzipFile(sourcePath);
        QVERIFY(gzipFile.resize(gzipFile.size() / 2));

        Anonymizer anonymizer;
        QVERIFY(!DebugArchiveAnonymizer::anonymizeLogFile(anonymizer, sourcePath, destinationPath));
        QVERIFY(!QFileInfo::exists(destinationPath));
    }

    void testConfigDropsCredentialsAndPseudonymizes()
    {
        QTemporaryDir temporaryDir;
        QVERIFY(temporaryDir.isValid());
        const auto sourcePath = temporaryDir.filePath(QStringLiteral("nextcloud.cfg"));
        const auto destinationPath = temporaryDir.filePath(QStringLiteral("out.cfg"));
        const auto content = QStringLiteral(
            "[Accounts]\n"
            "0\\url=https://cloud.example.com\n"
            "0\\dav_user=username\n"
            "0\\password=SuperSecret123\n"
            "0\\clientSecret=abcdef\n"
            "0\\http_oauth_access_token=zzz\n"
            "[Proxy]\n"
            "pass=ProxySecret456\n");
        QVERIFY(writeText(sourcePath, content));

        Anonymizer anonymizer;
        anonymizer.seedUser(QStringLiteral("username"));
        anonymizer.seedServer(QStringLiteral("https://cloud.example.com"));

        QVERIFY(DebugArchiveAnonymizer::anonymizeConfigFile(anonymizer, sourcePath, destinationPath));
        const auto outputText = readText(destinationPath);
        QVERIFY(outputText.contains(QLatin1String("server1.example")));
        QVERIFY(outputText.contains(QLatin1String("user1")));
        QVERIFY(!outputText.contains(QLatin1String("username")));
        QVERIFY(!outputText.contains(QLatin1String("cloud.example.com")));
        QVERIFY(!outputText.contains(QLatin1String("SuperSecret123")));
        QVERIFY(!outputText.contains(QLatin1String("abcdef")));
        QVERIFY(!outputText.contains(QLatin1String("zzz")));
        QVERIFY(!outputText.contains(QLatin1String("ProxySecret456")));
    }

    void testConfigDropsBinaryBlobValues()
    {
        QTemporaryDir temporaryDir;
        QVERIFY(temporaryDir.isValid());
        const auto sourcePath = temporaryDir.filePath(QStringLiteral("nextcloud.cfg"));
        const auto destinationPath = temporaryDir.filePath(QStringLiteral("out.cfg"));
        // The bookmark embeds the real home path in bytes, so it must be dropped rather than scrubbed.
        const auto content = QStringLiteral(
            "[Accounts]\n"
            "0\\dav_user=username\n"
            "0\\Folders\\1\\securityScopedBookmarkData=\"@ByteArray(book\\0\\0Users\\0\\0secretuser\\0\\0)\"\n"
            "0\\account_uuid=@Variant(\\0\\0\\0\\x7fQUuid)\n");
        QVERIFY(writeText(sourcePath, content));

        Anonymizer anonymizer;
        anonymizer.seedUser(QStringLiteral("username"));

        QVERIFY(DebugArchiveAnonymizer::anonymizeConfigFile(anonymizer, sourcePath, destinationPath));
        const auto outputText = readText(destinationPath);
        QVERIFY(outputText.contains(QLatin1String("user1")));
        QVERIFY(!outputText.contains(QLatin1String("securityScopedBookmarkData")));
        QVERIFY(!outputText.contains(QLatin1String("secretuser")));
        QVERIFY(!outputText.contains(QLatin1String("@ByteArray")));
        QVERIFY(!outputText.contains(QLatin1String("@Variant")));
    }

    void testWriteLookupTable()
    {
        QTemporaryDir temporaryDir;
        QVERIFY(temporaryDir.isValid());
        const auto destinationPath = temporaryDir.filePath(QStringLiteral("archive-lookup.txt"));

        Anonymizer anonymizer;
        anonymizer.seedUser(QStringLiteral("username"));
        QCOMPARE(anonymizer.anonymizeText(QStringLiteral("username")), QStringLiteral("user1"));

        QVERIFY(DebugArchiveAnonymizer::writeLookupTable(anonymizer, destinationPath));
        const auto outputText = readText(destinationPath);
        QVERIFY(outputText.contains(QLatin1String("username")));
        QVERIFY(outputText.contains(QLatin1String("user1")));
    }

    void testMissingSourceFails()
    {
        QTemporaryDir temporaryDir;
        QVERIFY(temporaryDir.isValid());
        Anonymizer anonymizer;
        QVERIFY(!DebugArchiveAnonymizer::anonymizeLogFile(anonymizer,
                                                          temporaryDir.filePath(QStringLiteral("does-not-exist.log")),
                                                          temporaryDir.filePath(QStringLiteral("out.log"))));
    }

    void testAnonymizeLogToGzipDestination_data()
    {
        QTest::addColumn<bool>("gzipSource");
        QTest::newRow("plain source") << false;
        QTest::newRow("gzip source") << true;
    }

    void testAnonymizeLogToGzipDestination()
    {
        QFETCH(bool, gzipSource);
        QTemporaryDir temporaryDir;
        QVERIFY(temporaryDir.isValid());
        const auto sourcePath = temporaryDir.filePath(gzipSource ? u"nextcloud.log.gz"_s : u"nextcloud.log"_s);
        const auto destinationPath = temporaryDir.filePath(u"out.log.gz"_s);
        const auto logContent = u"sync for username at https://cloud.example.com\nsecond line from 192.168.1.5 caf\u00e9\n"_s;
        QVERIFY(gzipSource ? writeGzip(sourcePath, logContent) : writeText(sourcePath, logContent));

        Anonymizer anonymizer;
        anonymizer.seedUser(u"username"_s);
        anonymizer.seedServer(u"https://cloud.example.com"_s);

        QVERIFY(DebugArchiveAnonymizer::anonymizeLogFile(anonymizer, sourcePath, destinationPath));
        // The file is gzip, not plain text: the magic bytes identify it.
        QFile destinationFile(destinationPath);
        QVERIFY(destinationFile.open(QIODevice::ReadOnly));
        QCOMPARE(destinationFile.read(2), QByteArray("\x1f\x8b"));

        const auto outputText = QString::fromUtf8(readGzip(destinationPath));
        QVERIFY(!outputText.contains(u"username"_s));
        QVERIFY(!outputText.contains(u"cloud.example.com"_s));
        QVERIFY(!outputText.contains(u"192.168.1.5"_s));
        QVERIFY(outputText.contains(u"user1"_s));
        QVERIFY(outputText.endsWith(u"caf\u00e9\n"_s));
        QCOMPARE(outputText.count(u'\n'), 2);
    }

    void testAnonymizeLogToGzipDestinationFailsForMissingSource()
    {
        QTemporaryDir temporaryDir;
        QVERIFY(temporaryDir.isValid());
        Anonymizer anonymizer;
        QVERIFY(!DebugArchiveAnonymizer::anonymizeLogFile(anonymizer, temporaryDir.filePath(u"does-not-exist.log"_s), temporaryDir.filePath(u"out.log.gz"_s)));
    }
};

QTEST_GUILESS_MAIN(TestDebugArchiveAnonymizer)
#include "testdebugarchiveanonymizer.moc"
