/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include <QtTest>

#include <QDir>
#include <QFile>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QStandardPaths>
#include <QTemporaryDir>

#include "accountmanager.h"
#include "configfile.h"
#include "folderman.h"
#include "macOS/syncstatuswidgetpublisher.h"
#include "syncengine.h"
#include "syncfileitem.h"
#include "systray.h"

#include "foldermantestutils.h"
#include "testhelper.h"

#include <chrono>
#include <memory>

using namespace OCC;
using namespace std::chrono_literals;
using Mac::SyncStatusWidgetCommandObserver;
using Mac::SyncStatusWidgetPublisher;

namespace
{

constexpr std::chrono::milliseconds shortCoalesceDelay = 10ms;
constexpr std::chrono::milliseconds longMinimumInterval = 1s;
constexpr auto publicationTimeout = 5000;

QJsonObject readSnapshot(const QString &path)
{
    QFile file(path);
    if (!file.open(QIODevice::ReadOnly)) {
        return {};
    }
    return QJsonDocument::fromJson(file.readAll()).object();
}

}

class TestSyncStatusWidgetPublisher : public QObject
{
    Q_OBJECT

    QTemporaryDir _configDir;
    QTemporaryDir _folderDir;
    std::unique_ptr<QTemporaryDir> _snapshotDir;
    FolderManTestHelper _folderManHelper;
    AccountState *_accountState = nullptr;
    QExplicitlySharedDataPointer<FakeAccountState> _fakeAccountState;
    Folder *_folder = nullptr;
    int _reloads = 0;

    [[nodiscard]] QString snapshotPath() const
    {
        // A missing directory, to check that the publisher creates it.
        return _snapshotDir->filePath(QStringLiteral("container/SyncStatusWidget.json"));
    }

    [[nodiscard]] std::unique_ptr<SyncStatusWidgetPublisher> createPublisher(std::chrono::milliseconds minimumInterval = longMinimumInterval)
    {
        return std::make_unique<SyncStatusWidgetPublisher>(
            snapshotPath(),
            [this] {
                ++_reloads;
            },
            shortCoalesceDelay,
            minimumInterval);
    }

private Q_SLOTS:
    void initTestCase()
    {
        QVERIFY(_configDir.isValid());
        QVERIFY(_folderDir.isValid());
        QStandardPaths::setTestModeEnabled(true);
        ConfigFile::setConfDir(_configDir.path());

        // Account construction references the Systray singleton.
        Systray::instance()->create();

        auto account = Account::create();
        account->setUrl(QUrl(QStringLiteral("https://cloud.example.com")));
        account->setDavUser(QStringLiteral("alice"));
        account->setCredentials(new HttpCredentialsTest(QStringLiteral("alice"), QStringLiteral("secret")));
        _accountState = AccountManager::instance()->addAccount(account);
        QVERIFY(_accountState);
    }

    void cleanupTestCase()
    {
        AccountManager::instance()->removeAccountState(_accountState);
    }

    void init()
    {
        _snapshotDir = std::make_unique<QTemporaryDir>();
        QVERIFY(_snapshotDir->isValid());
        _reloads = 0;
    }

    void cleanup()
    {
        if (_folder) {
            FolderMan::instance()->removeFolder(_folder);
            _folder = nullptr;
        }
        _fakeAccountState.reset();
        _snapshotDir.reset();
    }

    void accountStatusFollowsTheFolders()
    {
        auto account = Account::create();
        account->setUrl(QUrl(QStringLiteral("https://cloud.example.com")));
        account->setDavUser(QStringLiteral("bob"));
        account->setCredentials(new HttpCredentialsTest(QStringLiteral("bob"), QStringLiteral("secret")));
        _fakeAccountState = QExplicitlySharedDataPointer<FakeAccountState>(new FakeAccountState(account));
        auto &accountState = *_fakeAccountState;
        _folder = FolderMan::instance()->addFolder(&accountState, folderDefinition(_folderDir.path()));
        QVERIFY(_folder);

        auto status = SyncStatusWidgetPublisher::accountStatus(accountState);
        QCOMPARE(status.value(QStringLiteral("id")).toString(), account->id());
        QCOMPARE(status.value(QStringLiteral("displayName")).toString(), account->displayName());
        QCOMPARE(status.value(QStringLiteral("state")).toString(), QStringLiteral("upToDate"));
        QCOMPARE(status.value(QStringLiteral("pendingFiles")).toInteger(), 0);
        QVERIFY(!status.contains(QStringLiteral("lastSyncTime")));

        _folder->setSyncState(SyncResult::Success);
        status = SyncStatusWidgetPublisher::accountStatus(accountState);
        QCOMPARE(status.value(QStringLiteral("state")).toString(), QStringLiteral("upToDate"));
        QCOMPARE(status.value(QStringLiteral("lastSyncTime")).toString(), _folder->syncResult().syncTime().toUTC().toString(Qt::ISODate));

        SyncFileItem item;
        item._instruction = CSYNC_INSTRUCTION_NEW;
        item._affectedItems = 3;
        _folder->syncEngine().progressInfo()->adjustTotalsForFile(item);
        _folder->setSyncState(SyncResult::SyncRunning);
        status = SyncStatusWidgetPublisher::accountStatus(accountState);
        QCOMPARE(status.value(QStringLiteral("state")).toString(), QStringLiteral("syncing"));
        QCOMPARE(status.value(QStringLiteral("pendingFiles")).toInteger(), 3);
        QVERIFY(!status.contains(QStringLiteral("lastSyncTime")));

        _folder->setSyncState(SyncResult::Error);
        status = SyncStatusWidgetPublisher::accountStatus(accountState);
        QCOMPARE(status.value(QStringLiteral("state")).toString(), QStringLiteral("error"));

        _folder->setSyncPaused(true);
        status = SyncStatusWidgetPublisher::accountStatus(accountState);
        QCOMPARE(status.value(QStringLiteral("state")).toString(), QStringLiteral("paused"));

        accountState.setStateForTesting(AccountState::Disconnected);
        status = SyncStatusWidgetPublisher::accountStatus(accountState);
        QCOMPARE(status.value(QStringLiteral("state")).toString(), QStringLiteral("offline"));
    }

    void snapshotSummarisesAccountsAndPauseState()
    {
        auto snapshot = SyncStatusWidgetPublisher::snapshot(true);
        QCOMPARE(snapshot.value(QStringLiteral("version")).toInt(), SyncStatusWidgetPublisher::snapshotVersion);
        QCOMPARE(snapshot.value(QStringLiteral("clientRunning")).toBool(), true);
        QCOMPARE(snapshot.value(QStringLiteral("canPause")).toBool(), false);
        QCOMPARE(snapshot.value(QStringLiteral("allPaused")).toBool(), false);

        const auto accounts = snapshot.value(QStringLiteral("accounts")).toArray();
        QCOMPARE(accounts.size(), 1);
        QCOMPARE(accounts.first().toObject(), SyncStatusWidgetPublisher::accountStatus(*_accountState));

        _folder = FolderMan::instance()->addFolder(_accountState, folderDefinition(_folderDir.path()));
        QVERIFY(_folder);
        snapshot = SyncStatusWidgetPublisher::snapshot(false);
        QCOMPARE(snapshot.value(QStringLiteral("clientRunning")).toBool(), false);
        QCOMPARE(snapshot.value(QStringLiteral("canPause")).toBool(), true);
        QCOMPARE(snapshot.value(QStringLiteral("allPaused")).toBool(), false);

        _folder->setSyncPaused(true);
        snapshot = SyncStatusWidgetPublisher::snapshot(true);
        QCOMPARE(snapshot.value(QStringLiteral("allPaused")).toBool(), true);
    }

    void publishNowWritesTheSnapshotOnceAndReloadsTheWidgets()
    {
        const auto publisher = createPublisher();

        publisher->publishNow();
        QCOMPARE(_reloads, 1);
        QCOMPARE(readSnapshot(snapshotPath()), SyncStatusWidgetPublisher::snapshot(true));
        // QSaveFile renames its temporary file into place, so nothing else is left behind.
        QCOMPARE(QDir(QFileInfo(snapshotPath()).absolutePath()).entryList(QDir::Files | QDir::Hidden), QStringList{QFileInfo(snapshotPath()).fileName()});

        publisher->publishNow();
        QCOMPARE(_reloads, 1);
    }

    void changesArePublishedNoMoreOftenThanTheMinimumInterval()
    {
        _folder = FolderMan::instance()->addFolder(_accountState, folderDefinition(_folderDir.path()));
        QVERIFY(_folder);
        const auto publisher = createPublisher();

        // The publisher publishes the initial status on its own.
        QTRY_COMPARE_WITH_TIMEOUT(_reloads, 1, publicationTimeout);

        _folder->setSyncPaused(true);
        QTest::qWait(longMinimumInterval / 2);
        QCOMPARE(_reloads, 1);

        QTRY_COMPARE_WITH_TIMEOUT(_reloads, 2, publicationTimeout);
        QCOMPARE(readSnapshot(snapshotPath()).value(QStringLiteral("allPaused")).toBool(), true);
    }

    void commandsPauseAndResumeAllFoldersAndPublishRightAway()
    {
        _folder = FolderMan::instance()->addFolder(_accountState, folderDefinition(_folderDir.path()));
        QVERIFY(_folder);
        const auto publisher = createPublisher();

        publisher->applyCommand(SyncStatusWidgetCommandObserver::Command::Pause);
        QVERIFY(_folder->syncPaused());
        QCOMPARE(_reloads, 1);
        QCOMPARE(readSnapshot(snapshotPath()).value(QStringLiteral("allPaused")).toBool(), true);

        publisher->applyCommand(SyncStatusWidgetCommandObserver::Command::Resume);
        QVERIFY(!_folder->syncPaused());
        QCOMPARE(_reloads, 2);
        QCOMPARE(readSnapshot(snapshotPath()).value(QStringLiteral("allPaused")).toBool(), false);
    }

    void nothingIsPublishedAfterTheClientStopped()
    {
        _folder = FolderMan::instance()->addFolder(_accountState, folderDefinition(_folderDir.path()));
        QVERIFY(_folder);
        const auto publisher = createPublisher(shortCoalesceDelay);

        publisher->publishClientStopped();
        QCOMPARE(_reloads, 1);
        const auto stoppedSnapshot = readSnapshot(snapshotPath());
        QCOMPARE(stoppedSnapshot.value(QStringLiteral("clientRunning")).toBool(), false);

        _folder->setSyncPaused(true);
        publisher->publishNow();
        QTest::qWait(shortCoalesceDelay * 10);
        QCOMPARE(_reloads, 1);
        QCOMPARE(readSnapshot(snapshotPath()), stoppedSnapshot);
    }

    void failedWritesDoNotReloadTheWidgets()
    {
        // A regular file where the container directory should be.
        QFile blocker(_snapshotDir->filePath(QStringLiteral("container")));
        QVERIFY(blocker.open(QIODevice::WriteOnly));
        blocker.close();
        const auto publisher = createPublisher();

        publisher->publishNow();
        QCOMPARE(_reloads, 0);
        QVERIFY(!QFileInfo::exists(snapshotPath()));
    }
};

QTEST_MAIN(TestSyncStatusWidgetPublisher)
#include "testsyncstatuswidgetpublisher.moc"
