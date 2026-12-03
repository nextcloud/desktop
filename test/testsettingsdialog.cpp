/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "settingsdialog.h"

#include "account.h"
#include "accountmanager.h"
#include "accountsettings.h"
#include "common/vfs.h"
#include "configfile.h"
#include "creds/dummycredentials.h"
#include "folderman.h"
#include "systray.h"

#ifdef Q_OS_MACOS
#include "macOS/applicationmenu.h"
#include "macOS/settingstoolbar.h"
#endif

#ifdef BUILD_MACOS_SWIFTUI_SETTINGS
#include "advancedsettings.h"
#include "generalsettings.h"
#include "macOS/swiftuisettingspage.h"
#endif

#include <QAbstractButton>
#include <QAction>
#include <QApplication>
#include <QFrame>
#include <QGroupBox>
#include <QGuiApplication>
#include <QLabel>
#include <QLayout>
#include <QScopeGuard>
#include <QScrollArea>
#include <QSignalSpy>
#include <QStandardPaths>
#include <QTemporaryDir>
#include <QTest>
#include <QToolBar>

using namespace Qt::StringLiterals;

namespace
{
QAction *actionWithText(const QToolBar *toolbar, const QString &text)
{
    const auto actions = toolbar->actions();
    const auto it = std::find_if(actions.cbegin(), actions.cend(), [&text](const QAction *action) {
        return action->text() == text;
    });
    return it != actions.cend() ? *it : nullptr;
}
}

class TestSettingsDialog : public QObject
{
    Q_OBJECT

    QTemporaryDir _configDir;
    QPalette _originalPalette;

private Q_SLOTS:
    void initTestCase()
    {
        Q_INIT_RESOURCE(resources);
        Q_INIT_RESOURCE(theme);
        QStandardPaths::setTestModeEnabled(true);
        QVERIFY(_configDir.isValid());
        OCC::ConfigFile::setConfDir(_configDir.path());
    }

    void init()
    {
        _originalPalette = QApplication::palette();
    }

    void cleanup()
    {
        QApplication::setPalette(_originalPalette);
    }

    void panelColors_data()
    {
        QTest::addColumn<QColor>("window");
        QTest::addColumn<QColor>("foreground");
        QTest::addColumn<QColor>("candidate");
        QTest::addColumn<QColor>("expected");

#ifdef Q_OS_WIN
        QTest::newRow("light") << QColor(Qt::white) << QColor(Qt::black) << QColor("#f7f7f7") << QColor("#f7f7f7");
        QTest::newRow("dark") << QColor("#202020") << QColor(Qt::white) << QColor("#404040") << QColor("#404040");
#else
        QTest::newRow("white") << QColor(Qt::white) << QColor(Qt::black) << QColor(Qt::white) << QColor("#f7f7f7");
        QTest::newRow("almost-white") << QColor(Qt::white) << QColor(Qt::black) << QColor("#fdfdfd") << QColor("#f7f7f7");
        QTest::newRow("black") << QColor(Qt::black) << QColor(Qt::white) << QColor(Qt::black) << QColor("#0f0f0f");
        QTest::newRow("dark") << QColor("#202020") << QColor(Qt::white) << QColor("#202020") << QColor("#2d2d2d");
        QTest::newRow("preserve-light") << QColor(Qt::white) << QColor(Qt::black) << QColor("#f7f7f7") << QColor("#f7f7f7");
        QTest::newRow("preserve-dark") << QColor("#202020") << QColor(Qt::white) << QColor("#404040") << QColor("#404040");
#endif
    }

    void panelColors()
    {
        QFETCH(QColor, window);
        QFETCH(QColor, foreground);
        QFETCH(QColor, candidate);
        QFETCH(QColor, expected);

        auto palette = _originalPalette;
        palette.setColor(QPalette::Window, window);
        palette.setColor(QPalette::WindowText, foreground);
        palette.setColor(QPalette::Light, candidate);
        palette.setColor(QPalette::AlternateBase, candidate);
        QApplication::setPalette(palette);

        OCC::SettingsDialog dialog(nullptr);
        dialog.ensurePolished();
        const auto panel = dialog.findChild<QGroupBox *>(QStringLiteral("advancedGroupBox"));
        const auto navigation = dialog.findChild<QScrollArea *>(QStringLiteral("settings_navigation_scroll"));
        QVERIFY(panel);
        QVERIFY(navigation);
        QCOMPARE(dialog.palette().color(QPalette::Window), window);
        QCOMPARE(panel->palette().color(QPalette::Window), expected);
        QCOMPARE(navigation->palette().color(QPalette::Window), expected);
    }

    void panelColorsFollowApplicationPalette()
    {
        OCC::SettingsDialog dialog(nullptr);
        dialog.ensurePolished();
        const auto panel = dialog.findChild<QGroupBox *>(QStringLiteral("advancedGroupBox"));
        QVERIFY(panel);

        for (const auto dark : {false, true, false}) {
            const auto background = QColor(dark ? "#202020" : "#ffffff");
#ifdef Q_OS_WIN
            const auto expected = background;
#else
            const auto expected = QColor(dark ? "#2d2d2d" : "#f7f7f7");
#endif
            auto palette = _originalPalette;
            palette.setColor(QPalette::Window, background);
            palette.setColor(QPalette::WindowText, dark ? Qt::white : Qt::black);
            palette.setColor(QPalette::Light, background);
            palette.setColor(QPalette::AlternateBase, background);
            QApplication::setPalette(palette);

            QTRY_COMPARE(dialog.palette().color(QPalette::Window), background);
            QTRY_COMPARE(panel->palette().color(QPalette::Window), expected);
            QCOMPARE(panel->palette().color(QPalette::Inactive, QPalette::Window), expected);

            QEvent themeChange(QEvent::ThemeChange);
            QCoreApplication::sendEvent(&dialog, &themeChange);
            QCOMPARE(panel->palette().color(QPalette::Window), expected);

            OCC::SettingsDialog reopened(nullptr);
            reopened.ensurePolished();
            const auto reopenedPanel = reopened.findChild<QGroupBox *>(QStringLiteral("advancedGroupBox"));
            QVERIFY(reopenedPanel);
            QCOMPARE(reopenedPanel->palette().color(QPalette::Window), expected);
        }
    }

    void addAccountActionFollowsAccountsAndOpensWizard()
    {
        auto *const accountManager = OCC::AccountManager::instance();
        QVERIFY(accountManager->accounts().isEmpty());

        auto account = OCC::Account::create();
        account->setUrl(QUrl(QStringLiteral("https://cloud.example.com")));
        account->setDavUser(QStringLiteral("alice"));
        const auto accountState = accountManager->addAccount(account);
        const auto removeAccount = qScopeGuard([accountManager, accountState] {
            accountManager->removeAccountState(accountState);
        });

        OCC::SettingsDialog dialog(nullptr);
        const auto addAccountAction = dialog.findChild<QAction *>(QStringLiteral("settingsdialog_add_account"));
        const auto toolbar = dialog.findChild<QToolBar *>();
        QVERIFY(addAccountAction);
        QVERIFY(toolbar);
        QCOMPARE(toolbar->actions().indexOf(addAccountAction), 1);
        QVERIFY(!addAccountAction->isCheckable());
        QVERIFY(!addAccountAction->icon().isNull());
        QCOMPARE(addAccountAction->text(), OCC::Systray::tr("Add account"));

        const auto systray = OCC::Systray::instance();
        QCOMPARE(addAccountAction->isVisible(), systray->enableAddAccount());
        if (addAccountAction->isVisible()) {
            const auto wizardRequest = QSignalSpy(systray, &OCC::Systray::openAccountWizard);
            addAccountAction->trigger();
            QCOMPARE_EQ(wizardRequest.size(), 1);
        }

        dialog.ensurePolished();
        const auto shortcutsPanel = dialog.findChild<QFrame *>(QStringLiteral("accountShortcutsPanel"));
        const auto statusPanel = dialog.findChild<QFrame *>(QStringLiteral("accountStatusPanel"));
        QVERIFY(shortcutsPanel);
        QVERIFY(statusPanel);
        shortcutsPanel->ensurePolished();
        statusPanel->ensurePolished();
        QCOMPARE(shortcutsPanel->palette().color(QPalette::Window), statusPanel->palette().color(QPalette::Window));
    }

#ifdef Q_OS_MACOS
    void macToolbarMirrorsNavigation()
    {
        auto *const accountManager = OCC::AccountManager::instance();
        QVERIFY(accountManager->accounts().isEmpty());

        auto account = OCC::Account::create();
        account->setUrl(QUrl(u"https://cloud.example.com"_s));
        account->setDavUser(u"alice"_s);
        const auto credentials = new OCC::DummyCredentials;
        credentials->_user = account->davUser();
        account->setCredentials(credentials);
        const auto accountState = accountManager->addAccount(account);
        const auto removeAccount = qScopeGuard([accountManager, accountState] {
            accountManager->removeAccountState(accountState);
        });

        OCC::SettingsDialog dialog(nullptr);
        const auto navigation = dialog.findChild<QScrollArea *>(u"settings_navigation_scroll"_s);
        const auto toolbar = dialog.findChild<QToolBar *>();
        const auto macToolbar = dialog.findChild<OCC::Mac::SettingsToolbar *>();
        const auto addAccountAction = dialog.findChild<QAction *>(u"settingsdialog_add_account"_s);
        QVERIFY(navigation);
        QVERIFY(toolbar);
        QVERIFY(macToolbar);
        QVERIFY(addAccountAction);
        QVERIFY(navigation->isHidden());

        addAccountAction->setVisible(true);
        auto items = macToolbar->items();
        QCOMPARE(items.size(), 6);
        QCOMPARE(items.at(0).label, account->displayName());
        QCOMPARE(items.at(0).symbolName, u"person.crop.circle"_s);
        QVERIFY(items.at(0).selectable);
        QVERIFY(items.at(0).selected);
        QCOMPARE(items.at(1).label, OCC::Systray::tr("Add account"));
        QCOMPARE(items.at(1).symbolName, u"plus.circle"_s);
        QVERIFY(!items.at(1).selectable);
        QVERIFY(!items.at(1).selected);
        QVERIFY(items.at(2).isSpace);
        QVERIFY(!items.at(2).selectable);
        QCOMPARE(items.at(3).label, OCC::SettingsDialog::tr("General"));
        QCOMPARE(items.at(3).symbolName, u"gearshape"_s);
        QCOMPARE(items.at(4).symbolName, u"gearshape.2"_s);
        QCOMPARE(items.at(5).label, OCC::SettingsDialog::tr("Info"));
        QCOMPARE(items.at(5).symbolName, u"info.circle"_s);
        QCOMPARE(dialog.windowTitle(), account->displayName());

        const auto generalAction = actionWithText(toolbar, OCC::SettingsDialog::tr("General"));
        QVERIFY(generalAction);
        generalAction->trigger();
        items = macToolbar->items();
        QVERIFY(!items.at(0).selected);
        QVERIFY(items.at(3).selected);
        QCOMPARE(std::count_if(items.cbegin(),
                               items.cend(),
                               [](const auto &item) {
                                   return item.selected;
                               }),
                 1);
        QCOMPARE(dialog.windowTitle(), OCC::SettingsDialog::tr("General"));
        QCOMPARE(dialog.currentPage()->objectName(), u"settingsPage_"_s + OCC::SettingsDialog::tr("General"));

        auto avatar = QImage(QSize(32, 32), QImage::Format_ARGB32_Premultiplied);
        avatar.fill(Qt::red);
        const auto accountAction = toolbar->actions().constFirst();
        macToolbar->setItemImage(accountAction, avatar);
        QVERIFY(macToolbar->items().constFirst().symbolName.isEmpty());
        macToolbar->setItemImage(accountAction, {});
        QCOMPARE(macToolbar->items().constFirst().symbolName, u"person.crop.circle"_s);

        addAccountAction->setVisible(false);
        items = macToolbar->items();
        QCOMPARE(items.size(), 5);
        QVERIFY(items.at(1).isSpace);

        if (QGuiApplication::platformName() == "cocoa"_L1) {
            QVERIFY(!macToolbar->isAttached());
            // showEvent() attaches the toolbar synchronously.
            dialog.show();
            QVERIFY(macToolbar->isAttached());
            dialog.hide();
        }
    }

    void macToolbarSymbolNames()
    {
        QCOMPARE(OCC::Mac::SettingsToolbar::symbolNameForIconPath(u":/client/theme/settings.svg"_s), u"gearshape"_s);
        QCOMPARE(OCC::Mac::SettingsToolbar::symbolNameForIconPath(u":/client/theme/advanced.svg"_s), u"gearshape.2"_s);
        QVERIFY(OCC::Mac::SettingsToolbar::symbolNameForIconPath(u":/client/theme/unknown.svg"_s).isEmpty());
        QVERIFY(OCC::Mac::SettingsToolbar::symbolNameForIconPath({}).isEmpty());
    }

    void macToolbarItemImage()
    {
        constexpr auto devicePixelRatio = 2.0;
        constexpr auto imagePixels = 64;
        constexpr auto symbolPixels = 40;
        constexpr auto margin = (imagePixels - symbolPixels) / 2;
        const auto transparent = QColor(Qt::transparent).rgba();
        const auto red = QColor(Qt::red).rgba();

        auto avatar = QImage(QSize(128, 128), QImage::Format_ARGB32_Premultiplied);
        avatar.fill(Qt::red);
        const auto image = OCC::Mac::SettingsToolbar::itemImage(avatar, devicePixelRatio);
        QCOMPARE(image.size(), QSize(imagePixels, imagePixels));
        QCOMPARE(image.devicePixelRatio(), devicePixelRatio);
        QCOMPARE(image.deviceIndependentSize(), QSizeF(32, 32));
        QCOMPARE(image.pixel(imagePixels / 2, imagePixels / 2), red);
        QCOMPARE(image.pixel(margin, margin), red);
        QCOMPARE(image.pixel(imagePixels - margin - 1, imagePixels - margin - 1), red);
        QCOMPARE(image.pixel(margin - 1, imagePixels / 2), transparent);
        QCOMPARE(image.pixel(imagePixels / 2, margin - 1), transparent);
        QCOMPARE(image.pixel(imagePixels - margin, imagePixels / 2), transparent);
        QCOMPARE(image.pixel(imagePixels / 2, imagePixels - margin), transparent);

        auto wideIcon = QImage(QSize(20, 10), QImage::Format_ARGB32_Premultiplied);
        wideIcon.fill(Qt::red);
        const auto wideImage = OCC::Mac::SettingsToolbar::itemImage(wideIcon, devicePixelRatio);
        QCOMPARE(wideImage.size(), QSize(imagePixels, imagePixels));
        QCOMPARE(wideImage.pixel(margin, imagePixels / 2), red);
        QCOMPARE(wideImage.pixel(imagePixels / 2, margin), transparent);

        QCOMPARE(OCC::Mac::SettingsToolbar::itemImage(avatar, 1.0).size(), QSize(32, 32));
        QVERIFY(OCC::Mac::SettingsToolbar::itemImage({}, devicePixelRatio).isNull());
        QVERIFY(OCC::Mac::SettingsToolbar::itemImage(avatar, 0.0).isNull());
    }

    void macWindowHeightFollowsPage()
    {
        OCC::SettingsDialog dialog(nullptr);
        const auto toolbar = dialog.findChild<QToolBar *>();
        QVERIFY(toolbar);

        const auto pageHeights = [&dialog, toolbar](const QString &pageName) {
            const auto action = actionWithText(toolbar, pageName);
            Q_ASSERT(action);
            action->trigger();
            return dialog.height();
        };

        const auto generalHeight = pageHeights(OCC::SettingsDialog::tr("General"));
        const auto infoHeight = pageHeights(OCC::SettingsDialog::tr("Info"));
        QVERIFY(generalHeight != infoHeight);
        QCOMPARE(dialog.windowTitle(), OCC::SettingsDialog::tr("Info"));
        QCOMPARE(pageHeights(OCC::SettingsDialog::tr("General")), generalHeight);

        const auto availableHeight = dialog.screen()->availableGeometry().height();
        QVERIFY(generalHeight <= availableHeight);
        QVERIFY(infoHeight <= availableHeight);
        QVERIFY(dialog.width() < 950);
    }

#ifdef BUILD_MACOS_SWIFTUI_SETTINGS
    void macGeneralPageIsSwiftUI()
    {
        OCC::SettingsDialog dialog(nullptr);
        const auto toolbar = dialog.findChild<QToolBar *>();
        QVERIFY(toolbar);
        const auto generalAction = actionWithText(toolbar, OCC::SettingsDialog::tr("General"));
        QVERIFY(generalAction);
        generalAction->trigger();

        const auto page = qobject_cast<OCC::Mac::SwiftUISettingsPage *>(dialog.currentPage());
        QVERIFY(page);
        QVERIFY(!dialog.findChild<OCC::GeneralSettings *>());
        QVERIFY(page->nativeHost());

        // The form brings its own margins, and the window is as tall as the form needs.
        QCOMPARE(dialog.layout()->contentsMargins(), QMargins());
        const auto expectedHeight = std::max(page->heightForWidth(dialog.width()), dialog.minimumHeight());
        QCOMPARE(dialog.height(), std::min(expectedHeight, dialog.screen()->availableGeometry().height()));

        // Qt Widgets pages keep the dialog's margins.
        const auto advancedAction = actionWithText(toolbar, OCC::AdvancedSettings::tr("Advanced"));
        QVERIFY(advancedAction);
        advancedAction->trigger();
        QVERIFY(!dialog.layout()->contentsMargins().isNull());
    }
#endif

    void macApplicationMenuSettingsAction()
    {
        const auto preferencesText = "Preferences...";
        {
            OCC::Mac::ApplicationMenu menu;
            const auto action = menu.settingsAction();
            QVERIFY(action);
            QCOMPARE(action->text(), u"Settings…"_s);
            QCOMPARE(OCC::Mac::ApplicationMenu::settingsText(), u"Settings…"_s);
            QCOMPARE(action->menuRole(), QAction::PreferencesRole);
            QCOMPARE(action->shortcut(), QKeySequence(Qt::CTRL | Qt::Key_Comma));

            QCOMPARE(QCoreApplication::translate("MAC_APPLICATION_MENU", preferencesText), u"Settings…"_s);
            QCOMPARE(QCoreApplication::translate("QMenuBar", preferencesText), u"Settings…"_s);
            QCOMPARE(QCoreApplication::translate("MAC_APPLICATION_MENU", "Quit %1"), u"Quit %1"_s);
            QCOMPARE(QCoreApplication::translate("OtherContext", preferencesText), QString::fromLatin1(preferencesText));

            const auto settingsRequested = QSignalSpy(&menu, &OCC::Mac::ApplicationMenu::settingsRequested);
            action->trigger();
            QCOMPARE(settingsRequested.size(), 1);
        }
        QCOMPARE(QCoreApplication::translate("MAC_APPLICATION_MENU", preferencesText), QString::fromLatin1(preferencesText));
    }
#endif

    void moveFilesToTrashVfsWarningVisibility()
    {
        using namespace Qt::StringLiterals;

        auto palette = _originalPalette;
        palette.setColor(QPalette::Base, Qt::white);
        QApplication::setPalette(palette);

        OCC::SettingsDialog dialog(nullptr);
        const auto moveToTrashSwitch = dialog.findChild<QAbstractButton *>(u"moveFilesToTrashCheckBox"_s);
        const auto banner = dialog.findChild<QWidget *>(u"moveFilesToTrashVfsWarningBanner"_s);
        const auto icon = dialog.findChild<QLabel *>(u"moveFilesToTrashVfsWarningIcon"_s);
        const auto label = dialog.findChild<QLabel *>(u"moveFilesToTrashVfsWarningLabel"_s);

        QVERIFY(moveToTrashSwitch);
        QVERIFY(banner);
        QVERIFY(icon);
        QVERIFY(label);
        QVERIFY(!label->text().isEmpty());

        moveToTrashSwitch->setChecked(true);
        QVERIFY(banner->isHidden());

#ifdef Q_OS_WIN
        QVERIFY(OCC::isVfsPluginAvailable(OCC::Vfs::WindowsCfApi));
        auto syncRoot = QTemporaryDir{};
        QVERIFY(syncRoot.isValid());
        auto account = OCC::Account::create();
        account->setUrl(QUrl(u"https://cloud.example.com"_s));
        account->setDavUser(u"alice"_s);
        const auto credentials = new OCC::DummyCredentials;
        credentials->_user = account->davUser();
        account->setCredentials(credentials);
        const auto accountManager = OCC::AccountManager::instance();
        const auto accountState = accountManager->addAccount(account);
        const auto removeAccount = qScopeGuard([accountManager, accountState] {
            accountManager->removeAccountState(accountState);
        });
        const auto folderMan = OCC::FolderMan::instance();
        auto definition = OCC::FolderDefinition{};
        definition.alias = u"Trash warning test"_s;
        definition.localPath = syncRoot.path() + u'/';
        definition.targetPath = u"/"_s;
        definition.paused = true;
        definition.virtualFilesMode = OCC::Vfs::WindowsCfApi;
        const auto folder = folderMan->addFolder(accountState, definition);
        QVERIFY(folder);
        auto removeFolder = qScopeGuard([folderMan, folder] {
            folderMan->removeFolder(folder);
        });

        QVERIFY(!banner->isHidden());
        const auto lightIcon = icon->pixmap().toImage();
        QVERIFY(!lightIcon.isNull());

        moveToTrashSwitch->setChecked(false);
        QVERIFY(banner->isHidden());

        palette.setColor(QPalette::Base, Qt::black);
        QApplication::setPalette(palette);
        auto themeChange = QEvent(QEvent::ThemeChange);
        QCoreApplication::sendEvent(&dialog, &themeChange);
        QVERIFY(banner->isHidden());

        moveToTrashSwitch->setChecked(true);
        QVERIFY(!banner->isHidden());
        const auto darkIcon = icon->pixmap().toImage();
        QVERIFY(!darkIcon.isNull());
        QVERIFY(darkIcon != lightIcon);

        folderMan->removeFolder(folder);
        removeFolder.dismiss();
        QVERIFY(banner->isHidden());
#endif

        moveToTrashSwitch->setChecked(false);
        QVERIFY(banner->isHidden());
    }
};

QTEST_MAIN(TestSettingsDialog)
#include "testsettingsdialog.moc"
