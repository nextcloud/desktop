/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "generalsettingsmodel.h"

#include "accountmanager.h"
#include "common/utility.h"
#include "config.h"
#include "configfile.h"
// The texts below keep the GeneralSettings translation context, which has their translations.
#include "generalsettings.h"
#include "theme.h"

#ifdef BUILD_FILE_PROVIDER_MODULE
#include "account.h"
#include "accountstate.h"
#include "folder.h"
#include "folderman.h"
#include "macOS/fileprovider.h"
#include "macOS/fileprovidersettingscontroller.h"
#endif

#include <QStringList>

namespace OCC
{

GeneralSettingsModel::GeneralSettingsModel(QObject *parent)
    : QObject(parent)
    , _launchOnStartupEditable(!Utility::hasSystemLaunchOnStartup(Theme::instance()->appName()))
{
    reload();

    // accountAdded means the wizard was finished and the wizard might change some options.
    connect(AccountManager::instance(), &AccountManager::accountAdded, this, &GeneralSettingsModel::reload);

#ifdef BUILD_FILE_PROVIDER_MODULE
    if (fileProviderAvailable()) {
        const auto fpSettingsController = Mac::FileProviderSettingsController::instance();
        connect(fpSettingsController, &Mac::FileProviderSettingsController::fileProviderModeEnabledChanged, this, &GeneralSettingsModel::reload);
        connect(fpSettingsController, &Mac::FileProviderSettingsController::operationInProgressChanged, this, &GeneralSettingsModel::reload);
    }
#endif
}

bool GeneralSettingsModel::launchOnStartup() const
{
    return _launchOnStartup;
}

bool GeneralSettingsModel::launchOnStartupEditable() const
{
    return _launchOnStartupEditable;
}

bool GeneralSettingsModel::monoIconsAvailable() const
{
    return Theme::instance()->monoIconsAvailable();
}

bool GeneralSettingsModel::monoIcons() const
{
    return _monoIcons;
}

bool GeneralSettingsModel::serverNotifications() const
{
    return _serverNotifications;
}

bool GeneralSettingsModel::chatNotifications() const
{
    return _chatNotifications;
}

bool GeneralSettingsModel::callNotifications() const
{
    return _callNotifications;
}

bool GeneralSettingsModel::quotaWarningNotifications() const
{
    return _quotaWarningNotifications;
}

bool GeneralSettingsModel::fileProviderAvailable() const
{
#ifdef BUILD_FILE_PROVIDER_MODULE
    // Unavailable on macOS 13 Ventura and with branding that bans virtual files.
    return Mac::FileProvider::available() && !Theme::instance()->disableVirtualFilesSyncFolder();
#else
    return false;
#endif
}

bool GeneralSettingsModel::fileProviderModeEnabled() const
{
    return _fileProviderModeEnabled;
}

bool GeneralSettingsModel::fileProviderEditable() const
{
    return _fileProviderEditable;
}

QString GeneralSettingsModel::fileProviderManagedText() const
{
    return _fileProviderManagedText;
}

void GeneralSettingsModel::reload()
{
    const auto appName = Theme::instance()->appName();
    update(_launchOnStartup,
           _launchOnStartupEditable ? Utility::hasLaunchOnStartup(appName) : Utility::hasSystemLaunchOnStartup(appName),
           &GeneralSettingsModel::launchOnStartupChanged);

    const ConfigFile cfgFile;
    update(_monoIcons, cfgFile.monoIcons(), &GeneralSettingsModel::monoIconsChanged);
    update(_serverNotifications, cfgFile.optionalServerNotifications(), &GeneralSettingsModel::serverNotificationsChanged);
    update(_chatNotifications, cfgFile.showChatNotifications(), &GeneralSettingsModel::chatNotificationsChanged);
    update(_callNotifications, cfgFile.showCallNotifications(), &GeneralSettingsModel::callNotificationsChanged);
    update(_quotaWarningNotifications, cfgFile.showQuotaWarningNotifications(), &GeneralSettingsModel::quotaWarningNotificationsChanged);

#ifdef BUILD_FILE_PROVIDER_MODULE
    if (fileProviderAvailable()) {
        const auto fpSettingsController = Mac::FileProviderSettingsController::instance();
        const auto managedVfs = cfgFile.managedVirtualFilesMode();
        const auto enforcedOff = managedVfs.isEnforced && !managedVfs.enabled;
        const auto modeEnabled = fpSettingsController->fileProviderModeEnabled();
        const auto editable = !fpSettingsController->isOperationInProgress() && !enforcedOff;
        const auto managedText = enforcedOff ? cfgFile.sourceLabel(QStringLiteral("virtualFilesMode")) : QString();
        if (modeEnabled != _fileProviderModeEnabled || editable != _fileProviderEditable || managedText != _fileProviderManagedText) {
            _fileProviderModeEnabled = modeEnabled;
            _fileProviderEditable = editable;
            _fileProviderManagedText = managedText;
            Q_EMIT fileProviderChanged();
        }
    }
#endif
}

void GeneralSettingsModel::setLaunchOnStartup(bool enable)
{
    const auto theme = Theme::instance();
    if (!_launchOnStartupEditable) {
        return;
    }
    if (const auto currentState = Utility::hasLaunchOnStartup(theme->appName()); enable == currentState) {
        update(_launchOnStartup, currentState, &GeneralSettingsModel::launchOnStartupChanged);
        return;
    }

    Utility::setLaunchOnStartup(theme->appName(), theme->appNameGUI(), enable);

    const auto actualState = Utility::hasLaunchOnStartup(theme->appName());
    ConfigFile().setLaunchOnSystemStartup(actualState);
    update(_launchOnStartup, actualState, &GeneralSettingsModel::launchOnStartupChanged);

    if (enable && Utility::launchOnStartupRequiresApproval()) {
        Q_EMIT launchOnStartupApprovalRequired();
    }
}

void GeneralSettingsModel::setMonoIcons(bool enable)
{
    Theme::instance()->setSystrayUseMonoIcons(enable);
    ConfigFile().setMonoIcons(enable);
    update(_monoIcons, enable, &GeneralSettingsModel::monoIconsChanged);
}

void GeneralSettingsModel::setServerNotifications(bool enable)
{
    ConfigFile().setOptionalServerNotifications(enable);
    update(_serverNotifications, enable, &GeneralSettingsModel::serverNotificationsChanged);
}

void GeneralSettingsModel::setChatNotifications(bool enable)
{
    ConfigFile().setShowChatNotifications(enable);
    update(_chatNotifications, enable, &GeneralSettingsModel::chatNotificationsChanged);
}

void GeneralSettingsModel::setCallNotifications(bool enable)
{
    ConfigFile().setShowCallNotifications(enable);
    update(_callNotifications, enable, &GeneralSettingsModel::callNotificationsChanged);
}

void GeneralSettingsModel::setQuotaWarningNotifications(bool enable)
{
    ConfigFile().setShowQuotaWarningNotifications(enable);
    update(_quotaWarningNotifications, enable, &GeneralSettingsModel::quotaWarningNotificationsChanged);
}

GeneralSettingsModel::Confirmation GeneralSettingsModel::fileProviderModeConfirmation(bool enable) const
{
    if (!enable) {
        return {
            GeneralSettings::tr("Disable File Provider?"),
            GeneralSettings::tr(
                "File Provider will be turned off for all accounts, and your files will no longer be available in Finder under the \"Locations\" section.")
                + QStringLiteral("\n\n")
                + GeneralSettings::tr("Items that were not uploaded yet will be preserved and shown to you. Classic sync folders are not set up again "
                                      "automatically — you can add folder sync connections afterwards in each account's settings."),
            GeneralSettings::tr("Disable File Provider"),
            GeneralSettings::tr("Cancel"),
        };
    }

    // Gather the accounts whose classic sync folder connections enabling would discard.
    QStringList accountsWithClassicFolders;
#ifdef BUILD_FILE_PROVIDER_MODULE
    if (const auto folderMan = FolderMan::instance()) {
        const auto folderMap = folderMan->map();
        for (const auto folder : folderMap) {
            const auto accountState = folder->accountState();
            const auto account = accountState ? accountState->account() : nullptr;
            const auto accountName = account ? account->userIdAtHostWithPort() : GeneralSettings::tr("Unknown account");
            if (!accountsWithClassicFolders.contains(accountName)) {
                accountsWithClassicFolders.append(accountName);
            }
        }
    }
#endif

    auto text = GeneralSettings::tr(
        "File Provider will be enabled for all accounts. Your files will appear in Finder under the \"Locations\" section. Accounts added later will also be "
        "set up as File Providers.");

    if (!accountsWithClassicFolders.isEmpty()) {
        QStringList accountLines;
        for (const auto &accountName : std::as_const(accountsWithClassicFolders)) {
            accountLines.append(QStringLiteral("• ") + accountName);
        }

        text += QStringLiteral("\n\n") + GeneralSettings::tr("This removes classic sync folder connections from the following accounts:")
            + QStringLiteral("\n\n") + accountLines.join(QStringLiteral("\n")) + QStringLiteral("\n\n")
            + GeneralSettings::tr(
                    "Synced files stay on your computer, but they will no longer be kept up to date and settings such as selective sync are discarded.");
    }

    return {
        GeneralSettings::tr("Enable File Provider?"),
        text,
        GeneralSettings::tr("Enable File Provider"),
        GeneralSettings::tr("Cancel"),
    };
}

void GeneralSettingsModel::setFileProviderModeEnabled(bool enable)
{
#ifdef BUILD_FILE_PROVIDER_MODULE
    if (fileProviderAvailable()) {
        Mac::FileProviderSettingsController::instance()->setFileProviderModeEnabled(enable);
    }
#else
    Q_UNUSED(enable)
#endif
}

QString GeneralSettingsModel::launchOnStartupApprovalTitle()
{
    return GeneralSettings::tr("Login Item Requires Approval");
}

QString GeneralSettingsModel::launchOnStartupApprovalText()
{
    //: %1 is the application name, e.g. Nextcloud
    return GeneralSettings::tr(
               "The login item has been registered but needs your approval to become active. "
               "Please open System Settings → General → Login Items and enable %1 there.")
        .arg(Theme::instance()->appNameGUI());
}

void GeneralSettingsModel::update(bool &member, bool value, void (GeneralSettingsModel::*changed)())
{
    if (member == value) {
        return;
    }
    member = value;
    Q_EMIT(this->*changed)();
}

} // namespace OCC
