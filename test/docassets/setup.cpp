/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "setup.h"
#include "configfile.h"
#include "liveprofile.h"
#include "theme.h"
#include "tray/usermodel.h"
#include "wizard/accountwizardcontroller.h"
#include <QDir>
#include <QFile>
#include <QLocale>
#include <QQmlEngine>
#include <QQuickStyle>
#include <QQuickWindow>
#include <QSettings>
#include <QStandardPaths>
#include <QSurfaceFormat>

namespace OCC::DocAssets
{
bool copyEnglishConfiguration(const QString &sourceDirectory, const QString &destinationDirectory)
{
    using namespace Qt::StringLiterals;
    const auto name = Theme::instance()->configFileName();
    const auto destination = QDir(destinationDirectory).filePath(name);
    if (!QFile::copy(QDir(sourceDirectory).filePath(name), destination)) {
        return false;
    }
    auto settings = QSettings(destination, QSettings::IniFormat);
    settings.setValue("language"_L1, u"en"_s);
    // AccountManager can stay inside a rejected group when restoring the next account.
    settings.beginGroup("Accounts"_L1);
    const auto groups = settings.childGroups();
    for (const auto &group : groups) {
        if (!hasAccountUrl(settings, group)) {
            settings.remove(group);
        }
    }
    settings.endGroup();
    settings.sync();
    return settings.status() == QSettings::NoError;
}

bool prepareEnvironment(const QString &configurationDirectory)
{
    if (!ConfigFile::setConfDir(configurationDirectory)) {
        return false;
    }
    QSettings::setDefaultFormat(QSettings::IniFormat);
    QSettings::setPath(QSettings::IniFormat, QSettings::UserScope, configurationDirectory);
    QSettings::setPath(QSettings::IniFormat, QSettings::SystemScope, configurationDirectory);
    QStandardPaths::setTestModeEnabled(true);
    qputenv("QML_DISABLE_DISK_CACHE", "1");
    qputenv("QT_SHADER_CACHE_PATH", configurationDirectory.toUtf8());
    QLocale::setDefault(QLocale(QLocale::English, QLocale::UnitedStates));
    auto format = QSurfaceFormat::defaultFormat();
    format.setOption(QSurfaceFormat::ResetNotification);
    QSurfaceFormat::setDefaultFormat(format);
    QQuickWindow::setTextRenderType(QQuickWindow::NativeTextRendering);
    QQuickStyle::setStyle(QStringLiteral("macOS"));
    return true;
}

void registerWizardTypes()
{
    qmlRegisterUncreatableType<AccountWizardController>("com.nextcloud.desktopclient", 1, 0, "AccountWizardController", "Supplied by the capture runner");
    qmlRegisterSingletonType<Theme>("com.nextcloud.desktopclient", 1, 0, "Theme", [](QQmlEngine *, QJSEngine *) {
        auto *theme = Theme::instance();
        QQmlEngine::setObjectOwnership(theme, QQmlEngine::CppOwnership);
        return theme;
    });
    qmlRegisterSingletonType<UserModel>("com.nextcloud.desktopclient", 1, 0, "UserModel", [](QQmlEngine *, QJSEngine *) {
        auto *model = UserModel::instance();
        QQmlEngine::setObjectOwnership(model, QQmlEngine::CppOwnership);
        return model;
    });
    Theme::instance()->setOverrideServerUrl({});
    Theme::instance()->setForceOverrideServerUrl(false);
    Theme::instance()->setStartLoginFlowAutomatically(false);
}
}
