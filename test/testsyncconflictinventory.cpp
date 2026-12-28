/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "account.h"
#include "accountstate.h"
#include "activity/activitylistmodel.h"
#include "activity/syncconflicttracker.h"
#include "configfile.h"
#include "folderman.h"
#include "syncenginetestutils.h"
#include "testhelper.h"
#include "tray/usermodel.h"

#include <QFile>
#include <QScopeGuard>
#include <QSignalSpy>
#include <QTemporaryDir>
#include <QTest>

using namespace Qt::StringLiterals;

class TestSyncConflictInventory : public QObject
{
    Q_OBJECT

    static constexpr auto serviceUnavailable = 503;
    QTemporaryDir configDir;
    QTemporaryDir folderDir;
    OCC::AccountStatePtr state;
    FakeQNAM *network = nullptr;
    OCC::Folder *folder = nullptr;

    static void sync(OCC::Folder *target)
    {
        auto finished = QSignalSpy(target, &OCC::Folder::syncFinished);
        target->prepareToSync();
        target->startSync();
        QVERIFY(QTest::qWaitFor([&finished] {
            return finished.size() == 1;
        }));
    }

    static void createFile(const QString &path)
    {
        auto file = QFile(path);
        QVERIFY(file.open(QIODevice::WriteOnly));
        const auto content = "content"_ba;
        QCOMPARE(file.write(content), content.size());
    }

    void verifyConflictCount(int expected) const
    {
        const auto &report = state->account()->syncConflictReport();
        QVERIFY(report);
        QCOMPARE(report->value(u"count"_s).toInt(), expected);
    }

    OCC::Folder *setupTwoFolders(const QTemporaryDir &secondDir)
    {
        const auto manager = OCC::FolderMan::instance();
        manager->removeFolder(folder);
        const auto addFolder = [this, manager](const QTemporaryDir &directory, const QString &remoteName) {
            network->currentRemoteState().mkdir(remoteName);
            auto definition = folderDefinition(directory.path());
            definition.targetPath = u"/"_s + remoteName;
            return manager->addFolder(state.data(), definition);
        };
        folder = addFolder(folderDir, u"First"_s);
        return addFolder(secondDir, u"Second"_s);
    }

    void addErrorsOnCompletion(OCC::ActivityListModel &activities, const QList<OCC::SyncFileItem::Status> &statuses)
    {
        connect(folder, &OCC::Folder::progressInfo, &activities, [this, &activities, statuses](const OCC::ProgressInfo &progress) {
            if (progress.status() != OCC::ProgressInfo::Done) {
                return;
            }
            QVERIFY(!state->account()->syncConflictReport());
            auto timestamp = qint64{1};
            for (const auto status : statuses) {
                auto activity = OCC::Activity{};
                activity._type = OCC::Activity::SyncFileItemType;
                activity._folder = folder->alias();
                activity._file = QString::number(timestamp);
                activity._id = timestamp;
                activity._dateTime = QDateTime::fromMSecsSinceEpoch(timestamp++);
                activity._syncFileItemStatus = status;
                activities.addErrorToActivityList(activity, OCC::ActivityListModel::ErrorType::SyncError);
            }
        });
    }

private Q_SLOTS:
    void initTestCase()
    {
        QStandardPaths::setTestModeEnabled(true);
        QVERIFY(configDir.isValid());
        OCC::ConfigFile::setConfDir(configDir.path());
        OCC::FolderMan::instance()->setSyncEnabled(false);
    }

    void init()
    {
        QVERIFY(folderDir.isValid());
        auto account = OCC::Account::create();
        account->setUrl(QUrl(u"http://localhost/owncloud"_s));
        network = new FakeQNAM({});
        account->setCredentials(new FakeCredentials{network});
        state.reset(new OCC::AccountState(account));
        auto definition = folderDefinition(folderDir.path());
        definition.targetPath = u"/"_s;
        folder = OCC::FolderMan::instance()->addFolder(state.data(), definition);
        QVERIFY(folder);
    }

    void cleanup()
    {
        if (folder) {
            OCC::FolderMan::instance()->removeFolder(folder);
            folder = nullptr;
        }
        state.reset();
    }

    void testConflictInventoryFromActivities_data()
    {
        using Status = OCC::SyncFileItem::Status;
        QTest::addColumn<QList<Status>>("statuses");
        QTest::addColumn<bool>("success");
        QTest::addColumn<int>("expectedCount");
        QTest::newRow("ordinary conflict") << QList<Status>{Status::Conflict} << false << 1;
        QTest::newRow("case clash") << QList<Status>{Status::FileNameClash} << false << 1;
        QTest::newRow("invalid filename") << QList<Status>{Status::FileNameInvalid} << false << 1;
        QTest::newRow("successful run with case clash") << QList<Status>{Status::FileNameClash} << true << 1;
        QTest::newRow("successful run with invalid filename") << QList<Status>{Status::FileNameInvalid} << true << 1;
        QTest::newRow("mixed errors") << QList<Status>{Status::NormalError, Status::FileNameClash, Status::FileNameInvalid, Status::Conflict} << false << 3;
        QTest::newRow("resolved") << QList<Status>{} << true << 0;
    }

    void testConflictInventoryFromActivities()
    {
        QFETCH(QList<OCC::SyncFileItem::Status>, statuses);
        QFETCH(const bool, success);
        QFETCH(const int, expectedCount);
        auto activities = OCC::ActivityListModel{state.data()};
        const auto tracker = OCC::SyncConflictTracker{*state, activities};
        const auto account = state->account();
        if (!success) {
            network->currentRemoteState().insert(u"unavailable.txt"_s);
            network->setOverride([this](auto operation, const auto &request, QIODevice *) -> QNetworkReply * {
                if (operation == QNetworkAccessManager::GetOperation) {
                    return new FakeErrorReply{operation, request, network, serviceUnavailable};
                }
                return nullptr;
            });
        }
        addErrorsOnCompletion(activities, statuses);
        auto finished = QSignalSpy(&folder->syncEngine(), &OCC::SyncEngine::finished);
        sync(folder);
        QCOMPARE(finished.size(), 1);
        QCOMPARE(finished.first().first().toBool(), success);
        QVERIFY(account->syncConflictReport());
        auto expected = QVariantMap{};
        if (expectedCount > 0) {
            const auto oldest = statuses.first() == OCC::SyncFileItem::NormalError ? 2 : 1;
            expected = {{u"count"_s, expectedCount}, {u"oldest"_s, oldest}};
        }
        QCOMPARE(*account->syncConflictReport(), expected);
    }

    void testServerForbiddenName()
    {
        auto user = OCC::User{state};
        const auto account = state->account();
        const auto filename = u"blocked.txt"_s;
        account->setCapabilities({{u"files"_s, QVariantMap{{u"forbidden_filenames"_s, QVariantList{filename}}}}});

        const auto path = folderDir.filePath(filename);
        const auto cleanupFile = qScopeGuard([&path] {
            QFile::remove(path);
        });
        createFile(path);

        sync(folder);
        const auto errors = user.getActivityModel()->errorsList();
        QCOMPARE(errors.size(), 1);
        QCOMPARE(errors.first()._syncFileItemStatus, OCC::SyncFileItem::FileNameInvalidOnServer);
        verifyConflictCount(1);
    }

    void testResolvingOneFolderPreservesMatchingConflictInAnother()
    {
        auto secondDir = QTemporaryDir{};
        QVERIFY(secondDir.isValid());
        const auto secondFolder = setupTwoFolders(secondDir);
        QVERIFY(folder);
        QVERIFY(secondFolder);
        const auto cleanupFolder = qScopeGuard([secondFolder] {
            OCC::FolderMan::instance()->removeFolder(secondFolder);
        });

        auto user = OCC::User{state};
        const auto account = state->account();
        const auto filename = u"blocked.txt"_s;
        account->setCapabilities({{u"files"_s, QVariantMap{{u"forbidden_filenames"_s, QVariantList{filename}}}}});
        const auto firstPath = folderDir.filePath(filename);
        const auto cleanupFile = qScopeGuard([&firstPath] {
            QFile::remove(firstPath);
        });
        createFile(firstPath);
        createFile(secondDir.filePath(filename));

        sync(folder);
        sync(secondFolder);
        verifyConflictCount(2);

        QVERIFY(QFile::remove(firstPath));
        sync(folder);
        const auto remaining = user.getActivityModel()->errorsList();
        QCOMPARE(remaining.size(), 1);
        QCOMPARE(remaining.first()._folder, secondFolder->alias());
        verifyConflictCount(1);
    }

    void testRemovedFolderDoesNotBlockRecovery()
    {
        auto secondDir = QTemporaryDir{};
        QVERIFY(secondDir.isValid());
        const auto secondFolder = setupTwoFolders(secondDir);
        QVERIFY(folder);
        QVERIFY(secondFolder);
        auto user = OCC::User{state};
        const auto account = state->account();
        const auto filename = u"blocked.txt"_s;
        account->setCapabilities({{u"files"_s, QVariantMap{{u"forbidden_filenames"_s, QVariantList{filename}}}}});
        createFile(secondDir.filePath(filename));
        sync(folder);
        sync(secondFolder);
        verifyConflictCount(1);

        OCC::FolderMan::instance()->removeFolder(secondFolder);
        folder->slotNextSyncFullLocalDiscovery();
        sync(folder);
        QCOMPARE(folder->syncResult().status(), OCC::SyncResult::Success);
        QVERIFY(user.getActivityModel()->errorsList().isEmpty());
        QVERIFY(account->serverErrorsResolvedAt() > 0);
    }

    void testRemovalPreservesOtherSyncErrors()
    {
        auto secondDir = QTemporaryDir{};
        QVERIFY(secondDir.isValid());
        const auto secondFolder = setupTwoFolders(secondDir);
        QVERIFY(folder);
        QVERIFY(secondFolder);
        auto user = OCC::User{state};
        const auto model = user.getActivityModel();
        auto error = OCC::Activity{};
        error._type = OCC::Activity::SyncResultType;
        error._syncResultStatus = OCC::SyncResult::Error;
        for (const auto &alias : {QString{}, folder->alias(), secondFolder->alias()}) {
            error._folder = alias;
            model->addErrorToActivityList(error, OCC::ActivityListModel::ErrorType::SyncError);
        }
        OCC::FolderMan::instance()->removeFolder(secondFolder);
        const auto remaining = model->errorsList();
        QCOMPARE(remaining.size(), 2);
        QCOMPARE(remaining.first()._folder, folder->alias());
        QVERIFY(remaining.last()._folder.isEmpty());
    }

    void testFailedSyncAndRecovery()
    {
        auto user = OCC::User{state};
        const auto primary = state->account();
        network->setOverride([this](auto operation, const auto &request, QIODevice *) {
            return new FakeErrorReply{operation, request, network, serviceUnavailable};
        });
        sync(folder);
        QCOMPARE(folder->syncResult().status(), OCC::SyncResult::Error);
        QVERIFY(!primary->syncConflictReport());
        QCOMPARE(primary->serverErrorsResolvedAt(), 0);

        network->setOverride({});
        sync(folder);
        QCOMPARE(folder->syncResult().status(), OCC::SyncResult::Success);
        QVERIFY(primary->syncConflictReport());
        QVERIFY(primary->syncConflictReport()->isEmpty());
        QVERIFY(primary->serverErrorsResolvedAt() > 0);
    }

    void testUnrelatedConflictDuringSingleItemSync()
    {
        auto user = OCC::User{state};
        const auto account = state->account();
        sync(folder);
        QVERIFY(account->syncConflictReport());

        auto activity = OCC::Activity{};
        activity._id = 0;
        activity._type = OCC::Activity::SyncFileItemType;
        activity._folder = folder->alias();
        activity._dateTime = QDateTime::currentDateTimeUtc();
        activity._syncFileItemStatus = OCC::SyncFileItem::FileNameInvalid;
        for (const auto &file : {u"item.txt"_s, u"other.txt"_s}) {
            ++activity._id;
            activity._file = file;
            user.getActivityModel()->addErrorToActivityList(activity, OCC::ActivityListModel::ErrorType::SyncError);
        }
        QCOMPARE(user.getActivityModel()->errorsList().size(), 2);

        folder->syncEngine().setSingleItemDiscoveryOptions({u"/"_s, u"item.txt"_s, {}});
        sync(folder);
        QCOMPARE(folder->syncResult().status(), OCC::SyncResult::Success);
        QVERIFY(account->syncConflictReport());
        QCOMPARE(account->syncConflictReport()->value(u"count"_s).toInt(), 1);
        QCOMPARE(user.getActivityModel()->errorsList().first()._file, u"other.txt"_s);
    }

    void testPartialSyncPreservesFullDiscovery()
    {
        auto activities = OCC::ActivityListModel{state.data()};
        const auto tracker = OCC::SyncConflictTracker{*state, activities};
        const auto account = state->account();
        sync(folder);
        const auto recovered = account->serverErrorsResolvedAt();
        QVERIFY(recovered > 0);

        const auto manager = OCC::FolderMan::instance();
        auto second = QTemporaryDir{};
        QVERIFY(second.isValid());
        auto definition = folderDefinition(second.path());
        definition.targetPath = u"/"_s;
        const auto added = manager->addFolder(state.data(), definition);
        QVERIFY(added);
        const auto cleanupFolder = qScopeGuard([manager, added] {
            manager->removeFolder(added);
        });
        QCOMPARE(account->serverErrorsResolvedAt(), 0);

        folder->syncEngine().setSingleItemDiscoveryOptions({u"/"_s, u"item.txt"_s, {}});
        sync(folder);
        QCOMPARE(folder->syncResult().status(), OCC::SyncResult::Success);
        QCOMPARE(account->serverErrorsResolvedAt(), 0);

        sync(added);
        QCOMPARE(added->syncResult().status(), OCC::SyncResult::Success);
        QCOMPARE(account->serverErrorsResolvedAt(), recovered);
    }

    void testFolderMembershipChanges_data()
    {
        QTest::addColumn<bool>("sameAccount");
        QTest::newRow("same account") << true;
        QTest::newRow("other account") << false;
    }

    void testFolderMembershipChanges()
    {
        QFETCH(const bool, sameAccount);
        auto activities = OCC::ActivityListModel{state.data()};
        const auto tracker = OCC::SyncConflictTracker{*state, activities};
        const auto primary = state->account();
        sync(folder);
        const auto recovered = primary->serverErrorsResolvedAt();
        QVERIFY(recovered > 0);

        auto second = QTemporaryDir{};
        QVERIFY(second.isValid());
        auto account = OCC::Account::create();
        account->setUrl(QUrl(u"http://example.de"_s));
        account->setCredentials(new FakeCredentials{new FakeQNAM({})});
        const auto other = OCC::AccountStatePtr(new OCC::AccountState(account));
        const auto manager = OCC::FolderMan::instance();
        const auto added = manager->addFolder(sameAccount ? state.data() : other.data(), folderDefinition(second.path()));
        QVERIFY(added);
        const auto inventoryKnown = primary->syncConflictReport().has_value();
        const auto resolvedAt = primary->serverErrorsResolvedAt();
        manager->removeFolder(added);

        QCOMPARE(inventoryKnown, !sameAccount);
        QCOMPARE(resolvedAt, sameAccount ? 0 : recovered);
        QVERIFY(primary->syncConflictReport());
        QCOMPARE(primary->serverErrorsResolvedAt(), recovered);
    }
};

QTEST_MAIN(TestSyncConflictInventory)
#include "testsyncconflictinventory.moc"
