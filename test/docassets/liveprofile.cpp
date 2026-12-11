/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "liveprofile.h"

#include "account.h"
#include "creds/abstractcredentials.h"
#include "theme.h"

#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QSettings>

namespace OCC::DocAssets
{
namespace
{
QString normalizedServer(const QUrl &url)
{
    auto normalized = url.adjusted(QUrl::RemoveQuery | QUrl::RemoveFragment | QUrl::StripTrailingSlash);
    normalized.setUserName({});
    normalized.setPassword({});
    return normalized.toString(QUrl::FullyEncoded);
}
}

bool hasAccountUrl(const QSettings &accounts, const QString &group)
{
    using namespace Qt::StringLiterals;
    return accounts.value(group + u"/url"_s).isValid();
}

std::optional<LiveProfile> liveProfileFromConfig(const QString &configPath, QString *error)
{
    error->clear();
    if (!QFileInfo(configPath).isFile()) {
        *error = QStringLiteral("No NextcloudDev account configuration found. Sign in to the test server in NextcloudDev first.");
        return std::nullopt;
    }
    using namespace Qt::StringLiterals;
    auto file = QFile(configPath);
    if (!file.open(QIODevice::ReadOnly)) {
        *error = u"Cannot read the NextcloudDev configuration: %1"_s.arg(file.errorString());
        return std::nullopt;
    }
    file.close();
    auto settings = QSettings(configPath, QSettings::IniFormat);
    settings.beginGroup("Accounts"_L1);
    const auto groups = settings.childGroups();
    if (settings.status() != QSettings::NoError) {
        *error = u"Cannot load the NextcloudDev account settings."_s;
        return std::nullopt;
    }
    auto accounts = QStringList{};
    for (const auto &group : groups) {
        if (hasAccountUrl(settings, group)) {
            accounts.append(group);
        }
    }
    if (accounts.size() != 1) {
        *error = u"NextcloudDev must have exactly one configured test account for capture. Found %1 account(s) in %2 groups."_s
                     .arg(accounts.size())
                     .arg(groups.size());
        return std::nullopt;
    }
    settings.beginGroup(accounts.constFirst());
    auto profile = LiveProfile{
        QFileInfo(configPath).absolutePath(),
        settings.value(QStringLiteral("url")).toUrl(),
        settings.value(QStringLiteral("dav_user"), settings.value(QStringLiteral("user"))).toString(),
        QStringLiteral("Nextcloud"),
        {},
    };
    if (!profile.serverUrl.isValid() || profile.serverUrl.host().isEmpty()
        || (profile.serverUrl.scheme() != QStringLiteral("https") && profile.serverUrl.scheme() != QStringLiteral("http")) || profile.user.isEmpty()) {
        *error = QStringLiteral("The NextcloudDev account configuration has no valid server URL or user ID.");
        return std::nullopt;
    }
    return profile;
}

std::optional<LiveProfile> savedDevProfile(QString *error)
{
    if (Theme::instance()->configFileName() != QStringLiteral("nextclouddev.cfg")) {
        *error = QStringLiteral("Build the capture target with the NextcloudDev branding to reuse its configuration and Keychain login.");
        return std::nullopt;
    }
    const auto sandboxConfig =
        QDir::home().filePath(QStringLiteral("Library/Containers/com.nextcloud.desktopclient/Data/Library/Preferences/NextcloudDev/nextclouddev.cfg"));
    const auto nativeConfig = QDir::home().filePath(QStringLiteral("Library/Preferences/NextcloudDev/nextclouddev.cfg"));
    // Never silently choose between two saved profiles.
    if (QFileInfo::exists(sandboxConfig) && QFileInfo::exists(nativeConfig)) {
        *error = QStringLiteral("Two NextcloudDev configurations exist. Resolve the duplicate profiles before capturing.");
        return std::nullopt;
    }
    return liveProfileFromConfig(QFileInfo::exists(sandboxConfig) ? sandboxConfig : nativeConfig, error);
}

bool accountMatchesProfile(const Account *account, const LiveProfile &profile, QString *error)
{
    error->clear();
    if (!account) {
        *error = QStringLiteral("The capture profile did not restore an account");
        return false;
    }
    if (normalizedServer(account->url()) != normalizedServer(profile.serverUrl)) {
        *error =
            QStringLiteral("Capture account server mismatch: expected %1, got %2").arg(normalizedServer(profile.serverUrl), normalizedServer(account->url()));
        return false;
    }
    const auto credentialsUser = account->credentials() ? account->credentials()->user() : QString{};
    if (account->davUser() != profile.user && credentialsUser != profile.user) {
        *error = QStringLiteral("Capture account user mismatch: expected %1, got %2")
                     .arg(profile.user, credentialsUser.isEmpty() ? account->davUser() : credentialsUser);
        return false;
    }
    return true;
}

bool scenarioUsesLiveProfile(const QString &scenario)
{
    return !scenario.startsWith(QStringLiteral("wizard-"));
}
}
