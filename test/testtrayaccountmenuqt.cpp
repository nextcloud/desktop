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
#include "theme.h"
#include "tray/usermodel.h"

#include <QAbstractButton>
#include <QAction>
#include <QApplication>
#include <QFont>
#include <QJsonArray>
#include <QJsonDocument>
#include <QJsonObject>
#include <QMenu>
#include <QMessageBox>
#include <QPalette>
#include <QPointer>
#include <QProxyStyle>
#include <QScopeGuard>
#include <QScreen>
#include <QSignalSpy>
#include <QStandardPaths>
#include <QTemporaryDir>
#include <QTest>
#include <QTimer>

using namespace OCC;
using namespace Qt::StringLiterals;

/// A style whose small icons are twice as large as those of the application style.
class DoubleSmallIconStyle : public QProxyStyle
{
public:
    int pixelMetric(PixelMetric metric, const QStyleOption *option, const QWidget *widget) const override
    {
        const auto size = QProxyStyle::pixelMetric(metric, option, widget);
        return metric == PM_SmallIconSize ? 2 * size : size;
    }
};

class TestTrayAccountMenuQt : public QObject
{
    Q_OBJECT

    QTemporaryDir _configDir;
    FolderManTestHelper _folderManHelper;
    AccountState *_accountState = nullptr;
    int _activityRequestCount = 0;

    bool setConnectionStatus(const ConnectionValidator::Status status)
    {
        return QMetaObject::invokeMethod(_accountState,
                                         "slotConnectionValidatorResult",
                                         Q_ARG(OCC::ConnectionValidator::Status, status),
                                         Q_ARG(QStringList, QStringList{}));
    }

    static QMenu *accountMenu(const QMenu &menu)
    {
        return menu.actions().isEmpty() ? nullptr : menu.actions().first()->menu();
    }

    static QMenu *prepareNotificationMenu(QMenu &menu)
    {
        setupQtTrayContextMenu(&menu, Systray::instance());
        if (!QMetaObject::invokeMethod(&menu, "aboutToShow")) {
            return nullptr;
        }
        return accountMenu(menu);
    }

    static QAction *notificationAction(const QMenu *menu, const QString &subject, const QString &label)
    {
        for (const auto entry : menu->actions()) {
            const auto text = entry->text();
            const auto timestampSeparator = text.lastIndexOf(u" - "_s);
            if (text.left(timestampSeparator) != subject) {
                continue;
            }
            if (!entry->menu()) {
                return label.isEmpty() ? entry : nullptr;
            }
            for (const auto action : entry->menu()->actions()) {
                if (action->text() == label) {
                    return action;
                }
            }
        }
        return nullptr;
    }

    static void confirmAccountRemoval()
    {
        const auto dialog = qobject_cast<QMessageBox *>(QApplication::activeModalWidget());
        QVERIFY(dialog);
        for (const auto button : dialog->buttons()) {
            if (dialog->buttonRole(button) == QMessageBox::YesRole) {
                button->click();
                return;
            }
        }
        dialog->reject();
    }

    AccountState *addAccount(const QString &name)
    {
        const auto account = Account::create();
        account->setUrl(QUrl(u"https://cloud.example.com"_s));
        account->setDavUser(name);
        account->setCapabilities({{u"activity"_s, QVariantMap{}}});
        _activityRequestCount = 0;
        const auto network = new FakeQNAM({});
        network->setOverride([this, network](QNetworkAccessManager::Operation operation, const QNetworkRequest &request, QIODevice *) -> QNetworkReply * {
            if (request.url().path().endsWith(u"/apps/activity/api/v2/activity"_s)) {
                ++_activityRequestCount;
            }
            return new FakeErrorReply(operation, request, network, 404);
        });
        const auto credentials = new FakeCredentials(network);
        credentials->setUserName(name);
        account->setCredentials(credentials);
        return AccountManager::instance()->addAccount(account);
    }

    Activity addShare(ActivityListModel *model, int id, const QDateTime &timestamp = QDateTime::currentDateTime()) const
    {
        auto share = ActivityListModelTestUtils::exampleNotificationActivity(_accountState->account()->displayName(), id);
        share._dateTime = timestamp;
        share._subject = u"Share %1"_s.arg(id);
        share._objectType = u"remote_share"_s;
        auto accept = ActivityLink{};
        accept._label = u"Accept"_s;
        accept._verb = "POST";
        accept._link = u"https://cloud.example.com/ocs/v2.php/apps/files_sharing/api/v1/remote_shares/pending/%1"_s.arg(id);
        share._links.append(accept);
        model->addNotificationToActivityList(share);
        return share;
    }

    enum class NotificationAction {
        Accept,
        Dismiss,
    };
    enum class Refresh {
        Removed,
        Moved,
    };

    static void verifyShareRequest(const QSignalSpy &requests, const Activity &share, const NotificationAction operation)
    {
        QCOMPARE(requests.size(), 1);
        const auto dismiss = operation == NotificationAction::Dismiss;
        const auto dismissUrl = u"https://cloud.example.com/ocs/v2.php/apps/notifications/api/v2/notifications/%1"_s.arg(share._id);
        QCOMPARE(requests.first().at(1).toString(), dismiss ? dismissUrl : share._links.first()._link);
        QCOMPARE(requests.first().at(2).toByteArray(), dismiss ? "DELETE" : "POST");
    }

    ActivityListModel *replaceAccount()
    {
        const auto users = UserModel::instance();
        const auto replacement = addAccount(u"bob"_s);
        if (!replacement || users->rowCount() != 2) {
            return nullptr;
        }
        const auto replacementUser = users->user(1);
        QTimer::singleShot(0, this, &TestTrayAccountMenuQt::confirmAccountRemoval);
        users->removeAccount(0);
        _accountState = replacement;
        if (users->rowCount() != 1 || users->user(0) != replacementUser || !setConnectionStatus(ConnectionValidator::Connected)) {
            return nullptr;
        }
        return replacementUser->getActivityModel();
    }

private Q_SLOTS:
    void initTestCase()
    {
        QApplication::setStyle(u"Fusion"_s);
        QApplication::setLayoutDirection(Qt::LeftToRight);
        QApplication::setEffectEnabled(Qt::UI_AnimateMenu, false);
        QApplication::setEffectEnabled(Qt::UI_FadeMenu, false);
        constexpr auto testFontPixelSize = 12;
        auto font = QApplication::font();
        font.setPixelSize(testFontPixelSize);
        QApplication::setFont(font);

        Q_INIT_RESOURCE(resources);
        Q_INIT_RESOURCE(theme);
        QStandardPaths::setTestModeEnabled(true);
        QVERIFY(_configDir.isValid());
        ConfigFile::setConfDir(_configDir.path());
        Systray::instance()->create();
        _accountState = addAccount(u"alice"_s);
        QVERIFY(_accountState);
        Q_EMIT AccountManager::instance()->accountListInitialized();
        QCOMPARE(UserModel::instance()->rowCount(), 1);
    }

    void init()
    {
        _activityRequestCount = 0;
        QVERIFY(setConnectionStatus(ConnectionValidator::Timeout));
        QVERIFY(!UserModel::instance()->data(UserModel::instance()->index(0), UserModel::IsConnectedRole).toBool());
    }

    void cleanup()
    {
        Systray::instance()->setTrayContextMenuVisible(false);
    }

    void cleanupTestCase()
    {
        AccountManager::instance()->removeAccountState(_accountState);
        _accountState = nullptr;
    }

    void chatNotificationPreferenceFiltersOnlyTheBatchPopup_data()
    {
        QTest::addColumn<bool>("showChat");
        QTest::addColumn<int>("chatCount");
        QTest::addColumn<int>("otherCount");
        QTest::addColumn<QString>("popupSubject");

        QTest::newRow("muted chats") << false << 2 << 0 << QString();
        QTest::newRow("mixed with one ordinary alert") << false << 2 << 1 << u"Ordinary alert 0"_s;
        QTest::newRow("mixed with two ordinary alerts") << false << 1 << 2 << User::tr("%n notification(s)", nullptr, 2);
        QTest::newRow("enabled chat keeps full summary") << true << 2 << 1 << User::tr("%n notification(s)", nullptr, 3);
    }

    void chatNotificationPreferenceFiltersOnlyTheBatchPopup()
    {
        QFETCH(bool, showChat);
        QFETCH(int, chatCount);
        QFETCH(int, otherCount);
        QFETCH(QString, popupSubject);

        ConfigFile cfg;
        const auto previousOptional = cfg.optionalServerNotifications();
        const auto previousChat = cfg.showChatNotifications();
        const auto restorePreferences = qScopeGuard([&cfg, previousOptional, previousChat] {
            cfg.setOptionalServerNotifications(previousOptional);
            cfg.setShowChatNotifications(previousChat);
        });
        cfg.setOptionalServerNotifications(true);
        cfg.setShowChatNotifications(showChat);

        auto account = Account::create();
        account->setUrl(QUrl(u"https://toast.example.invalid"_s));
        account->setCredentials(new FakeCredentials(new FakeQNAM({})));
        auto state = AccountStatePtr(new AccountState(account));
        User user(state);
        const auto activity = [](qint64 id, const QString &type, const QString &subject) {
            Activity result;
            result._type = Activity::NotificationType;
            result._id = id;
            result._objectType = type;
            result._subject = subject;
            result._accName = u"Test account"_s;
            result._shouldNotify = true;
            return result;
        };

        // A real singleton popup initializes User's existing notification timer.
        user.slotBuildNotificationDisplay({activity(1, u"announcement"_s, u"Warm up"_s)});
        auto *model = user.getActivityModel();
        QCOMPARE(model->rowCount(), 0);
        QSignalSpy popup(Logger::instance(), &Logger::guiLog);
        QVERIFY(popup.isValid());

        ActivityList notices;
        for (auto i = 0; i < chatCount; ++i) {
            notices.append(activity(10 + i, u"chat"_s, u"Chat %1"_s.arg(i)));
        }
        for (auto i = 0; i < otherCount; ++i) {
            notices.append(activity(20 + i, u"announcement"_s, u"Ordinary alert %1"_s.arg(i)));
        }
        user.slotBuildNotificationDisplay(notices);
        QCOMPARE(popup.size(), popupSubject.isEmpty() ? 0 : 1);
        if (!popupSubject.isEmpty()) {
            QCOMPARE(popup.constFirst().first().toString(), popupSubject);
            if (!showChat && otherCount == 1) {
                QCOMPARE(popup.constFirst().at(1).toString(), u"Test account"_s);
            }
        }
        QCOMPARE(model->rowCount(), chatCount + otherCount);

        popup.clear();
        // Turning chat popups back on must not replay already recorded notification IDs.
        cfg.setShowChatNotifications(true);
        user.slotBuildNotificationDisplay(notices);
        QVERIFY(popup.isEmpty());
        QCOMPARE(model->rowCount(), chatCount + otherCount);
    }

    void disconnectedSubmenuDoesNotDuplicateActions()
    {
        auto menu = QMenu{};
        setupQtTrayContextMenu(&menu, Systray::instance());
        QVERIFY(QMetaObject::invokeMethod(&menu, "aboutToShow"));
        const auto submenu = accountMenu(menu);
        QVERIFY(submenu);
        QCOMPARE(submenu->actions().size(), 3);
        QCOMPARE(submenu->actions().at(0)->text(), QCoreApplication::translate("TrayFoldersMenuButton", "Local folder"));
        QVERIFY(submenu->actions().at(1)->isSeparator());
        QCOMPARE(submenu->actions().at(2)->text(), QCoreApplication::translate("OCC::AccountSettings", "Log in"));

        const auto initialActions = submenu->actions();
        const auto openingSignal = QSignalSpy(submenu, &QMenu::aboutToShow);
        constexpr auto openingCount = 3;
        for (auto opening = 0; opening < openingCount; ++opening) {
            submenu->popup(QPoint{});
            QCOMPARE(openingSignal.count(), opening + 1);
            QCOMPARE(submenu->actions().size(), initialActions.size());
            QCOMPARE(submenu->actions(), initialActions);
            submenu->hide();
        }
        QCOMPARE(_activityRequestCount, 0);
    }

    void openingPreservesPrepopulatedActions_data()
    {
        QTest::addColumn<bool>("connected");
        QTest::newRow("disconnected") << false;
        QTest::newRow("connected") << true;
    }

    void openingPreservesPrepopulatedActions()
    {
        QFETCH(bool, connected);
        if (connected) {
            QVERIFY(setConnectionStatus(ConnectionValidator::Connected));
            QVERIFY(UserModel::instance()->data(UserModel::instance()->index(0), UserModel::IsConnectedRole).toBool());
        }

        auto menu = QMenu{};
        setupQtTrayContextMenu(&menu, Systray::instance());
        QVERIFY(QMetaObject::invokeMethod(&menu, "aboutToShow"));
        const auto submenu = accountMenu(menu);
        QVERIFY(submenu);
        // AppIndicator needs contents before aboutToShow and reports the submenu as hidden.
        QVERIFY(!submenu->isEmpty());
        QVERIFY(!submenu->isVisible());
        const auto initialActions = submenu->actions();
        const auto firstAction = QPointer<QAction>(initialActions.first());
        const auto destroyed = QSignalSpy(firstAction.data(), &QObject::destroyed);

        QVERIFY(QMetaObject::invokeMethod(submenu, "aboutToShow"));
        QVERIFY(firstAction);
        QCOMPARE(destroyed.count(), 0);
        QCOMPARE(submenu->actions(), initialActions);
        QCOMPARE(_activityRequestCount, connected ? 1 : 0);
    }

    void submenusStayConnected_data()
    {
        QTest::addColumn<bool>("openToLeft");
        QTest::addColumn<bool>("wideStyle");
        QTest::newRow("compact-right") << false << false;
        QTest::newRow("compact-left") << true << false;
        QTest::newRow("wide-style-right") << false << true;
        QTest::newRow("wide-style-left") << true << true;
    }

    void submenusStayConnected()
    {
        QFETCH(bool, openToLeft);
        QFETCH(bool, wideStyle);

        auto menu = QMenu{};
        setupQtTrayContextMenu(&menu, Systray::instance());
        if (wideStyle) {
            constexpr auto rootItemPadding = 80;
            menu.setStyleSheet(u"QMenu::item { padding: 0px %1px; }"_s.arg(rootItemPadding));
        }

        constexpr auto screenEdgeMargin = 10;
        constexpr auto popupTopMargin = 50;
        const auto screen = QApplication::primaryScreen();
        QVERIFY(screen);
        const auto availableGeometry = screen->availableGeometry();
        const auto popupX = openToLeft ? availableGeometry.right() - menu.sizeHint().width() - screenEdgeMargin : availableGeometry.left() + screenEdgeMargin;
        menu.popup(QPoint{popupX, availableGeometry.top() + popupTopMargin});
        QTRY_VERIFY(menu.isVisible());

        const auto submenu = accountMenu(menu);
        QVERIFY(submenu);
        if (wideStyle) {
            constexpr auto submenuItemPadding = 140;
            submenu->setStyleSheet(u"QMenu::item { padding: 0px %1px; }"_s.arg(submenuItemPadding));
        }
        QVERIFY(menu.sizeHint().width() + submenu->sizeHint().width() + 2 * screenEdgeMargin < availableGeometry.width());
        menu.setActiveAction(submenu->menuAction());
        QTest::keyClick(&menu, Qt::Key_Right);
        QTRY_VERIFY(submenu->isVisible());

        const auto parentGeometry = menu.geometry();
        const auto submenuGeometry = submenu->geometry();
        const auto gap = openToLeft ? parentGeometry.left() - submenuGeometry.right() - 1 : submenuGeometry.left() - parentGeometry.right() - 1;
        QVERIFY2(gap <= 0, qPrintable(u"Submenu is separated from its parent by %1 pixels."_s.arg(gap)));
        QCOMPARE(submenuGeometry.center().x() < parentGeometry.center().x(), openToLeft);
        QCOMPARE(menu.width(), menu.sizeHint().width());
        QCOMPARE(submenu->width(), submenu->sizeHint().width());

        QTest::keyClick(submenu, Qt::Key_Escape);
        QTRY_VERIFY(!submenu->isVisible());
        QTest::keyClick(&menu, Qt::Key_Escape);
        QTRY_VERIFY(!menu.isVisible());
    }

    void connectionChangesRefreshOnlyVisibleSubmenus()
    {
        auto menu = QMenu{};
        setupQtTrayContextMenu(&menu, Systray::instance());
        QVERIFY(QMetaObject::invokeMethod(&menu, "aboutToShow"));
        const auto submenu = accountMenu(menu);
        QVERIFY(submenu);
        const auto initialActions = submenu->actions();
        const auto firstAction = QPointer<QAction>(initialActions.first());

        QVERIFY(setConnectionStatus(ConnectionValidator::Connected));
        QVERIFY(firstAction);
        QCOMPARE(submenu->actions(), initialActions);
        QVERIFY(QMetaObject::invokeMethod(submenu, "aboutToShow"));
        QCOMPARE(submenu->actions(), initialActions);

        submenu->popup(QPoint{});
        QVERIFY(submenu->isVisible());
        QVERIFY(setConnectionStatus(ConnectionValidator::Timeout));
        QVERIFY(!firstAction);
        QCOMPARE(submenu->actions().size(), 3);
        QCOMPARE(submenu->actions().last()->text(), QCoreApplication::translate("OCC::AccountSettings", "Log in"));

        QVERIFY(setConnectionStatus(ConnectionValidator::Connected));
        const auto searchText = QCoreApplication::translate("TrayAccountPopup", "Search");
        const auto loginText = QCoreApplication::translate("OCC::AccountSettings", "Log in");
        auto hasSearch = false;
        for (const auto action : submenu->actions()) {
            QVERIFY(action->text() != loginText);
            hasSearch |= action->text() == searchText;
        }
        QVERIFY(hasSearch);
    }

    void openingUnchangedMenuKeepsActions()
    {
        auto menu = QMenu{};
        setupQtTrayContextMenu(&menu, Systray::instance());
        QVERIFY(QMetaObject::invokeMethod(&menu, "aboutToShow"));
        const auto initialActions = menu.actions();
        QVERIFY(!initialActions.isEmpty());
        const auto firstAction = QPointer<QAction>(initialActions.first());

        constexpr auto openingCount = 3;
        for (auto opening = 0; opening < openingCount; ++opening) {
            QVERIFY(QMetaObject::invokeMethod(&menu, "aboutToShow"));
            QVERIFY(firstAction);
            QCOMPARE(menu.actions(), initialActions);
        }
    }

    void openingAfterAccountChangeRebuildsMenu()
    {
        auto menu = QMenu{};
        setupQtTrayContextMenu(&menu, Systray::instance());
        QVERIFY(QMetaObject::invokeMethod(&menu, "aboutToShow"));
        const auto firstAction = QPointer<QAction>(menu.actions().first());

        // Guards against the state check skipping a rebuild that is needed: a hidden
        // account submenu is not refreshed on the change itself (see above), only by
        // rebuilding the menu when it opens.
        QVERIFY(setConnectionStatus(ConnectionValidator::Connected));
        QVERIFY(firstAction);
        QVERIFY(QMetaObject::invokeMethod(&menu, "aboutToShow"));
        QVERIFY(!firstAction);

        const auto submenu = accountMenu(menu);
        QVERIFY(submenu);
        const auto searchText = QCoreApplication::translate("TrayAccountPopup", "Search");
        auto hasSearch = false;
        for (const auto action : submenu->actions()) {
            hasSearch |= action->text() == searchText;
        }
        QVERIFY(hasSearch);
    }

    void openingAfterIconPaletteChangeRebuildsMenu_data()
    {
        QTest::addColumn<int>("colorGroup");
        QTest::addColumn<int>("colorRole");

        QTest::newRow("active text") << int{QPalette::Active} << int{QPalette::Text};
        QTest::newRow("selected icon") << int{QPalette::Active} << int{QPalette::HighlightedText};
        QTest::newRow("disabled icon") << int{QPalette::Disabled} << int{QPalette::Text};
    }

    void openingAfterIconPaletteChangeRebuildsMenu()
    {
        QFETCH(int, colorGroup);
        QFETCH(int, colorRole);

        auto menu = QMenu{};
        setupQtTrayContextMenu(&menu, Systray::instance());
        QVERIFY(QMetaObject::invokeMethod(&menu, "aboutToShow"));
        const auto firstAction = QPointer<QAction>(menu.actions().first());

        // Each of these colors tints the menu icons in one of their modes, so a
        // change to any one of them alone must give the menu new icons.
        auto palette = menu.palette();
        const auto group = static_cast<QPalette::ColorGroup>(colorGroup);
        const auto role = static_cast<QPalette::ColorRole>(colorRole);
        const auto changedColor = palette.color(group, role) == Qt::magenta ? QColor{Qt::cyan} : QColor{Qt::magenta};
        palette.setColor(group, role, changedColor);
        menu.setPalette(palette);

        QVERIFY(QMetaObject::invokeMethod(&menu, "aboutToShow"));
        QVERIFY(!firstAction);
    }

    void openingAfterAppListChangeRebuildsMenu()
    {
        static constexpr auto httpOk = 200;
        const auto setApps = [this](const QJsonDocument &reply) {
            return QMetaObject::invokeMethod(_accountState, "slotNavigationAppsFetched", Q_ARG(QJsonDocument, reply), Q_ARG(int, httpOk));
        };
        const auto clearApps = qScopeGuard([&setApps] {
            setApps(QJsonDocument{});
        });

        QVERIFY(setConnectionStatus(ConnectionValidator::Connected));
        auto menu = QMenu{};
        setupQtTrayContextMenu(&menu, Systray::instance());
        QVERIFY(QMetaObject::invokeMethod(&menu, "aboutToShow"));
        const auto firstAction = QPointer<QAction>(menu.actions().first());

        // Only the list of server apps changes, nothing else the menu shows.
        const auto app = QJsonObject{
            {u"id"_s, u"files"_s},
            {u"name"_s, u"Files"_s},
            {u"href"_s, u"https://cloud.example.com/apps/files"_s},
            {u"icon"_s, u"https://cloud.example.com/apps/files/img/app.svg"_s},
        };
        const auto reply = QJsonDocument{QJsonObject{{u"ocs"_s, QJsonObject{{u"data"_s, QJsonArray{app}}}}}};
        QVERIFY(setApps(reply));
        QVERIFY(QMetaObject::invokeMethod(&menu, "aboutToShow"));
        QVERIFY(!firstAction);
    }

    void openingAfterIconSizeChangeRebuildsMenu()
    {
        auto style = DoubleSmallIconStyle{};
        auto menu = QMenu{};
        setupQtTrayContextMenu(&menu, Systray::instance());
        QVERIFY(QMetaObject::invokeMethod(&menu, "aboutToShow"));
        const auto firstAction = QPointer<QAction>(menu.actions().first());

        menu.setStyle(&style);
        QVERIFY(QMetaObject::invokeMethod(&menu, "aboutToShow"));
        QVERIFY(!firstAction);
    }

    void notificationActionAfterRefresh_data()
    {
        QTest::addColumn<NotificationAction>("operation");
        QTest::addColumn<Refresh>("refresh");
        QTest::newRow("accept removed") << NotificationAction::Accept << Refresh::Removed;
        QTest::newRow("dismiss removed") << NotificationAction::Dismiss << Refresh::Removed;
        QTest::newRow("accept moved") << NotificationAction::Accept << Refresh::Moved;
        QTest::newRow("dismiss moved") << NotificationAction::Dismiss << Refresh::Moved;
    }

    void notificationActionAfterRefresh()
    {
        QFETCH(const NotificationAction, operation);
        QFETCH(const Refresh, refresh);
        const auto dismiss = operation == NotificationAction::Dismiss;
        const auto removed = refresh == Refresh::Removed;
        QVERIFY(setConnectionStatus(ConnectionValidator::Connected));
        const auto model = UserModel::instance()->user(0)->getActivityModel();
        const auto cleanupNotifications = qScopeGuard([model] {
            model->removeOutdatedNotifications({});
        });
        // Equal timestamps keep the longer title first when one title prefixes the other.
        const auto first = addShare(model, 410);
        const auto second = addShare(model, 41, first._dateTime);
        const auto &target = removed ? first : second;

        auto menu = QMenu{};
        const auto submenu = prepareNotificationMenu(menu);
        QVERIFY(submenu);
        const auto label = dismiss ? QCoreApplication::translate("ActivityItemContent", "Dismiss") : target._links.first()._label;
        const auto action = QPointer<QAction>(notificationAction(submenu, target._subject, label));
        QVERIFY(action);

        model->removeOutdatedNotifications({second});
        QVERIFY(QMetaObject::invokeMethod(submenu, "aboutToShow"));

        QVERIFY(action);
        const auto requests = QSignalSpy(model, &ActivityListModel::sendNotificationRequest);
        action->trigger();
        if (removed) {
            QCOMPARE(requests.size(), 0);
            return;
        }
        verifyShareRequest(requests, second, operation);
    }

    void openNotificationAfterRemoval_data()
    {
        QTest::addColumn<bool>("hasSubmenu");
        QTest::newRow("direct") << false;
        QTest::newRow("submenu") << true;
    }

    void openNotificationAfterRemoval()
    {
        QFETCH(const bool, hasSubmenu);
        QVERIFY(setConnectionStatus(ConnectionValidator::Connected));
        const auto model = UserModel::instance()->user(0)->getActivityModel();
        auto notification = ActivityListModelTestUtils::exampleNotificationActivity(_accountState->account()->displayName(), 43);
        notification._type = Activity::OpenSettingsNotificationType;
        if (hasSubmenu) {
            auto link = ActivityLink{};
            link._label = u"Review"_s;
            link._verb = "POST";
            link._link = u"https://cloud.example.com/review"_s;
            notification._links.append(link);
        }
        model->addNotificationToActivityList(notification);
        auto menu = QMenu{};
        const auto submenu = prepareNotificationMenu(menu);
        QVERIFY(submenu);
        const auto label = hasSubmenu ? QCoreApplication::translate("TrayAccountPopup", "Open") : QString{};
        const auto action = QPointer<QAction>(notificationAction(submenu, notification._subject, label));
        QVERIFY(action);
        const auto opened = QSignalSpy(Systray::instance(), &Systray::openSettings);
        action->trigger();
        QCOMPARE(opened.size(), 1);
        model->removeActivityFromActivityList(notification);
        QVERIFY(action);
        action->trigger();
        QCOMPARE(opened.size(), 1);
    }

    void notificationActionAfterAccountReplacement()
    {
        QVERIFY(setConnectionStatus(ConnectionValidator::Connected));
        const auto users = UserModel::instance();
        const auto original = users->user(0)->getActivityModel();
        const auto shareRow = original->rowCount();
        constexpr auto originalShareId = 41;
        const auto share = addShare(original, originalShareId);
        auto menu = QMenu{};
        const auto submenu = prepareNotificationMenu(menu);
        QVERIFY(submenu);
        const auto action = QPointer<QAction>(notificationAction(submenu, share._subject, share._links.first()._label));
        QVERIFY(action);

        const auto model = replaceAccount();
        QVERIFY(model);
        // Earlier activity can put the original share below the first row.
        for (auto row = model->rowCount(); row < shareRow; ++row) {
            addShare(model, originalShareId + row + 1);
        }
        const auto replacementShare = addShare(model, originalShareId + shareRow + 1);
        const auto cleanupNotifications = qScopeGuard([model] {
            model->removeOutdatedNotifications({});
        });
        QVERIFY(model->rowCount() > shareRow);
        QCOMPARE(model->activityList().at(shareRow), replacementShare);
        const auto requests = QSignalSpy(model, &ActivityListModel::sendNotificationRequest);
        QVERIFY(action);
        action->trigger();
        QCOMPARE(requests.size(), 0);
    }

    void contextMenuShowsTrayMenu()
    {
        const auto contextMenu = Systray::instance()->contextMenu();
        QVERIFY(contextMenu);
        QVERIFY(QMetaObject::invokeMethod(contextMenu, "aboutToShow"));
        QVERIFY(accountMenu(*contextMenu));
    }

    void menuEndsWithSettingsHelpAndExit()
    {
        auto menu = QMenu{};
        setupQtTrayContextMenu(&menu, Systray::instance());
        const auto actions = menu.actions();
        QVERIFY(actions.size() >= 3);
        QCOMPARE(actions.at(actions.size() - 3)->text(), Systray::tr("Settings"));
        const auto helpAction = actions.at(actions.size() - 2);
        QCOMPARE(helpAction->text(), Systray::tr("Help"));
        QCOMPARE(actions.last()->text(), Systray::tr("Exit %1").arg(Theme::instance()->appNameGUI()));

        const auto helpSpy = QSignalSpy(Systray::instance(), &Systray::openHelp);
        helpAction->trigger();
        QCOMPARE(helpSpy.count(), 1);
    }
};

QTEST_MAIN(TestTrayAccountMenuQt)
#include "testtrayaccountmenuqt.moc"
