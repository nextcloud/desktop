/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: CC0-1.0
 *
 * This software is in the public domain, furnished "as is", without technical
 * support, and with no warranty, express or implied, as to its usefulness for
 * any purpose.
 */

#include <QtTest>

#include <QGuiApplication>
#include <QQuickWindow>
#include <QScopeGuard>
#include <QSignalBlocker>

#include "activity/activitylistmodel.h"
#include "activity/sortedactivitylistmodel.h"
#include "activity/syncstatussummary.h"
#include "systray.h"
#include "theme.h"
#include "tray/usermodel.h"

#include "syncenginetestutils.h"
#include "systraysynccontroltesthelper.h"

using namespace OCC;

class TestSystrayActivitiesWindow : public QObject
{
    Q_OBJECT

    SystraySyncControlTestHelper _helper;

    static QList<QQuickWindow *> activitiesWindows()
    {
        auto windows = QList<QQuickWindow *>{};
        const auto topLevelWindows = QGuiApplication::topLevelWindows();
        for (const auto window : topLevelWindows) {
            const auto quickWindow = qobject_cast<QQuickWindow *>(window);
            if (quickWindow && quickWindow->property("activityModel").isValid()) {
                windows.append(quickWindow);
            }
        }
        return windows;
    }

    static QQuickWindow *visibleActivitiesWindow()
    {
        const auto windows = activitiesWindows();
        for (const auto window : windows) {
            if (window->isVisible()) {
                return window;
            }
        }
        return nullptr;
    }

    static QQuickWindow *activitiesWindowForUser(const int userId)
    {
        const auto activityModel = UserModel::instance()->user(userId)->getActivityModel();
        const auto windows = activitiesWindows();
        for (const auto window : windows) {
            if (window->property("activityModel").value<ActivityListModel *>() == activityModel) {
                return window;
            }
        }
        return nullptr;
    }

private Q_SLOTS:
    void initTestCase()
    {
        Q_INIT_RESOURCE(resources);
        Q_INIT_RESOURCE(theme);
        qmlRegisterType<SortedActivityListModel>("com.nextcloud.desktopclient", 1, 0, "SortedActivityListModel");
        qmlRegisterType<SyncStatusSummary>("com.nextcloud.desktopclient", 1, 0, "SyncStatusSummary");
        qmlRegisterSingletonInstance("com.nextcloud.desktopclient", 1, 0, "UserModel", UserModel::instance());
        qmlRegisterSingletonInstance("com.nextcloud.desktopclient", 1, 0, "Theme", Theme::instance());
        qmlRegisterSingletonInstance("com.nextcloud.desktopclient", 1, 0, "Systray", Systray::instance());

        QVERIFY(_helper.initialize());
        QVERIFY(_helper.addClassicFolders());
        Systray::instance()->createTrayEngine();
    }

    void cleanupTestCase()
    {
        _helper.cleanup();
    }

    void cleanup()
    {
        const auto windows = activitiesWindows();
        for (const auto window : windows) {
            window->hide();
        }
        UserModel::instance()->setCurrentUserId(0);
    }

#ifndef Q_OS_MACOS
    void testRemovedFolderErrorDoesNotBlockRemainingFolderSuccess()
    {
        using namespace Qt::StringLiterals;

        const QTemporaryDir firstRoot;
        const QTemporaryDir secondRoot;
        QVERIFY(firstRoot.isValid());
        QVERIFY(secondRoot.isValid());
        const auto network = new FakeQNAM({});
        network->setOverride([network](QNetworkAccessManager::Operation operation, const QNetworkRequest &request, QIODevice *) {
            return new FakeErrorReply(operation, request, network, 503);
        });
        auto account = Account::create();
        account->setUrl(QUrl(u"https://removed-error-summary.example.invalid"_s));
        account->setDavUser(u"removed-error-summary"_s);
        account->setCredentials(new FakeCredentials(network));

        const auto manager = AccountManager::instance();
        const auto trayAccountCount = UserModel::instance()->count();
        const auto state = [&] {
            // This account belongs to the summary fixture, not the tray singleton.
            const QSignalBlocker blockAccountAdded(manager);
            return manager->addAccount(account);
        }();
        QVERIFY(state);
        const auto removeAccount = qScopeGuard([manager, state] {
            manager->removeAccountState(state);
        });
        QCOMPARE(UserModel::instance()->count(), trayAccountCount);
        const auto ownedState = manager->account(account->displayName());
        QCOMPARE(ownedState.data(), state);
        const auto deliverValidation = [state](ConnectionValidator::Status status) {
            return QMetaObject::invokeMethod(state,
                                             "slotConnectionValidatorResult",
                                             Qt::DirectConnection,
                                             Q_ARG(OCC::ConnectionValidator::Status, status),
                                             Q_ARG(QStringList, QStringList{}));
        };

        const auto folderMan = FolderMan::instance();
        auto firstDefinition = folderDefinition(firstRoot.path());
        firstDefinition.alias = u"removed-error-summary-first"_s;
        firstDefinition.paused = true;
        auto firstFolder = folderMan->addFolder(state, firstDefinition);
        QVERIFY(firstFolder);
        const auto removeFirstFolder = qScopeGuard([folderMan, &firstFolder] {
            if (firstFolder) {
                folderMan->removeFolder(firstFolder);
            }
        });

        auto secondDefinition = folderDefinition(secondRoot.path());
        secondDefinition.alias = u"removed-error-summary-second"_s;
        secondDefinition.paused = true;
        const auto secondFolder = folderMan->addFolder(state, secondDefinition);
        QVERIFY(secondFolder);
        QVERIFY(firstFolder->alias() != secondFolder->alias());
        const auto removeSecondFolder = qScopeGuard([folderMan, secondFolder] {
            folderMan->removeFolder(secondFolder);
        });

        QVERIFY(deliverValidation(ConnectionValidator::Connected));
        QVERIFY(state->isConnected());

        SyncStatusSummary summary;
        summary.loadForAccount(ownedState);
        const auto allSynced = SyncStatusSummary::tr("All synced!");

        // Supply deterministic sync results without starting real syncs.
        firstFolder->setSyncState(SyncResult::Error);
        Q_EMIT folderMan->folderSyncStateChange(firstFolder);
        QCOMPARE(summary.syncStatusString(), SyncStatusSummary::tr("Some files couldn't be synced!"));

        secondFolder->setSyncState(SyncResult::Success);
        Q_EMIT folderMan->folderSyncStateChange(secondFolder);
        QCOMPARE(summary.syncStatusString(), SyncStatusSummary::tr("Some files couldn't be synced!"));

        const auto removedAlias = firstFolder->alias();
        folderMan->removeFolder(firstFolder);
        firstFolder = nullptr;
        QVERIFY(!folderMan->map().contains(removedAlias));
        QCOMPARE(folderMan->map().value(secondFolder->alias()), secondFolder);

        secondFolder->setSyncState(SyncResult::Success);
        Q_EMIT folderMan->folderSyncStateChange(secondFolder);
        QCOMPARE(secondFolder->syncResult().status(), SyncResult::Success);
        QVERIFY(state->isConnected());
        QCOMPARE(summary.syncStatusString(), allSynced);
    }
#endif

    void testToggleShowsAndClosesTheWindow()
    {
        const auto systray = Systray::instance();
        QVERIFY(!visibleActivitiesWindow());

        systray->toggleActivitiesWindow();
        const auto window = visibleActivitiesWindow();
        QVERIFY(window);
        QVERIFY(systray->isActivitySurfaceVisible());

        QObject connectionContext;
        auto closingCount = 0;
        connect(window, &QQuickWindow::closing, &connectionContext, [&closingCount] {
            ++closingCount;
        });

        systray->toggleActivitiesWindow();
        QCOMPARE(closingCount, 1);
        QVERIFY(!window->isVisible());
        QVERIFY(!systray->isActivitySurfaceVisible());

        systray->toggleActivitiesWindow();
        QCOMPARE(visibleActivitiesWindow(), window);
        QCOMPARE(activitiesWindows().size(), 1);
    }

    void testToggleHidesAWindowOpenedElsewhere()
    {
        const auto systray = Systray::instance();
        systray->showActivitiesWindow();
        const auto window = visibleActivitiesWindow();
        QVERIFY(window);

        systray->toggleActivitiesWindow();
        QVERIFY(!window->isVisible());
    }

    void testToggleRestoresAMinimizedWindow()
    {
        const auto systray = Systray::instance();
        systray->showActivitiesWindow();
        const auto window = visibleActivitiesWindow();
        QVERIFY(window);
        window->setWindowStates(Qt::WindowMinimized);

        systray->toggleActivitiesWindow();
        QVERIFY(window->isVisible());
        QVERIFY(!window->windowStates().testFlag(Qt::WindowMinimized));
    }

    void testToggleOnlyAffectsTheCurrentUsersWindow()
    {
        const auto systray = Systray::instance();
        const auto userModel = UserModel::instance();
        QCOMPARE(userModel->count(), 2);

        systray->showActivitiesWindow(0);
        const auto firstUserWindow = activitiesWindowForUser(0);
        QVERIFY(firstUserWindow);
        QVERIFY(firstUserWindow->isVisible());

        userModel->setCurrentUserId(1);
        systray->toggleActivitiesWindow();
        const auto secondUserWindow = activitiesWindowForUser(1);
        QVERIFY(secondUserWindow);
        QVERIFY(secondUserWindow != firstUserWindow);
        QVERIFY(secondUserWindow->isVisible());
        QVERIFY(firstUserWindow->isVisible());

        systray->toggleActivitiesWindow();
        QVERIFY(!secondUserWindow->isVisible());
        QVERIFY(firstUserWindow->isVisible());

        userModel->setCurrentUserId(0);
        systray->toggleActivitiesWindow();
        QVERIFY(!firstUserWindow->isVisible());
        QVERIFY(!secondUserWindow->isVisible());
    }

    void testToggleWithoutCurrentUserOpensNoWindow()
    {
        const auto systray = Systray::instance();
        UserModel::instance()->setCurrentUserId(-1);

        systray->toggleActivitiesWindow();
        QVERIFY(!visibleActivitiesWindow());
    }
};

QTEST_MAIN(TestSystrayActivitiesWindow)
#include "testsystrayactivitieswindow.moc"
