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
#include "testhelper.h"
#include "tray/usermodel.h"

#include <QApplication>
#include <QStandardPaths>
#include <QTemporaryDir>
#include <QTest>

#include <algorithm>
#include <optional>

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

    // A local item kept because its folder was removed on the server never syncs, so unlike
    // other ignored items it must show up in the Not-synced list with the reason.
    void keptItemInsideRemotelyDeletedFolderIsListedAsNotSynced()
    {
        auto user = UserModel::instance()->findUserForAccount(_accountState);
        QVERIFY(user);
        QTemporaryDir folderDir;
        QVERIFY(folderDir.isValid());
        const auto folder = FolderMan::instance()->addFolder(_accountState, folderDefinition(folderDir.path()));
        QVERIFY(folder);

        const auto makeIgnoredItem = [](const QString &file, const QString &errorString) {
            auto item = SyncFileItemPtr::create();
            item->_file = file;
            item->_originalFile = file;
            item->_instruction = CSYNC_INSTRUCTION_IGNORE;
            item->_status = SyncFileItem::FileIgnored;
            item->_errorString = errorString;
            return item;
        };
        const auto findListed = [user](const QString &file) {
            const auto &activities = user->getActivityModel()->activityList();
            const auto it = std::ranges::find_if(activities, [&file](const Activity &activity) {
                return activity._type == Activity::SyncFileItemType && activity._file == file;
            });
            return it == activities.cend() ? std::optional<Activity>{} : std::optional<Activity>{*it};
        };

        const auto keptReason = u"The folder of this item was removed from the server. The local copy is kept and not synchronized."_s;
        const auto keptItem = makeIgnoredItem(u"Projects/notes.txt"_s, keptReason);
        keptItem->_isKeptInsideRemotelyDeletedFolder = true;
        user->processCompletedSyncItem(folder, keptItem);

        const auto excludedItem = makeIgnoredItem(u"Projects/.git"_s, u"File/Folder is ignored because it's hidden."_s);
        user->processCompletedSyncItem(folder, excludedItem);

        const auto listedKeptItem = findListed(keptItem->_file);
        QVERIFY(listedKeptItem);
        QCOMPARE(listedKeptItem->_subject, keptReason);
        QCOMPARE(listedKeptItem->_syncFileItemStatus, SyncFileItem::FileIgnored);
        QVERIFY(!findListed(excludedItem->_file));

        FolderMan::instance()->removeFolder(folder);
    }
};

QTEST_MAIN(TestUserModel)
#include "testusermodel.moc"
