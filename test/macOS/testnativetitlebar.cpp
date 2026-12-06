/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "account.h"
#include "accountmanager.h"
#include "assistant/assistantcontroller.h"
#include "configfile.h"
#include "nativetitlebar_mac.h"
#include "systray.h"
#include "testhelper.h"
#include "theme.h"
#include "tray/usermodel.h"

#include <QApplication>
#include <QDialog>
#include <QQmlEngine>
#include <QQuickWindow>
#include <QStandardPaths>
#include <QTemporaryDir>
#include <QTest>
#include <memory>

#import <AppKit/AppKit.h>

using namespace OCC;
using namespace Qt::StringLiterals;

class TestNativeTitleBar : public QObject
{
    Q_OBJECT

    QTemporaryDir _configDir;
    AccountState *_accountState = nullptr;

    static NSWindow *nativeWindow(QWindow *window)
    {
        auto *view = (__bridge NSView *)reinterpret_cast<void *>(window->winId());
        return view.window;
    }

private Q_SLOTS:
    void initTestCase()
    {
        if (QGuiApplication::platformName() != "cocoa"_L1) {
            QSKIP("Requires the Cocoa window system");
        }
        Q_INIT_RESOURCE(resources);
        Q_INIT_RESOURCE(theme);
        Q_INIT_RESOURCE(assistant);
        QStandardPaths::setTestModeEnabled(true);
        QVERIFY(_configDir.isValid());
        ConfigFile::setConfDir(_configDir.path());

        qmlRegisterUncreatableType<QAbstractItemModel>("com.nextcloud.desktopclient", 1, 0, "QAbstractItemModel", u"Provided by the client"_s);
        qmlRegisterUncreatableType<AssistantController>("com.nextcloud.desktopclient", 1, 0, "AssistantController", u"Provided by the client"_s);
        qmlRegisterSingletonInstance("com.nextcloud.desktopclient", 1, 0, "Theme", Theme::instance());
        qmlRegisterSingletonInstance("com.nextcloud.desktopclient", 1, 0, "UserModel", UserModel::instance());
        Systray::instance()->createTrayEngine();

        const auto account = Account::create();
        // Keep the Assistant's startup requests local to the temporary directory.
        account->setUrl(QUrl::fromLocalFile(_configDir.path()));
        account->setDavUser(u"alice"_s);
        account->setCapabilities({{u"assistant"_s, QVariantMap{{u"enabled"_s, true}, {u"version"_s, u"1.0.9"_s}}}});
        account->setCredentials(new HttpCredentialsTest(account->davUser(), {}));
        _accountState = AccountManager::instance()->addAccount(account);
        QVERIFY(_accountState);
    }

    void cleanupTestCase()
    {
        if (_accountState) {
            AccountManager::instance()->removeAccountState(_accountState);
        }
    }

    void assistantOpenedFromTheTrayReservesANativeDragArea()
    {
        Mac::NativeTitleBar titleBar(qApp);
        Systray::instance()->showAssistantWindow(0);

        std::unique_ptr<QQuickWindow> assistant;
        for (auto *window : QGuiApplication::topLevelWindows()) {
            if (window->objectName() == "assistantWindow"_L1) {
                assistant.reset(qobject_cast<QQuickWindow *>(window));
                break;
            }
        }
        QVERIFY(assistant && assistant->isVisible());
        const auto window = nativeWindow(assistant.get());
        QVERIFY(window);
        QTRY_VERIFY(window.titlebarAppearsTransparent);
        QVERIFY(window.movable);
        QVERIFY(window.styleMask & NSWindowStyleMaskTitled);
        QVERIFY(!(window.styleMask & NSWindowStyleMaskFullSizeContentView));
        QVERIFY(NSHeight(window.contentView.frame) < NSHeight(window.frame));
        QCOMPARE(window.titleVisibility, NSWindowTitleHidden);

        assistant->close();
        Systray::instance()->showAssistantWindow(0);
        QVERIFY(assistant->isVisible());
        const auto reopened = nativeWindow(assistant.get());
        QTRY_COMPARE(reopened.titlebarSeparatorStyle, NSTitlebarSeparatorStyleNone);
        QVERIFY(NSHeight(reopened.contentView.frame) < NSHeight(reopened.frame));
    }

    void quickWindowFollowsTitleAndColorChanges()
    {
        Mac::NativeTitleBar titleBar(qApp);
        QQuickWindow window;
        window.setTitle(u"File details"_s);
        window.show();
        const auto native = nativeWindow(&window);
        QTRY_VERIFY(native.titlebarAppearsTransparent);
        QCOMPARE(native.titleVisibility, NSWindowTitleVisible);

        window.setColor(Qt::red);
        QCOMPARE(native.backgroundColor.redComponent, 1.0);
        QCOMPARE(native.backgroundColor.greenComponent, 0.0);
        window.setTitle({});
        QCOMPARE(native.titleVisibility, NSWindowTitleHidden);
    }

    void framelessPopupKeepsItsContentArea()
    {
        Mac::NativeTitleBar titleBar(qApp);
        QQuickWindow popup;
        popup.setFlags(Qt::ToolTip | Qt::FramelessWindowHint);
        popup.show();
        const auto native = nativeWindow(&popup);
        QVERIFY(native);
        QVERIFY(!(native.styleMask & NSWindowStyleMaskTitled));
        QCOMPARE(NSHeight(native.contentView.frame), NSHeight(native.frame));
    }

    void widgetDialogKeepsItsCaptionAndMatchesItsPalette()
    {
        Mac::NativeTitleBar titleBar(qApp);
        QDialog dialog;
        dialog.setWindowTitle(u"Choose what to sync"_s);
        dialog.show();
        const auto native = nativeWindow(dialog.windowHandle());
        QTRY_VERIFY(native.titlebarAppearsTransparent);
        QCOMPARE(native.titleVisibility, NSWindowTitleVisible);
        QVERIFY(NSHeight(native.contentView.frame) < NSHeight(native.frame));

        auto palette = dialog.palette();
        palette.setColor(QPalette::Window, Qt::blue);
        dialog.setPalette(palette);
        QTRY_VERIFY(native.backgroundColor.redComponent == 0.0 && native.backgroundColor.blueComponent == 1.0);
    }
};

QTEST_MAIN(TestNativeTitleBar)
#include "testnativetitlebar.moc"
