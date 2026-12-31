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
#include "folderman.h"
#include "ignorelisteditor.h"
#include "syncenginetestutils.h"
#include "systray.h"

#include <QAbstractButton>
#include <QAction>
#include <QApplication>
#include <QContextMenuEvent>
#include <QFile>
#include <QFrame>
#include <QGroupBox>
#include <QLabel>
#include <QMenu>
#include <QPointer>
#include <QScopeGuard>
#include <QScrollArea>
#include <QSignalSpy>
#include <QStandardPaths>
#include <QTableWidget>
#include <QTemporaryDir>
#include <QTest>
#include <QToolBar>
#include <QTreeView>

#include <algorithm>
#include <memory>

class TestSettingsDialog : public QObject
{
    Q_OBJECT

    QTemporaryDir _configDir;
    QPalette _originalPalette;

    static OCC::AccountPtr offlineAccount()
    {
        using namespace Qt::StringLiterals;

        const auto network = new FakeQNAM({});
        network->setOverride([network](QNetworkAccessManager::Operation operation, const QNetworkRequest &request, QIODevice *) {
            return new FakeErrorReply(operation, request, network, 503);
        });
        const auto credentials = new FakeCredentials(network);
        credentials->setUserName(u"alice"_s);

        const auto account = OCC::Account::create();
        account->setUrl(QUrl(u"https://example.invalid"_s));
        account->setDavUser(credentials->user());
        account->setCredentials(credentials);
        return account;
    }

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
        const auto panel = dialog.findChild<QGroupBox *>(QStringLiteral("generalGroupBox"));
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
        const auto panel = dialog.findChild<QGroupBox *>(QStringLiteral("generalGroupBox"));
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
            const auto reopenedPanel = reopened.findChild<QGroupBox *>(QStringLiteral("generalGroupBox"));
            QVERIFY(reopenedPanel);
            QCOMPARE(reopenedPanel->palette().color(QPalette::Window), expected);
        }
    }

    void addAccountActionFollowsAccountsAndOpensWizard()
    {
        auto *const accountManager = OCC::AccountManager::instance();
        QVERIFY(accountManager->accounts().isEmpty());

        const auto accountState = accountManager->addAccount(offlineAccount());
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

    void folderExclusionLinkOpensGlobalEditorAndPreservesEdits()
    {
        using namespace Qt::StringLiterals;

        QTemporaryDir syncRoot;
        QVERIFY(syncRoot.isValid());
        QFile rules(syncRoot.filePath(u".sync-exclude.lst"_s));
        QVERIFY(rules.open(QIODevice::WriteOnly));
        QCOMPARE(rules.write("*.bak\n"), 6);
        rules.close();

        const auto manager = OCC::AccountManager::instance();
        const auto state = manager->addAccount(offlineAccount());
        const auto removeAccount = qScopeGuard([&] {
            manager->removeAccountState(state);
        });
        OCC::FolderDefinition definition;
        definition.alias = u"Documents"_s;
        definition.localPath = syncRoot.path() + u'/';
        definition.targetPath = u"/"_s;
        definition.paused = true;
        const auto folders = OCC::FolderMan::instance();
        const auto folder = folders->addFolder(state, definition);
        QVERIFY(folder);
        const auto removeFolder = qScopeGuard([&] {
            folders->removeFolder(folder);
        });

        auto settings = std::make_unique<OCC::SettingsDialog>(nullptr);
        settings->show();
        settings->showAccount(state);
        const auto tree = settings->currentPage()->findChild<QTreeView *>(u"_folderList"_s);
        QVERIFY(tree);
        const auto position = tree->visualRect(tree->model()->index(0, 0)).center();
        QContextMenuEvent contextMenu(QContextMenuEvent::Mouse, position, tree->viewport()->mapToGlobal(position));
        QApplication::sendEvent(tree->viewport(), &contextMenu);
        const auto menu = qobject_cast<QMenu *>(QApplication::activePopupWidget());
        QVERIFY(menu);
        const auto actions = menu->actions();
        const auto edit = std::ranges::find(actions, OCC::AccountSettings::tr("Edit Ignored Files"), &QAction::text);
        QVERIFY(edit != actions.end());
        menu->setActiveAction(*edit);
        QTest::keyClick(menu, Qt::Key_Return);

        QPointer<OCC::IgnoreListEditor> editor = qobject_cast<OCC::IgnoreListEditor *>(QApplication::activeModalWidget());
        QVERIFY(editor && editor->isVisible());
        const auto table = editor->findChild<QTableWidget *>();
        const auto removeAll = editor->findChild<QAbstractButton *>(u"removeAllPushButton"_s);
        QVERIFY(table && removeAll);
        QCOMPARE(table->rowCount(), 1);
        removeAll->click();
        QCOMPARE(table->rowCount(), 0);

        const auto link = editor->findChild<QLabel *>(u"ignorePatternsDescription"_s);
        QVERIFY(link);
        link->setFocus(Qt::TabFocusReason);
        if (!link->hasSelectedText()) {
            QTest::keyClick(link, Qt::Key_Tab);
        }
        QTest::keyClick(link, Qt::Key_Return);
        const auto global = qobject_cast<OCC::IgnoreListEditor *>(QApplication::activeModalWidget());
        QVERIFY(global && global != editor.data() && global->isVisible());
        QCOMPARE(global->parentWidget(), editor.data());
        const auto globalControls = global->findChild<QWidget *>(u"globalIgnoreSettingsPanelContents"_s);
        QVERIFY(globalControls && globalControls->isVisible());

        QTest::keyClick(global, Qt::Key_Escape);
        QTRY_COMPARE(QApplication::activeModalWidget(), editor.data());
        QCOMPARE(table->rowCount(), 0);
        QVERIFY(rules.open(QIODevice::ReadOnly));
        QCOMPARE(rules.readAll(), "*.bak\n"_ba);
        settings.reset();
        QVERIFY(editor.isNull());
    }

    void openFolderMenuClosesWhenPauseStateChanges()
    {
        using namespace Qt::StringLiterals;

        QTemporaryDir syncRoot;
        QVERIFY(syncRoot.isValid());
        const auto manager = OCC::AccountManager::instance();
        const auto state = manager->addAccount(offlineAccount());
        QVERIFY(state);
        const auto removeAccount = qScopeGuard([manager, state] {
            manager->removeAccountState(state);
        });

        OCC::FolderDefinition definition;
        definition.alias = u"Documents"_s;
        definition.localPath = OCC::FolderDefinition::prepareLocalPath(syncRoot.path());
        definition.targetPath = u"/"_s;
        definition.paused = true;
        definition.virtualFilesMode = OCC::Vfs::Off;
        const auto folders = OCC::FolderMan::instance();
        const auto folder = folders->addFolder(state, definition);
        QVERIFY(folder);
        const auto removeFolder = qScopeGuard([folders, folder] {
            folders->removeFolder(folder);
        });

        OCC::SettingsDialog settings(nullptr);
        settings.show();
        settings.showAccount(state);
        const auto tree = settings.currentPage()->findChild<QTreeView *>(u"_folderList"_s);
        QVERIFY(tree);
        const auto rootRow = tree->model()->index(0, 0);
        QVERIFY(rootRow.isValid());
        const auto rowRect = tree->visualRect(rootRow);
        QVERIFY(!rowRect.isEmpty());
        const auto position = rowRect.center();
        const auto openMenu = [tree, position] {
            QContextMenuEvent contextMenu(QContextMenuEvent::Mouse, position, tree->viewport()->mapToGlobal(position));
            QApplication::sendEvent(tree->viewport(), &contextMenu);
            return QPointer<QMenu>(qobject_cast<QMenu *>(QApplication::activePopupWidget()));
        };
        const auto hasAction = [](const QMenu *menu, const QString &text) {
            const auto actions = menu->actions();
            return std::ranges::find(actions, text, &QAction::text) != actions.end();
        };
        const auto resumeText = OCC::AccountSettings::tr("Resume sync");
        const auto pauseText = OCC::AccountSettings::tr("Pause sync");
        const auto forceText = OCC::AccountSettings::tr("Force sync now");

        const auto pausedMenu = openMenu();
        QVERIFY(pausedMenu && pausedMenu->isVisible());
        QVERIFY(hasAction(pausedMenu, resumeText));
        QVERIFY(!hasAction(pausedMenu, forceText));

        folder->setSyncPaused(false);
        QVERIFY(!pausedMenu || !pausedMenu->isVisible());

        const auto unpausedMenu = openMenu();
        QVERIFY(unpausedMenu && unpausedMenu->isVisible());
        QVERIFY(hasAction(unpausedMenu, pauseText));
        QVERIFY(!hasAction(unpausedMenu, resumeText));
        QVERIFY(hasAction(unpausedMenu, forceText));

        folder->setSyncPaused(true);
        QVERIFY(!unpausedMenu || !unpausedMenu->isVisible());

        const auto reopenedMenu = openMenu();
        QVERIFY(reopenedMenu && reopenedMenu->isVisible());
        QVERIFY(hasAction(reopenedMenu, resumeText));
        QVERIFY(!hasAction(reopenedMenu, forceText));
    }

    void autostartLinuxNote()
    {
        using namespace Qt::StringLiterals;

        OCC::SettingsDialog dialog(nullptr);
        const auto autostartSwitch = dialog.findChild<QAbstractButton *>(u"autostartCheckBox"_s);
        const auto banner = dialog.findChild<QWidget *>(u"autostartLinuxNoteBanner"_s);
        const auto icon = dialog.findChild<QLabel *>(u"autostartLinuxNoteIcon"_s);
        const auto note = dialog.findChild<QLabel *>(u"autostartLinuxNoteLabel"_s);
        QVERIFY(autostartSwitch);
        QVERIFY(banner);
        QVERIFY(icon);
        QVERIFY(note);

        autostartSwitch->setChecked(true);
        QVERIFY(banner->isHidden());

        autostartSwitch->setChecked(false);
#ifdef Q_OS_LINUX
        QVERIFY(!banner->isHidden());
        QVERIFY(!icon->pixmap().isNull());
        QVERIFY(note->openExternalLinks());
        QVERIFY(note->text().contains(u"/desktop/autostart.html\""_s));
#else
        QVERIFY(banner->isHidden());
#endif
    }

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
        const auto accountManager = OCC::AccountManager::instance();
        const auto accountState = accountManager->addAccount(offlineAccount());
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
