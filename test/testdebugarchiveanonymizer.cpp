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

    void testWriteLookupTable()
    {
        QTemporaryDir temporaryDir;
        QVERIFY(temporaryDir.isValid());
        const auto destinationPath = temporaryDir.filePath(QStringLiteral("archive-lookup.txt"));

        Anonymizer anonymizer;
        anonymizer.seedUser(QStringLiteral("username"));
        anonymizer.anonymizeText(QStringLiteral("username"));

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
};

QTEST_GUILESS_MAIN(TestDebugArchiveAnonymizer)
#include "testdebugarchiveanonymizer.moc"
