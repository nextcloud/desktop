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

#include <QApplication>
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

#ifdef BUILD_FILE_PROVIDER_MODULE
    void fileProviderExclusionIsKeyedByItem()
    {
        const auto account = _accountState->account();
        const auto domainIdentifier = u"test-file-provider-domain"_s;
        account->setFileProviderDomainIdentifier(domainIdentifier);

        auto user = UserModel::instance()->findUserForAccount(_accountState);
        QVERIFY(user);
        auto activityModel = user->getActivityModel();
        const auto reason = u"Symbolic links cannot be synchronized and stay on this Mac."_s;
        const auto fileName = u"tool"_s;
        const auto firstItem = u"__fp/fs/fileID(100)"_s;
        const auto secondItem = u"__fp/fs/fileID(101)"_s;
        const auto previousCount = activityModel->errorsList().size();

        user->slotFileProviderItemExcludedFromSync(u"unknown-domain"_s, u"/Scripts/tool"_s, fileName, reason, firstItem);
        QCOMPARE(activityModel->errorsList().size(), previousCount);
        user->slotFileProviderItemExcludedFromSync(domainIdentifier, u"/Scripts/tool"_s, fileName, reason, firstItem);
        user->slotFileProviderItemExcludedFromSync(domainIdentifier, u"/Scripts/tool"_s, fileName, reason, firstItem);
        QCOMPARE(activityModel->errorsList().size(), previousCount + 1);
        user->slotFileProviderItemExcludedFromSync(domainIdentifier, u"/Other/tool"_s, fileName, reason, secondItem);
        const auto initialErrors = activityModel->errorsList();
        QCOMPARE(initialErrors.size(), previousCount + 2);
        QVERIFY(initialErrors.at(0)._subject.contains(u"Other/tool"_s));
        QVERIFY(initialErrors.at(1)._subject.contains(u"Scripts/tool"_s));

        user->slotFileProviderItemExcludedFromSync(domainIdentifier, u"/Moved/tool"_s, fileName, reason, firstItem);
        const auto errors = activityModel->errorsList();
        QCOMPARE(errors.size(), previousCount + 2);
        QCOMPARE(errors.at(0)._message, reason);
        QCOMPARE(errors.at(0)._id, initialErrors.at(1)._id);
        QVERIFY(errors.at(0)._subject.contains(u"Moved/tool"_s));
        QVERIFY(errors.at(1)._subject.contains(u"Other/tool"_s));
        QCOMPARE(errors.at(0)._syncFileItemStatus, SyncFileItem::FileIgnored);
        const auto modelIndex = UserModel::instance()->index(0);
        QVERIFY(UserModel::instance()->data(modelIndex, UserModel::AccountAlertRole).toMap().isEmpty());

        activityModel->removeActivityFromActivityList(errors.at(0));
        activityModel->removeActivityFromActivityList(errors.at(1));
        account->setFileProviderDomainIdentifier({});
    }
#endif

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
};

QTEST_MAIN(TestUserModel)
#include "testusermodel.moc"
