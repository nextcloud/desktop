/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "configfile.h"
#include "generalsettings.h"
#include "generalsettingsmodel.h"
#include "macOS/generalsettingspage.h"
#include "macOS/swiftuisettingspage.h"
#include "macutilitymock.h"

#include <QGuiApplication>
#include <QHash>
#include <QSignalSpy>
#include <QStandardPaths>
#include <QTemporaryDir>
#include <QTest>

#import <AppKit/AppKit.h>

#import "NextcloudSettingsUI-Swift.h"

#include <memory>

using namespace Qt::StringLiterals;
using namespace OCC;

namespace
{

/**
 * Returns what VoiceOver announces for the switches below @p element: the text of the title
 * element by which each switch is named, and its help text.
 */
QHash<QString, QString> switchTitlesAndHelp(id element)
{
    QHash<QString, QString> switches;
    if ([[element accessibilitySubrole] isEqualToString:NSAccessibilitySwitchSubrole]) {
        const auto title = QString::fromNSString([[[element accessibilityTitleUIElement] accessibilityValue] description]);
        switches.insert(title, QString::fromNSString([element accessibilityHelp]));
    }
    for (id child in [element accessibilityChildren]) {
        switches.insert(switchTitlesAndHelp(child));
    }
    return switches;
}

}

class TestMacSwiftUISettingsPage : public QObject
{
    Q_OBJECT

    QTemporaryDir _configDir;
    MacUtilityMock *__strong _native = nil;

private Q_SLOTS:
    void initTestCase()
    {
        Q_INIT_RESOURCE(resources);
        QStandardPaths::setTestModeEnabled(true);
        QVERIFY(_configDir.isValid());
        ConfigFile::setConfDir(_configDir.path());
    }

    void init()
    {
        ConfigFile cfgFile;
        cfgFile.setOptionalServerNotifications(true);
        cfgFile.setShowChatNotifications(true);
        cfgFile.setLaunchOnSystemStartup(false);

        @autoreleasepool {
            _native = [[MacUtilityMock alloc] init];
            QVERIFY([_native install]);
        }
    }

    void cleanup()
    {
        @autoreleasepool {
            [_native uninstall];
            _native = nil;
        }
    }

    void modelReadsLoginItemStatus_data()
    {
        QTest::addColumn<int>("status");
        QTest::addColumn<bool>("launchOnStartup");
        QTest::newRow("not-registered") << int(SMAppServiceStatusNotRegistered) << false;
        QTest::newRow("enabled") << int(SMAppServiceStatusEnabled) << true;
        QTest::newRow("requires-approval") << int(SMAppServiceStatusRequiresApproval) << true;
        QTest::newRow("not-found") << int(SMAppServiceStatusNotFound) << false;
    }

    void modelReadsLoginItemStatus()
    {
        QFETCH(int, status);
        QFETCH(bool, launchOnStartup);
        _native.configuredStatus = static_cast<SMAppServiceStatus>(status);

        const GeneralSettingsModel model;
        QVERIFY(model.launchOnStartupEditable());
        QCOMPARE(model.launchOnStartup(), launchOnStartup);
    }

    void modelRegistersLoginItem_data()
    {
        QTest::addColumn<int>("configuredStatus");
        QTest::addColumn<int>("updatedStatus");
        QTest::addColumn<bool>("succeeds");
        QTest::addColumn<bool>("enable");
        QTest::addColumn<bool>("expected");
        QTest::addColumn<bool>("approvalRequired");

        QTest::newRow("enable") << int(SMAppServiceStatusNotRegistered) << int(SMAppServiceStatusEnabled) << true << true << true << false;
        QTest::newRow("enable-requires-approval") << int(SMAppServiceStatusNotRegistered) << int(SMAppServiceStatusRequiresApproval) << true << true << true
                                                  << true;
        QTest::newRow("enable-fails") << int(SMAppServiceStatusNotRegistered) << int(SMAppServiceStatusEnabled) << false << true << false << false;
        QTest::newRow("disable") << int(SMAppServiceStatusEnabled) << int(SMAppServiceStatusNotRegistered) << true << false << false << false;
        QTest::newRow("disable-while-awaiting-approval")
            << int(SMAppServiceStatusRequiresApproval) << int(SMAppServiceStatusNotRegistered) << true << false << false << false;
        QTest::newRow("disable-fails") << int(SMAppServiceStatusEnabled) << int(SMAppServiceStatusNotRegistered) << false << false << true << false;
    }

    void modelRegistersLoginItem()
    {
        QFETCH(int, configuredStatus);
        QFETCH(int, updatedStatus);
        QFETCH(bool, succeeds);
        QFETCH(bool, enable);
        QFETCH(bool, expected);
        QFETCH(bool, approvalRequired);
        _native.configuredStatus = static_cast<SMAppServiceStatus>(configuredStatus);
        _native.updatedStatus = static_cast<SMAppServiceStatus>(updatedStatus);
        _native.operationSucceeds = succeeds;

        GeneralSettingsModel model;
        QCOMPARE(model.launchOnStartup(), !enable);
        QSignalSpy changed(&model, &GeneralSettingsModel::launchOnStartupChanged);
        QSignalSpy approval(&model, &GeneralSettingsModel::launchOnStartupApprovalRequired);

        model.setLaunchOnStartup(enable);
        QCOMPARE(model.launchOnStartup(), expected);
        QCOMPARE(changed.size(), expected == enable ? 1 : 0);
        QCOMPARE(approval.size(), approvalRequired ? 1 : 0);
        QCOMPARE(ConfigFile().launchOnSystemStartup(), expected);
        QCOMPARE(_native.registerCount, enable ? 1 : 0);
        QCOMPARE(_native.unregisterCount, enable ? 0 : 1);

        // Asking for the current state again does not touch the login item.
        model.setLaunchOnStartup(expected);
        QCOMPARE(_native.registerCount + _native.unregisterCount, 1);
    }

    void bridgeMirrorsTheModel()
    {
        const std::unique_ptr<Mac::SwiftUISettingsPage> page(Mac::createGeneralSettingsPage(nullptr));
        const auto model = page->findChild<GeneralSettingsModel *>();
        QVERIFY(model);
        NCSettingsPageModel *const pageModel = page->nativeHost().model;
        QVERIFY(pageModel);

        // Constant and changeable properties of every mirrored type arrive.
        QCOMPARE([[pageModel valueForProperty:@"monoIconsAvailable"] boolValue], model->monoIconsAvailable());
        QCOMPARE([[pageModel valueForProperty:@"serverNotifications"] boolValue], YES);
        QVERIFY([[pageModel valueForProperty:@"fileProviderManagedText"] isEqual:@""]);
        QVERIFY(![pageModel valueForProperty:@"objectName"]);

        model->setServerNotifications(false);
        QCOMPARE([[pageModel valueForProperty:@"serverNotifications"] boolValue], NO);

        // What the user changes in the view arrives in the model and the configuration.
        [pageModel writeValue:@YES forProperty:@"serverNotifications"];
        QVERIFY(model->serverNotifications());
        QVERIFY(ConfigFile().optionalServerNotifications());
        QCOMPARE([[pageModel valueForProperty:@"serverNotifications"] boolValue], YES);

        [pageModel writeValue:@NO forProperty:@"chatNotifications"];
        QVERIFY(!model->chatNotifications());
        QVERIFY(!ConfigFile().showChatNotifications());

        // Constant properties cannot be written.
        QTest::ignoreMessage(QtWarningMsg, QRegularExpression(u"Could not write the settings property.*monoIconsAvailable"_s));
        [pageModel writeValue:@NO forProperty:@"monoIconsAvailable"];
    }

    void bridgeRefusedWriteKeepsTheModelValue()
    {
        _native.configuredStatus = SMAppServiceStatusNotRegistered;
        _native.operationSucceeds = NO;

        const std::unique_ptr<Mac::SwiftUISettingsPage> page(Mac::createGeneralSettingsPage(nullptr));
        NCSettingsPageModel *const pageModel = page->nativeHost().model;
        [pageModel writeValue:@YES forProperty:@"launchOnStartup"];
        QCOMPARE([[pageModel valueForProperty:@"launchOnStartup"] boolValue], NO);
        QVERIFY(!pageModel.presentedAlertTitle);
    }

    void bridgePresentsApprovalAlert()
    {
        _native.configuredStatus = SMAppServiceStatusNotRegistered;
        _native.updatedStatus = SMAppServiceStatusRequiresApproval;

        const std::unique_ptr<Mac::SwiftUISettingsPage> page(Mac::createGeneralSettingsPage(nullptr));
        NCSettingsPageModel *const pageModel = page->nativeHost().model;
        [pageModel writeValue:@YES forProperty:@"launchOnStartup"];
        QCOMPARE([[pageModel valueForProperty:@"launchOnStartup"] boolValue], YES);
        QCOMPARE(QString::fromNSString(pageModel.presentedAlertTitle), GeneralSettingsModel::launchOnStartupApprovalTitle());
    }

    void bridgeAsksBeforeChangingFileProviderMode()
    {
        const std::unique_ptr<Mac::SwiftUISettingsPage> page(Mac::createGeneralSettingsPage(nullptr));
        const auto model = page->findChild<GeneralSettingsModel *>();
        NCSettingsPageModel *const pageModel = page->nativeHost().model;
        const auto enabled = model->fileProviderModeEnabled();

        [pageModel writeValue:@(enabled) forProperty:@"fileProviderModeEnabled"];
        QVERIFY(!pageModel.presentedAlertTitle);

        [pageModel writeValue:@(!enabled) forProperty:@"fileProviderModeEnabled"];
        QCOMPARE(QString::fromNSString(pageModel.presentedAlertTitle), model->fileProviderModeConfirmation(!enabled).title);
        QCOMPARE(model->fileProviderModeEnabled(), enabled);
    }

    void hostsSwiftUIView()
    {
        Mac::SwiftUISettingsPage *const page = Mac::createGeneralSettingsPage(nullptr);
        const std::unique_ptr<Mac::SwiftUISettingsPage> pageOwner(page);
        NSView *const view = page->nativeHost().view;
        QVERIFY([NSStringFromClass(view.class) containsString:@"NSHostingView"]);

        constexpr auto wideWidth = 700;
        constexpr auto narrowWidth = 300;
        QVERIFY(page->hasHeightForWidth());
        QVERIFY(page->heightForWidth(wideWidth) > 0);
        QVERIFY(page->heightForWidth(narrowWidth) >= page->heightForWidth(wideWidth));

        if (QGuiApplication::platformName() != "cocoa"_L1) {
            return;
        }

        page->resize(wideWidth, page->heightForWidth(wideWidth));
        page->show();
        QVERIFY(QTest::qWaitForWindowExposed(page));
        QVERIFY(view.window);

        // SwiftUI names its switches for VoiceOver after their labels and adds the tooltips.
        QHash<QString, QString> switches;
        QTRY_VERIFY((switches = switchTitlesAndHelp(view)).contains(GeneralSettings::tr("Show Chat Notifications")));
        QCOMPARE(switches.value(GeneralSettings::tr("Show Chat Notifications")), GeneralSettings::tr("Show chat notification dialogs."));
        QVERIFY(switches.contains(GeneralSettings::tr("&Launch on System Startup").remove(u'&')));
        QVERIFY(switches.contains(GeneralSettings::tr("Show Server &Notifications").remove(u'&')));
    }
};

QTEST_MAIN(TestMacSwiftUISettingsPage)
#include "testmacswiftuisettingspage.moc"
