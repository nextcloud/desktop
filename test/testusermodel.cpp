/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "account.h"
#include "accountmanager.h"
#include "activitylistmodeltestutils.h"
#include "configfile.h"
#include "foldermantestutils.h"
#include "logger.h"
#include "syncenginetestutils.h"
#include "systray.h"
#include "tray/usermodel.h"

#include <QApplication>
#include <QScopeGuard>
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

    void mutedChatStaysInActivityWithoutReplay_data()
    {
        QTest::addColumn<QString>("messageId");
        QTest::newRow("plain notification") << QString();
        QTest::newRow("replyable notification") << u"42"_s;
    }

    void mutedChatStaysInActivityWithoutReplay()
    {
        QFETCH(const QString, messageId);
        ConfigFile config;
        const auto previousOptional = config.optionalServerNotifications();
        const auto previousChat = config.showChatNotifications();
        const auto restore = qScopeGuard([&] {
            config.setOptionalServerNotifications(previousOptional);
            config.setShowChatNotifications(previousChat);
        });
        config.setOptionalServerNotifications(true);
        config.setShowChatNotifications(false);

        auto account = Account::create();
        account->setUrl(QUrl(u"https://talk.example.invalid"_s));
        account->setCredentials(new FakeCredentials(new FakeQNAM({})));
        auto state = AccountStatePtr(new AccountState(account));
        User user(state);
        auto chat = ActivityListModelTestUtils::exampleNotificationActivity(u"alice"_s, 1);
        chat._objectType = u"chat"_s;
        chat._shouldNotify = true;
        chat._talkNotificationData.messageId = messageId;

        const QSignalSpy popup(Logger::instance(), &Logger::guiLog);
        QVERIFY(popup.isValid());
        user.slotBuildNotificationDisplay({chat});
        QVERIFY(popup.isEmpty());
        const auto &activities = user.getActivityModel()->activityList();
        QCOMPARE(activities.size(), 1);
        QCOMPARE(activities.constFirst()._id, chat._id);

        config.setShowChatNotifications(true);
        // Route any replay through the observable plain notification signal.
        chat._talkNotificationData.messageId.clear();
        user.slotBuildNotificationDisplay({chat});
        QVERIFY(popup.isEmpty());
        QCOMPARE(activities.size(), 1);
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

    void remembersDifferentAccountSelectedAtSameRow()
    {
        const auto model = UserModel::instance();
        const auto row = model->currentUserId();
        const auto user = model->currentUser();
        QVERIFY(user);
        const auto accountId = user->account()->id().toUInt();
        const auto removedAccountId = accountId == 0 ? 1u : 0u;
        ConfigFile config;
        config.setLastSelectedAccount(removedAccountId);
        QCOMPARE(config.lastSelectedAccount(), removedAccountId);

        // Removing the selected row leaves the new occupant at that index not yet selected.
        user->setCurrentUser(false);
        QSignalSpy selectionChanged(model, &UserModel::currentUserChanged);
        model->setCurrentUserId(row);

        QCOMPARE(model->currentUserId(), row);
        QVERIFY(user->isCurrentUser());
        QCOMPARE(config.lastSelectedAccount(), accountId);
        QCOMPARE(selectionChanged.count(), 1);

        model->setCurrentUserId(row);
        QCOMPARE(selectionChanged.count(), 1);
    }

    void serverNotificationCarriesItsOrigin_data()
    {
        QTest::addColumn<QUrl>("link");
        QTest::addColumn<QUrl>("expectedLink");

        const QUrl webLink(u"https://cloud.example.com/index.php/f/42"_s);
        QTest::newRow("web link") << webLink << webLink;
        QTest::newRow("no link") << QUrl() << QUrl();
        QTest::newRow("non-web link") << QUrl(u"nc://open/alice@cloud.example.com/report.pdf"_s) << QUrl();
    }

    void serverNotificationCarriesItsOrigin()
    {
        QFETCH(QUrl, link);
        QFETCH(QUrl, expectedLink);

        static qint64 notificationId = 4200;
        ++notificationId;

        auto user = UserModel::instance()->findUserForAccount(_accountState);
        QVERIFY(user);

        auto notification = Activity{};
        notification._type = Activity::NotificationType;
        notification._id = notificationId;
        notification._app = u"files_sharing"_s;
        notification._objectType = u"remote_share"_s;
        notification._subject = u"bob shared report.pdf with you"_s;
        notification._accName = _accountState->account()->displayName();
        notification._dateTime = QDateTime::currentDateTime();
        notification._link = link;

        QSignalSpy guiLogSpy(Logger::instance(), &Logger::guiLog);
        user->slotBuildNotificationDisplay({notification});

        QCOMPARE(guiLogSpy.count(), 1);
        QCOMPARE(guiLogSpy.first().at(0).toString(), notification._subject);
        const auto context = guiLogSpy.first().at(2).value<GuiNotificationContext>();
        QCOMPARE(context.accountId, _accountState->account()->id());
        QCOMPARE(context.source, u"files_sharing"_s);
        QCOMPARE(context.itemId, QString::number(notificationId));
        QCOMPARE(context.link, expectedLink);
        QVERIFY(context.localPath.isEmpty());
    }

    void serverNotificationNamesItsSender_data()
    {
        QTest::addColumn<QVariantMap>("subjectRichParameters");
        QTest::addColumn<QString>("expectedSenderUserId");

        const auto parameter = [](const QString &type, const QString &id, const QString &server = {}) {
            return QVariant::fromValue(Activity::RichSubjectParameter{type, id, id, {}, {}, server});
        };

        QTest::newRow("user") << QVariantMap{{u"user"_s, parameter(u"user"_s, u"bob"_s)}, {u"file"_s, parameter(u"file"_s, u"42"_s)}} << u"bob"_s;
        QTest::newRow("no parameters") << QVariantMap{} << QString();
        QTest::newRow("guest") << QVariantMap{{u"user"_s, parameter(u"guest"_s, u"carol"_s)}} << QString();
        QTest::newRow("user of another server") << QVariantMap{{u"user"_s, parameter(u"user"_s, u"bob"_s, u"other.example.com"_s)}} << QString();
        QTest::newRow("user under another key") << QVariantMap{{u"actor"_s, parameter(u"user"_s, u"bob"_s)}} << QString();
    }

    void serverNotificationNamesItsSender()
    {
        QFETCH(QVariantMap, subjectRichParameters);
        QFETCH(QString, expectedSenderUserId);

        static qint64 notificationId = 4400;
        ++notificationId;

        auto user = UserModel::instance()->findUserForAccount(_accountState);
        QVERIFY(user);

        auto notification = Activity{};
        notification._type = Activity::NotificationType;
        notification._id = notificationId;
        notification._app = u"comments"_s;
        notification._subject = u"bob commented on report.pdf"_s;
        notification._subjectRichParameters = subjectRichParameters;
        notification._accName = _accountState->account()->displayName();
        notification._dateTime = QDateTime::currentDateTime();

        QSignalSpy guiLogSpy(Logger::instance(), &Logger::guiLog);
        user->slotBuildNotificationDisplay({notification});

        QCOMPARE(guiLogSpy.count(), 1);
        QCOMPARE(guiLogSpy.first().at(2).value<GuiNotificationContext>().senderUserId, expectedSenderUserId);
    }

    void severalServerNotificationsAreGroupedByAccount()
    {
        auto user = UserModel::instance()->findUserForAccount(_accountState);
        QVERIFY(user);

        ActivityList notifications;
        for (const auto id : {qint64{4300}, qint64{4301}}) {
            auto notification = Activity{};
            notification._type = Activity::NotificationType;
            notification._id = id;
            notification._app = u"files_sharing"_s;
            notification._subject = u"bob shared a file with you"_s;
            notification._accName = _accountState->account()->displayName();
            notification._dateTime = QDateTime::currentDateTime();
            notification._link = QUrl(u"https://cloud.example.com/index.php/f/%1"_s.arg(id));
            notifications.append(notification);
        }

        QSignalSpy guiLogSpy(Logger::instance(), &Logger::guiLog);
        user->slotBuildNotificationDisplay(notifications);

        QCOMPARE(guiLogSpy.count(), 1);
        const auto context = guiLogSpy.first().at(2).value<GuiNotificationContext>();
        QCOMPARE(context.accountId, _accountState->account()->id());
        QVERIFY(context.source.isEmpty());
        QVERIFY(context.itemId.isEmpty());
        QVERIFY(context.link.isEmpty());
    }
};

QTEST_MAIN(TestUserModel)
#include "testusermodel.moc"
