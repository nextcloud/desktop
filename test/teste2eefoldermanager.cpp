/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "account.h"
#include "accountmanager.h"
#include "accountstate.h"
#include "clientsideencryption.h"
#include "configfile.h"
#include "e2eefoldermanager.h"
#include "folder.h"
#include "folderman.h"
#include "logger.h"
#include "syncenginetestutils.h"

#include <QDateTime>
#include <QDir>
#include <QPointer>
#include <QSignalSpy>
#include <QStandardPaths>
#include <QTemporaryDir>
#include <QTest>
#include <QUrl>

#include <memory>

using namespace OCC;
using namespace Qt::StringLiterals;

namespace
{

AccountPtr createTestAccount(const QString &serverUrl, const QString &user, FakeQNAM **qnamOut = nullptr)
{
    auto account = Account::create();
    account->setUrl(QUrl(serverUrl));
    account->setDavUser(user);
    auto *qnam = new FakeQNAM({});
    qnam->setOverride([qnam](QNetworkAccessManager::Operation op, const QNetworkRequest &req, QIODevice *) -> QNetworkReply * {
        return new FakeErrorReply(op, req, qnam, 404);
    });
    if (qnamOut) {
        *qnamOut = qnam;
    }
    account->setCredentials(new FakeCredentials{qnam});
    return account;
}

void markAccountConnected(AccountState *accountState)
{
    QVERIFY(QMetaObject::invokeMethod(accountState,
                                      "slotConnectionValidatorResult",
                                      Qt::DirectConnection,
                                      Q_ARG(OCC::ConnectionValidator::Status, ConnectionValidator::Connected),
                                      Q_ARG(QStringList, QStringList{})));
    QVERIFY(accountState->isConnected());
}

void markE2eeInitialized(const AccountPtr &account)
{
    const auto mnemonic = u"alpha bravo charlie delta echo foxtrot golf hotel india juliet kilo lima"_s;
    QVERIFY(QMetaObject::invokeMethod(account->e2e(), "setMnemonic", Qt::DirectConnection, Q_ARG(QString, mnemonic)));
    QVERIFY(account->e2e()->isInitialized());
}

void insertDirectoryJournalRecord(Folder *folder, const QByteArray &path, const QByteArray &etag)
{
    SyncJournalFileRecord record;
    record._path = path;
    record._fileId = "42oc123xyz987e"_ba;
    record._inode = 1;
    record._modtime = QDateTime::currentSecsSinceEpoch();
    record._type = ItemTypeDirectory;
    record._etag = etag;
    QVERIFY(folder->journalDb()->setFileRecord(record));
}

} // namespace

class TestE2eeFolderManager : public QObject
{
    Q_OBJECT

    QTemporaryDir _configDir;
    QPointer<FolderMan> _folderMan;
    QList<AccountState *> _addedAccounts;
    std::vector<std::unique_ptr<QTemporaryDir>> _syncDirs;

    Folder *addSyncFolder(AccountState *accountState, const QString &alias)
    {
        auto dir = std::make_unique<QTemporaryDir>();
        if (!dir->isValid()) {
            return nullptr;
        }
        const auto localPath = dir->path();
        _syncDirs.push_back(std::move(dir));

        FolderDefinition def;
        def.localPath = localPath;
        def.targetPath = u"/"_s;
        def.alias = alias;
        return _folderMan->addFolder(accountState, def);
    }

    AccountState *registerAccount(const QString &serverUrl, const QString &user, const bool connected = true, FakeQNAM **qnamOut = nullptr)
    {
        const auto account = createTestAccount(serverUrl, user, qnamOut);
        const auto accountState = AccountManager::instance()->addAccount(account);
        _addedAccounts.append(accountState);
        if (connected) {
            markAccountConnected(accountState);
        }
        return accountState;
    }

private Q_SLOTS:
    void initTestCase()
    {
        OCC::Logger::instance()->setLogFlush(true);
        OCC::Logger::instance()->setLogDebug(true);

        QStandardPaths::setTestModeEnabled(true);
        QVERIFY(_configDir.isValid());
        QVERIFY(ConfigFile::setConfDir(_configDir.path()));
    }

    void init()
    {
        ConfigFile::setDeviceSourcesFactory([] {
            return std::vector<std::unique_ptr<SettingSource>>{};
        });
        FolderMan::resetInstance();
        _folderMan = FolderMan::instance();
        _folderMan->setSyncEnabled(false);
    }

    void cleanup()
    {
        if (_folderMan) {
            _folderMan->unloadAndDeleteAllFolders();
        }
        for (const auto accountState : _addedAccounts) {
            if (accountState) {
                AccountManager::instance()->removeAccountState(accountState);
            }
        }
        _addedAccounts.clear();
        _syncDirs.clear();
        ConfigFile::setDeviceSourcesFactory({});
    }

    void restoresTrackedE2eeFoldersOnInitializationFinished()
    {
        const auto accountState = registerAccount(u"https://cloud.example.com"_s, u"alice"_s);
        const auto folder = addSyncFolder(accountState, u"alice-root"_s);
        QVERIFY(folder);

        insertDirectoryJournalRecord(folder, "encrypted"_ba, "valid_etag"_ba);
        folder->journalDb()->setSelectiveSyncList(SyncJournalDb::SelectiveSyncBlackList, {u"encrypted/"_s, u"manual/"_s});
        folder->journalDb()->setSelectiveSyncList(SyncJournalDb::SelectiveSyncE2eFoldersToRemoveFromBlacklist, {u"encrypted/"_s});

        E2eeFolderManager manager;
        QSignalSpy scheduleSpy(_folderMan, &FolderMan::scheduleQueueChanged);

        markE2eeInitialized(accountState->account());
        Q_EMIT accountState->account()->e2e()->initializationFinished();

        auto ok = false;
        QCOMPARE(folder->journalDb()->getSelectiveSyncList(SyncJournalDb::SelectiveSyncBlackList, &ok), QStringList{u"manual/"_s});
        QVERIFY(ok);
        QVERIFY(folder->journalDb()->getSelectiveSyncList(SyncJournalDb::SelectiveSyncE2eFoldersToRemoveFromBlacklist, &ok).isEmpty());
        QVERIFY(ok);

        SyncJournalFileRecord rec;
        QVERIFY(folder->journalDb()->getFileRecord("encrypted"_ba, &rec) && rec.isValid());
        QCOMPARE(rec._etag, "_invalid_"_ba);
        QVERIFY(scheduleSpy.size() >= 1);
    }

    void ignoresInitializationFinishedWhenE2eeNotInitialized()
    {
        const auto accountState = registerAccount(u"https://cloud.example.com"_s, u"alice"_s);
        const auto folder = addSyncFolder(accountState, u"alice-root"_s);
        QVERIFY(folder);

        folder->journalDb()->setSelectiveSyncList(SyncJournalDb::SelectiveSyncBlackList, {u"encrypted/"_s, u"manual/"_s});
        folder->journalDb()->setSelectiveSyncList(SyncJournalDb::SelectiveSyncE2eFoldersToRemoveFromBlacklist, {u"encrypted/"_s});

        E2eeFolderManager manager;
        QSignalSpy scheduleSpy(_folderMan, &FolderMan::scheduleQueueChanged);

        QVERIFY(!accountState->account()->e2e()->isInitialized());
        Q_EMIT accountState->account()->e2e()->initializationFinished();

        auto ok = false;
        QCOMPARE(folder->journalDb()->getSelectiveSyncList(SyncJournalDb::SelectiveSyncBlackList, &ok), (QStringList{u"encrypted/"_s, u"manual/"_s}));
        QVERIFY(ok);
        QCOMPARE(folder->journalDb()->getSelectiveSyncList(SyncJournalDb::SelectiveSyncE2eFoldersToRemoveFromBlacklist, &ok), QStringList{u"encrypted/"_s});
        QVERIFY(ok);
        QCOMPARE(scheduleSpy.size(), 0);
    }

    void isolatesAccountsWhenRestoringE2eeFolders()
    {
        const auto aliceState = registerAccount(u"https://cloud.example.com"_s, u"alice"_s);
        const auto bobState = registerAccount(u"https://cloud.example.com"_s, u"bob"_s);
        const auto aliceFolder = addSyncFolder(aliceState, u"alice-root"_s);
        const auto bobFolder = addSyncFolder(bobState, u"bob-root"_s);
        QVERIFY(aliceFolder);
        QVERIFY(bobFolder);

        aliceFolder->journalDb()->setSelectiveSyncList(SyncJournalDb::SelectiveSyncBlackList, {u"encrypted/"_s});
        aliceFolder->journalDb()->setSelectiveSyncList(SyncJournalDb::SelectiveSyncE2eFoldersToRemoveFromBlacklist, {u"encrypted/"_s});
        bobFolder->journalDb()->setSelectiveSyncList(SyncJournalDb::SelectiveSyncBlackList, {u"encrypted/"_s});
        bobFolder->journalDb()->setSelectiveSyncList(SyncJournalDb::SelectiveSyncE2eFoldersToRemoveFromBlacklist, {u"encrypted/"_s});

        E2eeFolderManager manager;

        markE2eeInitialized(aliceState->account());
        Q_EMIT aliceState->account()->e2e()->initializationFinished();

        auto ok = false;
        QVERIFY(aliceFolder->journalDb()->getSelectiveSyncList(SyncJournalDb::SelectiveSyncBlackList, &ok).isEmpty());
        QVERIFY(ok);
        QVERIFY(aliceFolder->journalDb()->getSelectiveSyncList(SyncJournalDb::SelectiveSyncE2eFoldersToRemoveFromBlacklist, &ok).isEmpty());
        QVERIFY(ok);

        QCOMPARE(bobFolder->journalDb()->getSelectiveSyncList(SyncJournalDb::SelectiveSyncBlackList, &ok), QStringList{u"encrypted/"_s});
        QVERIFY(ok);
        QCOMPARE(bobFolder->journalDb()->getSelectiveSyncList(SyncJournalDb::SelectiveSyncE2eFoldersToRemoveFromBlacklist, &ok), QStringList{u"encrypted/"_s});
        QVERIFY(ok);
    }

    void handlesAccountAddedAfterConstruction()
    {
        E2eeFolderManager manager;

        const auto accountState = registerAccount(u"https://cloud.example.com"_s, u"alice"_s);
        const auto folder = addSyncFolder(accountState, u"alice-root"_s);
        QVERIFY(folder);

        folder->journalDb()->setSelectiveSyncList(SyncJournalDb::SelectiveSyncBlackList, {u"encrypted/"_s});
        folder->journalDb()->setSelectiveSyncList(SyncJournalDb::SelectiveSyncE2eFoldersToRemoveFromBlacklist, {u"encrypted/"_s});

        markE2eeInitialized(accountState->account());
        Q_EMIT accountState->account()->e2e()->initializationFinished();

        auto ok = false;
        QVERIFY(folder->journalDb()->getSelectiveSyncList(SyncJournalDb::SelectiveSyncBlackList, &ok).isEmpty());
        QVERIFY(ok);
        QVERIFY(folder->journalDb()->getSelectiveSyncList(SyncJournalDb::SelectiveSyncE2eFoldersToRemoveFromBlacklist, &ok).isEmpty());
        QVERIFY(ok);
    }

    void disconnectsRemovedAccountSignals()
    {
        const auto accountState = registerAccount(u"https://cloud.example.com"_s, u"alice"_s);
        const auto account = accountState->account();

        E2eeFolderManager manager;
        AccountManager::instance()->removeAccountState(accountState);
        _addedAccounts.removeAll(accountState);

        markE2eeInitialized(account);
        Q_EMIT account->e2e()->initializationFinished();
    }

    void restoresAlreadyInitializedAccountAtConstructionAndOnFolderSetup()
    {
        const auto accountState = registerAccount(u"https://cloud.example.com"_s, u"alice"_s);
        const auto firstFolder = addSyncFolder(accountState, u"alice-root"_s);
        QVERIFY(firstFolder);

        firstFolder->journalDb()->setSelectiveSyncList(SyncJournalDb::SelectiveSyncBlackList, {u"encrypted/"_s});
        firstFolder->journalDb()->setSelectiveSyncList(SyncJournalDb::SelectiveSyncE2eFoldersToRemoveFromBlacklist, {u"encrypted/"_s});
        markE2eeInitialized(accountState->account());

        {
            E2eeFolderManager manager;
            auto ok = false;
            QVERIFY(firstFolder->journalDb()->getSelectiveSyncList(SyncJournalDb::SelectiveSyncBlackList, &ok).isEmpty());
            QVERIFY(ok);
        }

        // Re-seed the persisted journal, unload folders, and verify setupFolders() -> folderListChanged
        // restores tracked E2EE folders when E2eeFolderManager is constructed before setupFolders().
        firstFolder->journalDb()->setSelectiveSyncList(SyncJournalDb::SelectiveSyncBlackList, {u"encrypted2/"_s});
        firstFolder->journalDb()->setSelectiveSyncList(SyncJournalDb::SelectiveSyncE2eFoldersToRemoveFromBlacklist, {u"encrypted2/"_s});
        _folderMan->unloadAndDeleteAllFolders();
        QVERIFY(_folderMan->map().isEmpty());

        E2eeFolderManager managerBeforeSetupFolders;
        QVERIFY(_folderMan->setupFolders() >= 1);
        const auto reloadedFolder = _folderMan->folder(u"alice-root"_s);
        QVERIFY(reloadedFolder);

        auto ok = false;
        QVERIFY(reloadedFolder->journalDb()->getSelectiveSyncList(SyncJournalDb::SelectiveSyncBlackList, &ok).isEmpty());
        QVERIFY(ok);
        QVERIFY(reloadedFolder->journalDb()->getSelectiveSyncList(SyncJournalDb::SelectiveSyncE2eFoldersToRemoveFromBlacklist, &ok).isEmpty());
        QVERIFY(ok);
    }

    void clearsStaleRestorationListWhenEntriesAlreadyRemovedFromBlacklist()
    {
        const auto accountState = registerAccount(u"https://cloud.example.com"_s, u"alice"_s);
        const auto folder = addSyncFolder(accountState, u"alice-root"_s);
        QVERIFY(folder);

        folder->journalDb()->setSelectiveSyncList(SyncJournalDb::SelectiveSyncBlackList, {u"manual/"_s});
        folder->journalDb()->setSelectiveSyncList(SyncJournalDb::SelectiveSyncE2eFoldersToRemoveFromBlacklist, {u"encrypted/"_s});

        E2eeFolderManager manager;

        markE2eeInitialized(accountState->account());
        Q_EMIT accountState->account()->e2e()->initializationFinished();

        auto ok = false;
        QCOMPARE(folder->journalDb()->getSelectiveSyncList(SyncJournalDb::SelectiveSyncBlackList, &ok), QStringList{u"manual/"_s});
        QVERIFY(ok);
        QVERIFY(folder->journalDb()->getSelectiveSyncList(SyncJournalDb::SelectiveSyncE2eFoldersToRemoveFromBlacklist, &ok).isEmpty());
        QVERIFY(ok);
    }

    void schedulesConnectedFolderWithoutBlacklistedEntriesToSyncDeferredFolders()
    {
        const auto connectedState = registerAccount(u"https://cloud.example.com"_s, u"alice"_s, true);
        const auto connectedFolder = addSyncFolder(connectedState, u"alice-root"_s);
        QVERIFY(connectedFolder);

        const auto disconnectedState = registerAccount(u"https://cloud.example.com"_s, u"bob"_s, false);
        const auto disconnectedFolder = addSyncFolder(disconnectedState, u"bob-root"_s);
        QVERIFY(disconnectedFolder);
        QVERIFY(!disconnectedState->isConnected());

        E2eeFolderManager manager;
        QSignalSpy scheduleSpy(_folderMan, &FolderMan::scheduleQueueChanged);

        markE2eeInitialized(disconnectedState->account());
        Q_EMIT disconnectedState->account()->e2e()->initializationFinished();
        QCOMPARE(scheduleSpy.size(), 0);

        markE2eeInitialized(connectedState->account());
        Q_EMIT connectedState->account()->e2e()->initializationFinished();
        QCOMPARE(scheduleSpy.size(), 1);
    }

    void defersBlacklistUpdateUntilRunningSyncTerminates()
    {
        FakeQNAM *qnam = nullptr;
        const auto accountState = registerAccount(u"http://localhost/owncloud"_s, u"admin"_s, true, &qnam);
        QVERIFY(qnam);

        auto hangingPropfind = QPointer<FakeHangingReply>{};
        qnam->setOverride([&](QNetworkAccessManager::Operation op, const QNetworkRequest &req, QIODevice *) -> QNetworkReply * {
            if (req.attribute(QNetworkRequest::CustomVerbAttribute).toByteArray() == "PROPFIND") {
                auto noTimeoutReq = req;
                noTimeoutReq.setTransferTimeout(0);
                auto *reply = new FakeHangingReply(op, noTimeoutReq, qnam);
                hangingPropfind = reply;
                return reply;
            }
            return new FakeErrorReply(op, req, qnam, 404);
        });

        const auto folder = addSyncFolder(accountState, u"admin-root"_s);
        QVERIFY(folder);
        folder->journalDb()->setSelectiveSyncList(SyncJournalDb::SelectiveSyncBlackList, {u"encrypted/"_s, u"manual/"_s});
        folder->journalDb()->setSelectiveSyncList(SyncJournalDb::SelectiveSyncE2eFoldersToRemoveFromBlacklist, {u"encrypted/"_s});

        E2eeFolderManager manager;

        folder->startSync();
        QTRY_VERIFY(hangingPropfind);
        QVERIFY(folder->isSyncRunning());

        // Simulate a concurrent blacklist addition before syncFinished arrives so we verify
        // restoreFolder re-reads fresh selective sync state instead of overwriting with a stale snapshot.
        folder->journalDb()->setSelectiveSyncList(SyncJournalDb::SelectiveSyncBlackList, {u"encrypted/"_s, u"manual/"_s, u"added_during_sync/"_s});

        QSignalSpy syncFinishedSpy(folder, &Folder::syncFinished);
        markE2eeInitialized(accountState->account());
        Q_EMIT accountState->account()->e2e()->initializationFinished();

        QTRY_COMPARE(syncFinishedSpy.size(), 1);
        QVERIFY(!folder->isSyncRunning());

        auto ok = false;
        const auto blacklist = folder->journalDb()->getSelectiveSyncList(SyncJournalDb::SelectiveSyncBlackList, &ok);
        QVERIFY(ok);
        QCOMPARE(blacklist, (QStringList{u"manual/"_s, u"added_during_sync/"_s}));
        QVERIFY(folder->journalDb()->getSelectiveSyncList(SyncJournalDb::SelectiveSyncE2eFoldersToRemoveFromBlacklist, &ok).isEmpty());
        QVERIFY(ok);
    }

    void destroyingFolderWhileAwaitingSyncFinishDoesNotCrash()
    {
        FakeQNAM *qnam = nullptr;
        const auto accountState = registerAccount(u"http://localhost/owncloud"_s, u"admin"_s, true, &qnam);
        QVERIFY(qnam);

        auto hangingPropfind = QPointer<FakeHangingReply>{};
        qnam->setOverride([&](QNetworkAccessManager::Operation op, const QNetworkRequest &req, QIODevice *) -> QNetworkReply * {
            if (req.attribute(QNetworkRequest::CustomVerbAttribute).toByteArray() == "PROPFIND") {
                auto noTimeoutReq = req;
                noTimeoutReq.setTransferTimeout(0);
                auto *reply = new FakeHangingReply(op, noTimeoutReq, qnam);
                hangingPropfind = reply;
                return reply;
            }
            return new FakeErrorReply(op, req, qnam, 404);
        });

        const auto folder = addSyncFolder(accountState, u"admin-root"_s);
        QVERIFY(folder);
        folder->journalDb()->setSelectiveSyncList(SyncJournalDb::SelectiveSyncBlackList, {u"encrypted/"_s});
        folder->journalDb()->setSelectiveSyncList(SyncJournalDb::SelectiveSyncE2eFoldersToRemoveFromBlacklist, {u"encrypted/"_s});

        E2eeFolderManager manager;

        folder->startSync();
        QTRY_VERIFY(hangingPropfind);
        QVERIFY(folder->isSyncRunning());

        markE2eeInitialized(accountState->account());
        Q_EMIT accountState->account()->e2e()->initializationFinished();

        _folderMan->unloadAndDeleteAllFolders();
        QCoreApplication::processEvents();
        QVERIFY(_folderMan->map().isEmpty());
    }
};

QTEST_MAIN(TestE2eeFolderManager)
#include "teste2eefoldermanager.moc"
