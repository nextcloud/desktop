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
#include "archive/journalnamecollector.h"
#include "common/syncjournaldb.h"
#include "common/syncjournalfilerecord.h"

#include <array>
#include <memory>

using namespace OCC;
using namespace Qt::StringLiterals;

namespace
{
// Small on purpose, the suite runs these in debug builds. A journal of 10 * (1 + 10 * (1 + 20)) = 2110 entries.
// Time grows with the amount of text, so the differences between the rows are the same at a larger size.
constexpr auto benchmarkFolderCount = 10;
constexpr auto benchmarkSubfolderCount = 10;
constexpr auto benchmarkFilesPerSubfolder = 20;
constexpr auto benchmarkLogLineCount = 2000;
constexpr auto collectorTimeoutMilliseconds = 10000;

enum class SeedLevel {
    Nothing,
    FewSeeds,
    ManyNames,
};

QStringList benchmarkLogContent()
{
    QStringList logLines;
    logLines.reserve(benchmarkLogLineCount);
    for (auto lineIndex = 0; lineIndex < benchmarkLogLineCount; ++lineIndex) {
        logLines.append(
            u"2026-12-01 10:00:00.123 [ info nextcloud.sync.engine ]: Discovered /home/user/Documents/report-%1.txt "
            "from 192.168.1.%2 at https://cloud.example.com/remote.php/dav/files/user/report-%1.txt in 12 ms"_s.arg(lineIndex)
                .arg(lineIndex % 250));
    }
    return logLines;
}

void seedForBenchmark(Anonymizer &anonymizer, const SeedLevel seedLevel)
{
    if (seedLevel == SeedLevel::Nothing) {
        return;
    }
    anonymizer.seedUser(u"user"_s);
    anonymizer.seedServer(u"https://cloud.example.com"_s);
    anonymizer.seedPath(u"/home/user/Documents"_s);
    if (seedLevel == SeedLevel::ManyNames) {
        for (auto nameIndex = 0; nameIndex < benchmarkLogLineCount; ++nameIndex) {
            anonymizer.seedName(u"report-%1.txt"_s.arg(nameIndex), false);
        }
    }
}

bool addJournalRecord(SyncJournalDb &journal, const QByteArray &path, const bool isDirectory, const quint64 inode)
{
    SyncJournalFileRecord record;
    record._path = path;
    record._inode = inode;
    record._modtime = 123456789;
    record._type = isDirectory ? ItemTypeDirectory : ItemTypeFile;
    record._etag = "etag";
    record._fileId = "id" + QByteArray::number(inode);
    record._fileSize = 1;
    record._remotePerm = RemotePermissions::fromDbValue("RW");
    return static_cast<bool>(journal.setFileRecord(record));
}

bool fillBenchmarkJournal(SyncJournalDb &journal)
{
    quint64 inode = 1;
    for (auto folderIndex = 0; folderIndex < benchmarkFolderCount; ++folderIndex) {
        const auto folderPath = "folder-" + QByteArray::number(folderIndex);
        if (!addJournalRecord(journal, folderPath, true, inode++)) {
            return false;
        }
        for (auto subfolderIndex = 0; subfolderIndex < benchmarkSubfolderCount; ++subfolderIndex) {
            const auto subfolderPath = folderPath + "/sub-" + QByteArray::number(subfolderIndex);
            if (!addJournalRecord(journal, subfolderPath, true, inode++)) {
                return false;
            }
            for (auto fileIndex = 0; fileIndex < benchmarkFilesPerSubfolder; ++fileIndex) {
                // Unique names, like a real journal, so seeding cannot reuse an earlier name.
                const auto filePath = subfolderPath + "/document-" + QByteArray::number(inode) + ".txt";
                if (!addJournalRecord(journal, filePath, false, inode++)) {
                    return false;
                }
            }
        }
    }
    return true;
}

bool runCollector(JournalNameCollector &collector)
{
    QSignalSpy finishedSpy(&collector, &JournalNameCollector::finished);
    collector.start();
    return finishedSpy.wait(collectorTimeoutMilliseconds);
}

QMap<QByteArray, bool> collectedNames(const JournalNameCollector &collector)
{
    QMap<QByteArray, bool> isDirectoryByName;
    for (const auto &journalName : collector.names()) {
        isDirectoryByName.insert(journalName.name, journalName.isDirectory);
    }
    return isDirectoryByName;
}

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

gzFile openGzipFile(const QString &path, const char *mode)
{
#ifdef Q_OS_WIN
    return gzopen_w(reinterpret_cast<const wchar_t *>(path.utf16()), mode);
#else
    return gzopen(path.toUtf8().constData(), mode);
#endif
}

QByteArray readGzip(const QString &path)
{
    const auto gzipFile = openGzipFile(path, "rb");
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

bool writeGzip(const QString &path, const QString &content)
{
    const auto gzipFile = openGzipFile(path, "wb");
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

#ifndef Q_OS_WIN
    void testLookupTableIsOwnerOnly()
    {
        QTemporaryDir temporaryDir;
        QVERIFY(temporaryDir.isValid());
        const auto destinationPath = temporaryDir.filePath(QStringLiteral("archive-lookup.txt"));
        constexpr auto groupAndOthers = QFileDevice::ReadGroup | QFileDevice::WriteGroup | QFileDevice::ReadOther | QFileDevice::WriteOther;

        // An existing world readable file keeps its permissions unless they are reset.
        QFile existingFile(destinationPath);
        QVERIFY(existingFile.open(QIODevice::WriteOnly));
        existingFile.close();
        QVERIFY(existingFile.setPermissions(QFileDevice::ReadOwner | QFileDevice::WriteOwner | QFileDevice::ReadGroup | QFileDevice::ReadOther));

        Anonymizer anonymizer;
        anonymizer.seedUser(QStringLiteral("username"));
        QVERIFY(DebugArchiveAnonymizer::writeLookupTable(anonymizer, destinationPath));
        QVERIFY(!(QFile::permissions(destinationPath) & groupAndOthers));
    }
#endif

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

    void testQtCategoryEntriesAreDropped_data()
    {
        QTest::addColumn<bool>("gzipSource");
        QTest::newRow("plain source") << false;
        QTest::newRow("gzip source") << true;
    }

    void testQtCategoryEntriesAreDropped()
    {
        QFETCH(bool, gzipSource);
        QTemporaryDir temporaryDir;
        QVERIFY(temporaryDir.isValid());
        const auto sourcePath = temporaryDir.filePath(gzipSource ? u"nextcloud.log.gz"_s : u"nextcloud.log"_s);
        const auto destinationPath = temporaryDir.filePath(u"out.log"_s);
        const auto logContent =
            u"2026-12-14 13:18:34:866 [ debug qt.text.emojisegmenter unknown:0 ]\t[ unknown ]:\tChecking character 0 , ucs4 == 'x'\n"
            "{\n"
            "    \"text\": \"continuation of the dropped entry\"\n"
            "}\n"
            "2026-12-14 13:18:34:867 [ warning qt.network.ssl unknown:0 ]\t[ unknown ]:\tHandshake failed for username\n"
            "{\n"
            "    \"detail\": \"continuation of a kept entry\"\n"
            "}\n"
            "2026-12-14 13:18:35:000 [ info nextcloud.sync.engine /a.cpp:1 ]:\tsync for username\n"
            "2026-12-14 13:18:36:000 [ debug default /b.cpp:2 ]:\tmentions qt.text in the message\n"_s;
        QVERIFY(gzipSource ? writeGzip(sourcePath, logContent) : writeText(sourcePath, logContent));

        Anonymizer anonymizer;
        anonymizer.seedUser(u"username"_s);

        QVERIFY(DebugArchiveAnonymizer::anonymizeLogFile(anonymizer, sourcePath, destinationPath));
        QCOMPARE(readText(destinationPath),
                 u"2026-12-14 13:18:34:867 [ warning qt.network.ssl unknown:0 ]\t[ unknown ]:\tHandshake failed for user1\n"
                 "{\n"
                 "    \"detail\": \"continuation of a kept entry\"\n"
                 "}\n"
                 "2026-12-14 13:18:35:000 [ info nextcloud.sync.engine /a.cpp:1 ]:\tsync for user1\n"
                 "2026-12-14 13:18:36:000 [ debug default /b.cpp:2 ]:\tmentions qt.text in the message\n"_s);
    }

    void testAnonymizeLogToGzipDestinationFailsForMissingSource()
    {
        QTemporaryDir temporaryDir;
        QVERIFY(temporaryDir.isValid());
        const auto destinationPath = temporaryDir.filePath(u"out.log.gz"_s);
        Anonymizer anonymizer;
        QVERIFY(!DebugArchiveAnonymizer::anonymizeLogFile(anonymizer, temporaryDir.filePath(u"does-not-exist.log"_s), destinationPath));
        QVERIFY(!QFileInfo::exists(destinationPath));
    }

    // On Windows a non ASCII user name puts the temporary and log folders under such a path.
    void testAnonymizeLogInNonAsciiDirectory()
    {
        QTemporaryDir temporaryDir;
        QVERIFY(temporaryDir.isValid());
        const auto directoryPath = temporaryDir.filePath(u"Müller 日本語"_s);
        QVERIFY(QDir().mkpath(directoryPath));
        const auto sourcePath = directoryPath + u"/nextcloud.log.gz"_s;
        const auto destinationPath = directoryPath + u"/out.log.gz"_s;
        QVERIFY(writeGzip(sourcePath, u"sync for username\n"_s));

        Anonymizer anonymizer;
        anonymizer.seedUser(u"username"_s);

        QVERIFY(DebugArchiveAnonymizer::anonymizeLogFile(anonymizer, sourcePath, destinationPath));
        QCOMPARE(QString::fromUtf8(readGzip(destinationPath)), u"sync for user1\n"_s);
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

    void testCollectorReadsNamesOfNestedJournal()
    {
        QTemporaryDir temporaryDir;
        QVERIFY(temporaryDir.isValid());
        SyncJournalDb journal(temporaryDir.filePath(u"sync.db"_s));
        QVERIFY(addJournalRecord(journal, "docs", true, 1));
        QVERIFY(addJournalRecord(journal, "docs/report.txt", false, 2));
        QVERIFY(addJournalRecord(journal, "docs/sub", true, 3));
        QVERIFY(addJournalRecord(journal, "docs/sub/deep.png", false, 4));
        QVERIFY(addJournalRecord(journal, "top.txt", false, 5));

        JournalNameCollector collector({&journal});
        QVERIFY(runCollector(collector));

        const QMap<QByteArray, bool> expectedNames{{"docs", true}, {"report.txt", false}, {"sub", true}, {"deep.png", false}, {"top.txt", false}};
        QVERIFY(collector.isComplete());
        QCOMPARE(collector.names().size(), expectedNames.size());
        QCOMPARE(collectedNames(collector), expectedNames);
    }

    void testCollectorReadsEmptyJournal()
    {
        QTemporaryDir temporaryDir;
        QVERIFY(temporaryDir.isValid());
        SyncJournalDb journal(temporaryDir.filePath(u"sync.db"_s));

        JournalNameCollector collector({&journal});
        QVERIFY(runCollector(collector));

        QVERIFY(collector.isComplete());
        QVERIFY(collector.names().isEmpty());
    }

    void testSeedJournalNames()
    {
        const QList<DebugArchiveAnonymizer::JournalName> journalNames{
            {"docs", true},
            {"report.txt", false},
            {QStringLiteral("日本語.txt").toUtf8(), false},
        };

        Anonymizer anonymizer;
        DebugArchiveAnonymizer::seedJournalNames(anonymizer, journalNames);

        QCOMPARE(anonymizer.anonymizeText(u"open docs/report.txt"_s), u"open dir_1/file_1.txt"_s);
        QCOMPARE(anonymizer.anonymizeText(u"see 日本語.txt now"_s), u"see file_2.txt now"_s);
    }

    void testSeedNamesReadFromJournal()
    {
        QTemporaryDir temporaryDir;
        QVERIFY(temporaryDir.isValid());
        SyncJournalDb journal(temporaryDir.filePath(u"sync.db"_s));
        QVERIFY(addJournalRecord(journal, "Projects", true, 1));
        QVERIFY(addJournalRecord(journal, "Projects/plan.docx", false, 2));

        JournalNameCollector collector({&journal});
        QVERIFY(runCollector(collector));
        Anonymizer anonymizer;
        DebugArchiveAnonymizer::seedJournalNames(anonymizer, collector.names());

        QCOMPARE(anonymizer.anonymizeText(u"sync Projects/plan.docx done"_s), u"sync dir_1/file_1.docx done"_s);
    }

    // A zero budget ends every slice after one folder, so a big journal needs many event loop turns.
    void testCollectorReadsLargeJournalInSlices()
    {
        constexpr auto expectedNameCount = benchmarkFolderCount * (1 + benchmarkSubfolderCount * (1 + benchmarkFilesPerSubfolder));
        QTemporaryDir temporaryDir;
        QVERIFY(temporaryDir.isValid());
        SyncJournalDb journal(temporaryDir.filePath(u"sync.db"_s));
        QVERIFY(fillBenchmarkJournal(journal));

        JournalNameCollector collector({&journal}, std::chrono::milliseconds::zero());
        QVERIFY(runCollector(collector));

        QVERIFY(collector.isComplete());
        QVERIFY(collector.sliceCount() > 1);
        QCOMPARE(static_cast<int>(collector.names().size()), expectedNameCount);
    }

    void testCollectorReadsEveryJournal()
    {
        QTemporaryDir temporaryDir;
        QVERIFY(temporaryDir.isValid());
        SyncJournalDb firstJournal(temporaryDir.filePath(u"first.db"_s));
        SyncJournalDb secondJournal(temporaryDir.filePath(u"second.db"_s));
        QVERIFY(addJournalRecord(firstJournal, "first.txt", false, 1));
        QVERIFY(addJournalRecord(secondJournal, "second.txt", false, 1));

        JournalNameCollector collector({&firstJournal, &secondJournal});
        QVERIFY(runCollector(collector));

        QVERIFY(collector.isComplete());
        QCOMPARE(collectedNames(collector), (QMap<QByteArray, bool>{{"first.txt", false}, {"second.txt", false}}));
    }

    // A folder removed while the collector waits for its turn must not crash it and must be reported.
    void testCollectorSurvivesRemovedJournal()
    {
        QTemporaryDir temporaryDir;
        QVERIFY(temporaryDir.isValid());
        auto removedJournal = std::make_unique<SyncJournalDb>(temporaryDir.filePath(u"removed.db"_s));
        SyncJournalDb keptJournal(temporaryDir.filePath(u"kept.db"_s));
        QVERIFY(addJournalRecord(*removedJournal, "removed.txt", false, 1));
        QVERIFY(addJournalRecord(keptJournal, "kept.txt", false, 1));

        JournalNameCollector collector({removedJournal.get(), &keptJournal});
        QSignalSpy finishedSpy(&collector, &JournalNameCollector::finished);
        collector.start();
        removedJournal.reset();
        QVERIFY(finishedSpy.wait(collectorTimeoutMilliseconds));

        QVERIFY(!collector.isComplete());
        QCOMPARE(collectedNames(collector), (QMap<QByteArray, bool>{{"kept.txt", false}}));
    }

    // Measures where the time goes when a log is anonymized. The rows add one cost at a time:
    // the IP passes alone, the name matcher with a few seeds, and the matcher with a seed per journal entry.
    void benchmarkAnonymizeLogFile_data()
    {
        QTest::addColumn<int>("seedLevel");
        QTest::newRow("1 IP passes only, nothing seeded") << static_cast<int>(SeedLevel::Nothing);
        QTest::newRow("2 user, server and path seeded") << static_cast<int>(SeedLevel::FewSeeds);
        QTest::newRow("3 plus one seeded name per log line") << static_cast<int>(SeedLevel::ManyNames);
    }

    void benchmarkAnonymizeLogFile()
    {
        QFETCH(int, seedLevel);
        QTemporaryDir temporaryDir;
        QVERIFY(temporaryDir.isValid());
        const auto sourcePath = temporaryDir.filePath(u"nextcloud.log"_s);
        const auto destinationPath = temporaryDir.filePath(u"out.log"_s);
        QVERIFY(writeText(sourcePath, benchmarkLogContent().join(u'\n') + u'\n'));

        // Seeding happens once, so the benchmark measures the log processing only.
        Anonymizer anonymizer;
        seedForBenchmark(anonymizer, static_cast<SeedLevel>(seedLevel));

        auto anonymized = false;
        QBENCHMARK {
            anonymized = DebugArchiveAnonymizer::anonymizeLogFile(anonymizer, sourcePath, destinationPath);
        }
        QVERIFY(anonymized);
    }

    // The same rows on lines in memory. The gap to benchmarkAnonymizeLogFile is file and gzip handling.
    void benchmarkAnonymizeText_data()
    {
        benchmarkAnonymizeLogFile_data();
    }

    void benchmarkAnonymizeText()
    {
        QFETCH(int, seedLevel);
        const auto logLines = benchmarkLogContent();
        Anonymizer anonymizer;
        seedForBenchmark(anonymizer, static_cast<SeedLevel>(seedLevel));

        qsizetype anonymizedLength = 0;
        QBENCHMARK {
            for (const auto &logLine : logLines) {
                anonymizedLength += anonymizer.anonymizeText(logLine).size();
            }
        }
        QVERIFY(anonymizedLength > 0);
    }
};

QTEST_GUILESS_MAIN(TestDebugArchiveAnonymizer)
#include "testdebugarchiveanonymizer.moc"
