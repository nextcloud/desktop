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

#include <QAbstractButton>
#include <QAction>
#include <QApplication>
#include <QComboBox>
#include <QFrame>
#include <QGroupBox>
#include <QLabel>
#include <QLocale>
#include <QScopeGuard>
#include <QScrollArea>
#include <QSignalSpy>
#include <QStandardPaths>
#include <QTemporaryDir>
#include <QTest>
#include <QToolBar>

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
    void languageSelectionIsStored()
    {
        using namespace Qt::StringLiterals;

        OCC::ConfigFile().setLanguage({});
        const auto resetLanguage = qScopeGuard([] {
            OCC::ConfigFile().setLanguage({});
        });

        OCC::SettingsDialog dialog(nullptr);
        const auto comboBox = dialog.findChild<QComboBox *>(u"languageComboBox"_s);
        const auto label = dialog.findChild<QLabel *>(u"languageLabel"_s);
        const auto restartNotice = dialog.findChild<QLabel *>(u"languageRestartLabel"_s);
        QVERIFY(comboBox);
        QVERIFY(label);
        QVERIFY(restartNotice);
        QCOMPARE(label->buddy(), comboBox);
        QCOMPARE(comboBox->currentIndex(), 0);
        QVERIFY(comboBox->currentData().toString().isEmpty());
        QVERIFY(restartNotice->isHidden());

        const auto englishIndex = comboBox->findData(u"en"_s);
        QVERIFY(englishIndex > 0);
        comboBox->setCurrentIndex(englishIndex);
        QCOMPARE(OCC::ConfigFile().language(), u"en"_s);
        QVERIFY(!restartNotice->isHidden());
        QVERIFY(!restartNotice->text().isEmpty());

        comboBox->setCurrentIndex(0);
        QVERIFY(OCC::ConfigFile().language().isEmpty());
        QVERIFY(restartNotice->isHidden());
    }

    void languageSelectionShowsConfiguredLanguage_data()
    {
        using namespace Qt::StringLiterals;

        QTest::addColumn<QString>("configured");
        QTest::addColumn<QString>("displayName");

        QTest::newRow("shipped") << u"en"_s << QLocale(u"en"_s).nativeLanguageName();
        QTest::newRow("unknown") << u"xx"_s << u"xx"_s;
    }

    void languageSelectionShowsConfiguredLanguage()
    {
        using namespace Qt::StringLiterals;

        QFETCH(QString, configured);
        QFETCH(QString, displayName);

        OCC::ConfigFile().setLanguage(configured);
        const auto resetLanguage = qScopeGuard([] {
            OCC::ConfigFile().setLanguage({});
        });

        OCC::SettingsDialog dialog(nullptr);
        const auto comboBox = dialog.findChild<QComboBox *>(u"languageComboBox"_s);
        const auto restartNotice = dialog.findChild<QLabel *>(u"languageRestartLabel"_s);
        QVERIFY(comboBox);
        QVERIFY(restartNotice);
        QCOMPARE(comboBox->currentData().toString(), configured);
        QCOMPARE(comboBox->currentText(), displayName);
        QVERIFY(restartNotice->isHidden());
        QCOMPARE(OCC::ConfigFile().language(), configured);
    }
};

QTEST_MAIN(TestSettingsDialog)
#include "testsettingsdialog.moc"
