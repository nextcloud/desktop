/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "generalsettingsmodel.h"

#include "configfile.h"
#include "generalsettings.h"
#include "settingsswitch.h"
#include "theme.h"

#include <QScopeGuard>
#include <QSignalSpy>
#include <QStandardPaths>
#include <QTemporaryDir>
#include <QTest>

using namespace Qt::StringLiterals;
using namespace OCC;

class TestGeneralSettingsModel : public QObject
{
    Q_OBJECT

    QTemporaryDir _configDir;

    static void writeNotificationSettings(bool server, bool chat, bool call, bool quota)
    {
        ConfigFile cfgFile;
        cfgFile.setOptionalServerNotifications(server);
        cfgFile.setShowChatNotifications(chat);
        cfgFile.setShowCallNotifications(call);
        cfgFile.setShowQuotaWarningNotifications(quota);
    }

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
        writeNotificationSettings(true, true, true, true);
        ConfigFile().setMonoIcons(false);
    }

    void readsTheConfiguration()
    {
        writeNotificationSettings(false, true, false, true);
        ConfigFile().setMonoIcons(true);

        const GeneralSettingsModel model;
        QVERIFY(model.monoIcons());
        QVERIFY(!model.serverNotifications());
        QVERIFY(model.chatNotifications());
        QVERIFY(!model.callNotifications());
        QVERIFY(model.quotaWarningNotifications());
        QCOMPARE(model.monoIconsAvailable(), Theme::instance()->monoIconsAvailable());
    }

    void settersWriteTheConfigurationAndNotify_data()
    {
        QTest::addColumn<QByteArray>("property");
        QTest::addColumn<bool>("initial");

        QTest::newRow("mono icons") << "monoIcons"_ba << false;
        QTest::newRow("server notifications") << "serverNotifications"_ba << true;
        QTest::newRow("chat notifications") << "chatNotifications"_ba << true;
        QTest::newRow("call notifications") << "callNotifications"_ba << true;
        QTest::newRow("quota warning notifications") << "quotaWarningNotifications"_ba << true;
    }

    void settersWriteTheConfigurationAndNotify()
    {
        QFETCH(QByteArray, property);
        QFETCH(bool, initial);

        GeneralSettingsModel model;
        const auto metaProperty = model.metaObject()->property(model.metaObject()->indexOfProperty(property.constData()));
        QVERIFY(metaProperty.isValid());
        QVERIFY(metaProperty.isWritable());
        QCOMPARE(metaProperty.read(&model).toBool(), initial);

        QSignalSpy changed(&model, metaProperty.notifySignal());
        QVERIFY(metaProperty.write(&model, !initial));
        QCOMPARE(changed.size(), 1);
        QCOMPARE(metaProperty.read(&model).toBool(), !initial);

        // Writing the same value again is not a change.
        QVERIFY(metaProperty.write(&model, !initial));
        QCOMPARE(changed.size(), 1);

        // A fresh model reads what the setter stored.
        const GeneralSettingsModel reloaded;
        QCOMPARE(metaProperty.read(&reloaded).toBool(), !initial);
    }

    void monoIconsSwitchTheTrayIcons()
    {
        const auto theme = Theme::instance();
        const auto restoreTheme = qScopeGuard([theme, mono = theme->systrayUseMonoIcons()] {
            theme->setSystrayUseMonoIcons(mono);
        });

        GeneralSettingsModel model;
        model.setMonoIcons(true);
        QVERIFY(theme->systrayUseMonoIcons());
        QVERIFY(ConfigFile().monoIcons());
        model.setMonoIcons(false);
        QVERIFY(!theme->systrayUseMonoIcons());
        QVERIFY(!ConfigFile().monoIcons());
    }

    void reloadNotifiesOnlyChangedValues()
    {
        GeneralSettingsModel model;
        QSignalSpy serverChanged(&model, &GeneralSettingsModel::serverNotificationsChanged);
        QSignalSpy chatChanged(&model, &GeneralSettingsModel::chatNotificationsChanged);
        QSignalSpy monoIconsChanged(&model, &GeneralSettingsModel::monoIconsChanged);

        model.reload();
        QCOMPARE(serverChanged.size(), 0);

        // E.g. the account wizard changes the configuration behind the model's back.
        writeNotificationSettings(false, true, true, true);
        model.reload();
        QCOMPARE(serverChanged.size(), 1);
        QCOMPARE(chatChanged.size(), 0);
        QCOMPARE(monoIconsChanged.size(), 0);
        QVERIFY(!model.serverNotifications());
    }

    void fileProviderModeConfirmationTexts()
    {
        const GeneralSettingsModel model;
        if (!model.fileProviderAvailable()) {
            QVERIFY(!model.fileProviderModeEnabled());
            QVERIFY(!model.fileProviderEditable());
            QVERIFY(model.fileProviderManagedText().isEmpty());
        }

        const auto enable = model.fileProviderModeConfirmation(true);
        QCOMPARE(enable.title, GeneralSettings::tr("Enable File Provider?"));
        QCOMPARE(enable.acceptButton, GeneralSettings::tr("Enable File Provider"));
        QCOMPARE(enable.cancelButton, GeneralSettings::tr("Cancel"));
        // Without classic sync folders there are no connections to warn about.
        QCOMPARE(enable.text,
                 GeneralSettings::tr("File Provider will be enabled for all accounts. Your files will appear in Finder under the \"Locations\" section. "
                                     "Accounts added later will also be set up as File Providers."));

        const auto disable = model.fileProviderModeConfirmation(false);
        QCOMPARE(disable.title, GeneralSettings::tr("Disable File Provider?"));
        QCOMPARE(disable.acceptButton, GeneralSettings::tr("Disable File Provider"));
        QVERIFY(disable.text.contains(u"\n\n"_s));
    }

    void launchOnStartupApprovalTextNamesTheApplication()
    {
        QVERIFY(!GeneralSettingsModel::launchOnStartupApprovalTitle().isEmpty());
        QVERIFY(GeneralSettingsModel::launchOnStartupApprovalText().contains(Theme::instance()->appNameGUI()));
    }

    void qtPageShowsAndChangesTheModel()
    {
        GeneralSettings page;
        const auto model = page.findChild<GeneralSettingsModel *>();
        const auto serverSwitch = page.findChild<SettingsSwitch *>(u"serverNotificationsCheckBox"_s);
        const auto chatSwitch = page.findChild<SettingsSwitch *>(u"chatNotificationsCheckBox"_s);
        QVERIFY(model);
        QVERIFY(serverSwitch);
        QVERIFY(chatSwitch);
        QVERIFY(serverSwitch->isChecked());
        QVERIFY(chatSwitch->isEnabled());

        // A change of the model, e.g. from the SwiftUI page, shows on the Qt page.
        model->setServerNotifications(false);
        QVERIFY(!serverSwitch->isChecked());
        QVERIFY(!chatSwitch->isEnabled());

        // A click on the Qt page changes the model and the configuration.
        serverSwitch->click();
        QVERIFY(model->serverNotifications());
        QVERIFY(ConfigFile().optionalServerNotifications());
        QVERIFY(chatSwitch->isEnabled());

        chatSwitch->click();
        QVERIFY(!model->chatNotifications());
        QVERIFY(!ConfigFile().showChatNotifications());
        QVERIFY(!chatSwitch->isChecked());
    }
};

QTEST_MAIN(TestGeneralSettingsModel)
#include "testgeneralsettingsmodel.moc"
