/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "autodehydration.h"

#include "common/syncjournaldb.h"
#include "common/syncjournalfilerecord.h"
#include "common/vfs.h"
#include "config.h"
#include "filesystem.h"
#include "syncenginetestutils.h"

#include <QTemporaryDir>
#include <QTest>

#include <chrono>

using namespace OCC;
using namespace std::chrono_literals;

Q_DECLARE_METATYPE(OCC::Optional<OCC::PinState>)

namespace
{

constexpr auto unusedFor = std::chrono::days(30);
constexpr auto beyondThreshold = std::chrono::days(31);

#define DVSUFFIX APPLICATION_DOTVIRTUALFILE_SUFFIX

QDateTime referenceNow()
{
    return QDateTime(QDate(2026, 6, 15), QTime(12, 0), QTimeZone::UTC);
}

AutoDehydration::FileState unusedFile(const QString &path)
{
    return {path, PinState::Unspecified, referenceNow().addDays(-beyondThreshold.count()), true, false};
}

QSharedPointer<Vfs> setupSuffixVfs(FakeFolder &folder)
{
    auto suffixVfs = QSharedPointer<Vfs>(createVfsFromPlugin(Vfs::WithSuffix).release());
    folder.switchToVfs(suffixVfs);
    // Keeps the already synced files hydrated, as enabling virtual files on an existing folder does.
    folder.syncJournal().internalPinStates().setForPath("", PinState::Unspecified);
    return suffixVfs;
}

bool isDehydrated(FakeFolder &folder, const QString &path)
{
    auto localState = folder.currentLocalState();
    return !localState.find(path) && localState.find(QString(path + QStringLiteral(DVSUFFIX)));
}

ItemType journalType(FakeFolder &folder, const QString &path)
{
    SyncJournalFileRecord record;
    if (!folder.syncJournal().getFileRecord(path, &record) || !record.isValid()) {
        return ItemTypeSkip;
    }
    return record._type;
}

}

class TestAutoDehydration : public QObject
{
    Q_OBJECT

private Q_SLOTS:
    void initTestCase()
    {
        QStandardPaths::setTestModeEnabled(true);
    }

    void testIsSupported_data()
    {
        QTest::addColumn<Vfs::Mode>("mode");
        QTest::addColumn<bool>("supported");

        QTest::newRow("off") << Vfs::Off << false;
        QTest::newRow("windows cloud files API") << Vfs::WindowsCfApi << false;
        QTest::newRow("suffix") << Vfs::WithSuffix << true;
        QTest::newRow("xattr") << Vfs::XAttr << true;
        QTest::newRow("OpenVFS") << Vfs::OpenVFS << true;
    }

    void testIsSupported()
    {
        QFETCH(Vfs::Mode, mode);
        QFETCH(bool, supported);

        QCOMPARE(AutoDehydration::isSupported(mode), supported);
    }

    void testSelectFilesToDehydrate_data()
    {
        QTest::addColumn<Optional<PinState>>("pinState");
        QTest::addColumn<qint64>("secondsSinceLastUse");
        QTest::addColumn<bool>("inSync");
        QTest::addColumn<bool>("inUse");
        QTest::addColumn<bool>("selected");

        const qint64 threshold = std::chrono::duration_cast<std::chrono::seconds>(unusedFor).count();
        const qint64 beyond = std::chrono::duration_cast<std::chrono::seconds>(beyondThreshold).count();
        const auto unspecified = Optional<PinState>(PinState::Unspecified);

        QTest::newRow("unused for longer") << unspecified << beyond << true << false << true;
        QTest::newRow("unused for exactly the threshold") << unspecified << threshold << true << false << true;
        QTest::newRow("used one second within the threshold") << unspecified << threshold - 1 << true << false << false;
        QTest::newRow("used just now") << unspecified << qint64{0} << true << false << false;
        QTest::newRow("used in the future") << unspecified << -beyond << true << false << false;
        QTest::newRow("always local") << Optional<PinState>(PinState::AlwaysLocal) << beyond << true << false << false;
        QTest::newRow("online only") << Optional<PinState>(PinState::OnlineOnly) << beyond << true << false << false;
        QTest::newRow("inherited") << Optional<PinState>(PinState::Inherited) << beyond << true << false << false;
        QTest::newRow("excluded") << Optional<PinState>(PinState::Excluded) << beyond << true << false << false;
        QTest::newRow("unknown pin state") << Optional<PinState>() << beyond << true << false << false;
        QTest::newRow("modified or not uploaded") << unspecified << beyond << false << false << false;
        QTest::newRow("in use") << unspecified << beyond << true << true << false;
    }

    void testSelectFilesToDehydrate()
    {
        QFETCH(Optional<PinState>, pinState);
        QFETCH(qint64, secondsSinceLastUse);
        QFETCH(bool, inSync);
        QFETCH(bool, inUse);
        QFETCH(bool, selected);

        const QList<AutoDehydration::FileState> files{
            {QStringLiteral("A/file.txt"), pinState, referenceNow().addSecs(-secondsSinceLastUse), inSync, inUse},
        };

        const auto result = AutoDehydration::selectFilesToDehydrate(files, referenceNow(), unusedFor);
        QCOMPARE(result, selected ? QStringList{QStringLiteral("A/file.txt")} : QStringList{});
    }

    void testSelectFilesToDehydrateSkipsUnknownLastUse()
    {
        auto file = unusedFile(QStringLiteral("a"));
        file.lastUsed = {};

        QVERIFY(AutoDehydration::selectFilesToDehydrate({file}, referenceNow(), unusedFor).isEmpty());
    }

    void testSelectFilesToDehydrateIsOffWithoutPositiveDuration()
    {
        const QList<AutoDehydration::FileState> files{unusedFile(QStringLiteral("a"))};

        QVERIFY(AutoDehydration::selectFilesToDehydrate(files, referenceNow(), std::chrono::days::zero()).isEmpty());
        QVERIFY(AutoDehydration::selectFilesToDehydrate(files, referenceNow(), -unusedFor).isEmpty());
    }

    void testSelectFilesToDehydrateKeepsOnlyQualifyingFiles()
    {
        auto pinned = unusedFile(QStringLiteral("pinned"));
        pinned.pinState = PinState::AlwaysLocal;
        auto modified = unusedFile(QStringLiteral("modified"));
        modified.inSync = false;
        auto recent = unusedFile(QStringLiteral("recent"));
        recent.lastUsed = referenceNow().addDays(-1);

        const QList<AutoDehydration::FileState> files{unusedFile(QStringLiteral("first")), pinned, modified, recent, unusedFile(QStringLiteral("B/second"))};

        const auto result = AutoDehydration::selectFilesToDehydrate(files, referenceNow(), unusedFor);
        QCOMPARE(result, (QStringList{QStringLiteral("first"), QStringLiteral("B/second")}));
    }

    void testLastUsedIsNotBeforeTheFileWasWritten()
    {
        QTemporaryDir dir;
        QVERIFY(dir.isValid());
        const auto path = dir.filePath(QStringLiteral("downloaded.txt"));
        const auto beforeWriting = QDateTime::currentDateTimeUtc().addSecs(-1);

        QFile file(path);
        QVERIFY(file.open(QIODevice::WriteOnly));
        QVERIFY(file.write("content") > 0);
        file.close();
        // The client gives a downloaded file the server's modification and access time.
        const auto serverModificationTime = beforeWriting.addDays(-beyondThreshold.count());
        QVERIFY(FileSystem::setModTime(path, serverModificationTime.toSecsSinceEpoch()));

        const auto lastUsed = AutoDehydration::lastUsed(QFileInfo(path));
        QVERIFY2(lastUsed >= beforeWriting, qPrintable(lastUsed.toString(Qt::ISODate)));
    }

    void testRequestDehydrationWithSuffixVfs()
    {
        if (!isVfsPluginAvailable(Vfs::WithSuffix)) {
            QSKIP("The suffix virtual files plugin cannot be loaded");
        }

        FakeFolder fakeFolder{FileInfo::A12_B12_C12_S12()};
        auto vfs = setupSuffixVfs(fakeFolder);
        QVERIFY(fakeFolder.syncOnce());
        QCOMPARE(fakeFolder.currentLocalState(), fakeFolder.currentRemoteState());

        QVERIFY(vfs->setPinState(QStringLiteral("A/a2"), PinState::AlwaysLocal));
        fakeFolder.localModifier().appendByte(QStringLiteral("B/b1"));
        fakeFolder.localModifier().insert(QStringLiteral("B/new"));

        // Recently used files stay hydrated.
        const auto now = QDateTime::currentDateTimeUtc();
        QVERIFY(AutoDehydration::requestDehydration(fakeFolder.syncJournal(), *vfs, fakeFolder.localPath(), now, unusedFor).isEmpty());

        const auto later = now.addDays(beyondThreshold.count());
        const auto marked = AutoDehydration::requestDehydration(fakeFolder.syncJournal(), *vfs, fakeFolder.localPath(), later, unusedFor);
        QVERIFY(marked.contains(QStringLiteral("A/a1")));
        QVERIFY(marked.contains(QStringLiteral("C/c1")));
        QVERIFY(!marked.contains(QStringLiteral("A/a2")));
        QVERIFY(!marked.contains(QStringLiteral("B/b1")));
        QVERIFY(!marked.contains(QStringLiteral("B/new")));
        QCOMPARE(journalType(fakeFolder, QStringLiteral("A/a1")), ItemTypeVirtualFileDehydration);
        QCOMPARE(journalType(fakeFolder, QStringLiteral("A/a2")), ItemTypeFile);

        // A file changed after it was marked is uploaded instead of dehydrated.
        fakeFolder.localModifier().appendByte(QStringLiteral("C/c1"));

        QVERIFY(fakeFolder.syncOnce());

        QVERIFY(isDehydrated(fakeFolder, QStringLiteral("A/a1")));
        QCOMPARE(journalType(fakeFolder, QStringLiteral("A/a1" DVSUFFIX)), ItemTypeVirtualFile);
        QVERIFY(fakeFolder.currentLocalState().find(QStringLiteral("A/a2")));
        QCOMPARE(fakeFolder.currentLocalState().find(QStringLiteral("B/b1"))->size, fakeFolder.currentRemoteState().find(QStringLiteral("B/b1"))->size);
        QVERIFY(fakeFolder.currentRemoteState().find(QStringLiteral("B/new")));
        QVERIFY(!isDehydrated(fakeFolder, QStringLiteral("C/c1")));
        QCOMPARE(fakeFolder.currentLocalState().find(QStringLiteral("C/c1"))->size, fakeFolder.currentRemoteState().find(QStringLiteral("C/c1"))->size);
        QCOMPARE(journalType(fakeFolder, QStringLiteral("C/c1")), ItemTypeFile);

        // A dehydrated file is not marked again.
        const auto markedAgain = AutoDehydration::requestDehydration(fakeFolder.syncJournal(), *vfs, fakeFolder.localPath(), later, unusedFor);
        QVERIFY(!markedAgain.contains(QStringLiteral("A/a1")));
        QVERIFY(!markedAgain.contains(QStringLiteral("A/a1" DVSUFFIX)));
    }
};

QTEST_GUILESS_MAIN(TestAutoDehydration)
#include "testautodehydration.moc"
