/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "account.h"
#include "accountmanager.h"
#include "activitylistmodeltestutils.h"
#include "configfile.h"
#include "foldermantestutils.h"
#include "syncenginetestutils.h"
#include "systray.h"
#include "tray/usermodel.h"

#ifdef BUILD_FILE_PROVIDER_MODULE
#include "gui/macOS/fileprovider.h"
#include "gui/macOS/fileproviderservice.h"
#endif

#include <QApplication>
#include <QSignalSpy>
#include <QStandardPaths>
#include <QTemporaryDir>
#include <QTest>

using namespace OCC;
using namespace Qt::StringLiterals;

class TestUserModel : public QObject
{
    Q_OBJECT

    QTemporaryDir _configDir;
    FolderManTestHelper _folderManHelper;
    AccountState *_accountState = nullptr;

private Q_SLOTS:
    void initTestCase()
    {
        Q_INIT_RESOURCE(resources);
        Q_INIT_RESOURCE(theme);
        QStandardPaths::setTestModeEnabled(true);
        QVERIFY(_configDir.isValid());
        ConfigFile::setConfDir(_configDir.path());
        Systray::instance()->create();
        auto account = Account::create();
        account->setUrl(QUrl(u"https://cloud.example.com"_s));
        account->setDavUser(u"alice"_s);
        account->setCapabilities({{u"activity"_s, QVariantMap{}}});
        const auto network = new FakeQNAM({});
        network->setOverride([network](QNetworkAccessManager::Operation operation, const QNetworkRequest &request, QIODevice *) -> QNetworkReply * {
            return new FakeErrorReply(operation, request, network, 404);
        });
        account->setCredentials(new FakeCredentials(network));
        _accountState = AccountManager::instance()->addAccount(account);
        QVERIFY(_accountState);
        Q_EMIT AccountManager::instance()->accountListInitialized();
        QCOMPARE(UserModel::instance()->rowCount(), 1);
    }

    void cleanupTestCase()
    {
        AccountManager::instance()->removeAccountState(_accountState);
        _accountState = nullptr;
    }

    void ignoredFileItemDoesNotRaiseAccountAlert()
    {
        auto user = UserModel::instance()->findUserForAccount(_accountState);
        QVERIFY(user);
        const auto modelIndex = UserModel::instance()->index(0);
        QVERIFY(UserModel::instance()->data(modelIndex, UserModel::AccountAlertRole).toMap().isEmpty());

        user->getActivityModel()->addSyncFileItemToActivityList(ActivityListModelTestUtils::exampleFileIgnoredActivity(u"alice"_s));
        QVERIFY(!user->getActivityModel()->activityList().isEmpty());
        QVERIFY(UserModel::instance()->data(modelIndex, UserModel::AccountAlertRole).toMap().isEmpty());

        auto softErrorActivity = Activity{};
        softErrorActivity._id = 99;
        softErrorActivity._type = Activity::SyncFileItemType;
        softErrorActivity._syncFileItemStatus = SyncFileItem::SoftError;
        softErrorActivity._dateTime = QDateTime::currentDateTime();
        softErrorActivity._subject = u"Sample soft error"_s;
        softErrorActivity._accName = u"alice"_s;
        softErrorActivity._folder = u"thingy"_s;
        user->getActivityModel()->addSyncFileItemToActivityList(softErrorActivity);

        const auto alert = UserModel::instance()->data(modelIndex, UserModel::AccountAlertRole).toMap();
        QCOMPARE(alert.value(QStringLiteral("title")).toString(), QCoreApplication::translate("OCC::SyncStatusSummary", "Some files could not be synced!"));
    }

#ifdef BUILD_FILE_PROVIDER_MODULE
    void cleanup()
    {
        const auto account = _accountState->account();
        Q_EMIT Mac::FileProvider::instance()->service()->syncStateChanged(account, SyncResult::Success);
        account->setFileProviderDomainIdentifier({});
    }

    void fileProviderFailedItemIsListedOnce()
    {
        const auto model = failedItemModel();
        const auto service = Mac::FileProvider::instance()->service();

        Q_EMIT service->itemSyncFailed(u"other-domain"_s, u"item-a"_s, u"/Folder/a.txt"_s, u"a.txt"_s, reason());
        QVERIFY(failedItemRows(model).isEmpty());

        // Retries report the same failure again.
        Q_EMIT service->itemSyncFailed(failedItemDomain(), u"item-a"_s, u"/Folder/a.txt"_s, u"a.txt"_s, reason());
        Q_EMIT service->itemSyncFailed(failedItemDomain(), u"item-a"_s, u"/Folder/a.txt"_s, u"a.txt"_s, reason());
        const auto rows = failedItemRows(model);
        QCOMPARE(rows.size(), 1);
        QCOMPARE(model->data(rows.first(), ActivityListModel::ActionTextRole).toString(), u"“Folder/a.txt” was not synchronized"_s);
        QCOMPARE(model->data(rows.first(), ActivityListModel::MessageRole).toString(), reason());
        const auto alert = UserModel::instance()->data(UserModel::instance()->index(0), UserModel::AccountAlertRole).toMap();
        QCOMPARE(alert.value(u"title"_s).toString(), QCoreApplication::translate("OCC::SyncStatusSummary", "Some files couldn't be synced!"));
    }

    void fileProviderFailedItemIsReplacedWhenItChanges()
    {
        const auto model = failedItemModel();
        const auto service = Mac::FileProvider::instance()->service();

        Q_EMIT service->itemSyncFailed(failedItemDomain(), u"item-a"_s, u"/Folder/a.txt"_s, u"a.txt"_s, reason());
        Q_EMIT service->itemSyncFailed(failedItemDomain(), u"item-a"_s, u"/Moved/a.txt"_s, u"a.txt"_s, reason());

        const auto rows = failedItemRows(model);
        QCOMPARE(rows.size(), 1);
        QCOMPARE(model->data(rows.first(), ActivityListModel::ActionTextRole).toString(), u"“Moved/a.txt” was not synchronized"_s);
    }

    void fileProviderFailedItemIsRemovedWhenResolved()
    {
        const auto model = failedItemModel();
        const auto service = Mac::FileProvider::instance()->service();
        Q_EMIT service->itemSyncFailed(failedItemDomain(), u"item-a"_s, u"/a.txt"_s, u"a.txt"_s, reason());
        Q_EMIT service->itemSyncFailed(failedItemDomain(), u"item-b"_s, u"/b.txt"_s, u"b.txt"_s, reason());

        Q_EMIT service->itemSyncFailureResolved(u"other-domain"_s, u"item-a"_s);
        QCOMPARE(failedItemRows(model).size(), 2);
        Q_EMIT service->itemSyncFailureResolved(failedItemDomain(), u"item-a"_s);
        const auto rows = failedItemRows(model);
        QCOMPARE(rows.size(), 1);
        QCOMPARE(model->data(rows.first(), ActivityListModel::ActionTextRole).toString(), u"“b.txt” was not synchronized"_s);
    }

    void fileProviderFailedItemClickRevealsItem()
    {
        const auto model = failedItemModel();
        Q_EMIT Mac::FileProvider::instance()->service()->itemSyncFailed(failedItemDomain(), u"item-a"_s, u"/Folder/a.txt"_s, u"a.txt"_s, reason());
        QSignalSpy revealRequests(model, &ActivityListModel::fileProviderRevealItemRequested);

        model->slotTriggerDefaultAction(failedItemRows(model).first().row());

        QCOMPARE(revealRequests.size(), 1);
        QCOMPARE(revealRequests.first().first().toString(), u"item-a"_s);
    }

    void fileProviderFinishedRemovesFailedItems()
    {
        const auto model = failedItemModel();
        const auto service = Mac::FileProvider::instance()->service();
        Q_EMIT service->itemSyncFailed(failedItemDomain(), u"item-a"_s, u"/a.txt"_s, u"a.txt"_s, reason());

        Q_EMIT service->syncStateChanged(_accountState->account(), SyncResult::Error);
        QCOMPARE(failedItemRows(model).size(), 1);
        // Also removes items whose resolution never arrived.
        Q_EMIT service->syncStateChanged(_accountState->account(), SyncResult::Success);
        QVERIFY(failedItemRows(model).isEmpty());
    }

private:
    static QString failedItemDomain()
    {
        return u"failed-item-domain"_s;
    }

    static QString reason()
    {
        return u"The server could not be reached or did not respond in time."_s;
    }

    /// The activity model of the test account, with the account using the File Provider domain the failed items are reported for.
    [[nodiscard]] ActivityListModel *failedItemModel() const
    {
        _accountState->account()->setFileProviderDomainIdentifier(failedItemDomain());
        const auto user = UserModel::instance()->findUserForAccount(_accountState);
        return user ? user->getActivityModel() : nullptr;
    }

    static QModelIndexList failedItemRows(const ActivityListModel *model)
    {
        auto rows = QModelIndexList{};
        for (auto row = 0; row < model->rowCount(); ++row) {
            const auto index = model->index(row);
            if (model->data(index, ActivityListModel::ActionTextRole).toString().endsWith(u"was not synchronized"_s)) {
                rows.append(index);
            }
        }
        return rows;
    }
#endif
};

QTEST_MAIN(TestUserModel)
#include "testusermodel.moc"
