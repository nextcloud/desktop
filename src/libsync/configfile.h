/*
 * SPDX-FileCopyrightText: 2018 Nextcloud GmbH and Nextcloud contributors
 * SPDX-FileCopyrightText: 2014 ownCloud GmbH
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#ifndef CONFIGFILE_H
#define CONFIGFILE_H

#include "owncloudlib.h"
#include "settings/managedproxysettings.h"
#include "settings/managedsettings.h"
#include <QSettings>
#include <QSharedPointer>
#include <QString>
#include <QVariant>
#include <QVersionNumber>
#include <chrono>
#include <functional>
#include <memory>
#include <vector>

class QWidget;
class QWindow;
class QHeaderView;
class ExcludedFiles;

namespace OCC {

class AbstractCredentials;
class Migration;
struct ServerManagedSettings;

// Managed virtual files mode resolved from the settings hierarchy.
// enabled is true when the resolved mode is a virtual files mode, false when it is off.
struct ManagedVirtualFilesMode {
    bool isManaged = false;
    bool isEnforced = false;
    bool enabled = false;
};

/**
 * @brief The ConfigFile class
 * @ingroup libsync
 */
class OWNCLOUDSYNC_EXPORT ConfigFile
{
public:
    ConfigFile();

    enum Scope { UserScope,
        SystemScope, LegacyScope };

    [[nodiscard]] QString configPath() const;
    [[nodiscard]] QString configFile() const;
    [[nodiscard]] QString excludeFile(Scope scope) const;
    static QString excludeFileFromSystem(); // doesn't access config dir

    void cleanUpdaterConfiguration();
    /** Path of the log msiexec writes while installing an update (Windows). */
    [[nodiscard]] QString msiLogFilePath() const;
    void cleanupGlobalNetworkConfiguration();

    /**
     * Creates a backup of any given fileName in the config folder
     *
     * Returns the path of the new backup.
     */
    [[nodiscard]] QString backup(const QString &fileName) const;
    /**
     * Display warning with a list of the config files that were backed up
     */
    [[nodiscard]] bool showConfigBackupWarning() const;

    bool exists();

    [[nodiscard]] QString defaultConnectionGroupName() const;

    // the certs do not depend on a connection.
    QByteArray caCerts();
    void setCaCerts(const QByteArray &);

    bool passwordStorageAllowed(const QString &name = QString());

    /* Server poll interval in milliseconds */
    [[nodiscard]] std::chrono::milliseconds remotePollInterval(const QString &connectionGroup = QString()) const;
    /* Set poll interval. Value in milliseconds has to be larger than 5000 */
    void setRemotePollInterval(std::chrono::milliseconds interval, const QString &connectionGroupName = QString());

    /* Interval to check for new notifications */
    [[nodiscard]] std::chrono::milliseconds notificationRefreshInterval(const QString &connectionGroup = QString()) const;

    /* Force sync interval, in milliseconds */
    [[nodiscard]] std::chrono::milliseconds forceSyncInterval(const QString &connectionGroup = QString()) const;

    /**
     * Interval in milliseconds within which full local discovery is required
     *
     * Use -1 to disable regular full local discoveries.
     */
    [[nodiscard]] std::chrono::milliseconds fullLocalDiscoveryInterval() const;

    [[nodiscard]] bool monoIcons() const;
    void setMonoIcons(bool);

    [[nodiscard]] bool promptDeleteFiles() const;
    void setPromptDeleteFiles(bool promptDeleteFiles);

    [[nodiscard]] int deleteFilesThreshold() const;
    void setDeleteFilesThreshold(int thresholdValue);

    [[nodiscard]] bool automaticLogDir() const;
    void setAutomaticLogDir(bool enabled);

    [[nodiscard]] QString logDir() const;
    void setLogDir(const QString &dir);

    [[nodiscard]] bool logDebug() const;
    void setLogDebug(bool enabled);

    [[nodiscard]] int logExpire() const;
    void setLogExpire(int hours);

    [[nodiscard]] bool logFlush() const;
    void setLogFlush(bool enabled);

    // Whether experimental UI options should be shown
    [[nodiscard]] bool showExperimentalOptions() const;

    // proxy settings
    void setProxyType(int proxyType,
        const QString &host = QString(),
        int port = 0, bool needsAuth = false,
        const QString &user = QString(),
        const QString &pass = QString());

    [[nodiscard]] int proxyType() const;
    [[nodiscard]] QString proxyHostName() const;
    [[nodiscard]] int proxyPort() const;

    // Proxy type, host and port resolved together from the settings hierarchy.
    [[nodiscard]] ManagedProxySettings managedProxySettings() const;
    // Server values apply only to the account that supplied them.
    [[nodiscard]] ManagedProxySettings managedProxySettings(const ServerManagedSettings &accountServerSettings) const;

    // Virtual files mode resolved from the settings hierarchy.
    [[nodiscard]] ManagedVirtualFilesMode managedVirtualFilesMode() const;
    // Server values apply only to the supplying account.
    [[nodiscard]] ManagedVirtualFilesMode managedVirtualFilesMode(const ServerManagedSettings &accountServerSettings) const;
    [[nodiscard]] bool proxyNeedsAuth() const;
    [[nodiscard]] QString proxyUser() const;
    [[nodiscard]] QString proxyPassword() const;

    /** 0: no limit, 1: manual, >0: automatic */
    [[nodiscard]] int useUploadLimit() const;
    [[nodiscard]] int useDownloadLimit() const;
    void setUseUploadLimit(int);
    void setUseDownloadLimit(int);
    /** in kbyte/s */
    [[nodiscard]] int uploadLimit() const;
    [[nodiscard]] int downloadLimit() const;
    void setUploadLimit(int kbytes);
    void setDownloadLimit(int kbytes);
    /** [checked, size in MB] **/
    [[nodiscard]] QPair<bool, qint64> newBigFolderSizeLimit() const;
    void setNewBigFolderSizeLimit(bool isChecked, qint64 mbytes);
    /** @brief Whether new classic sync folders start with no remote folders selected. */
    [[nodiscard]] bool wizardSelectiveSyncDefaultNothing() const;
    [[nodiscard]] bool notifyExistingFoldersOverLimit() const;
    void setNotifyExistingFoldersOverLimit(const bool notify);
    [[nodiscard]] bool stopSyncingExistingFoldersOverLimit() const;
    void setStopSyncingExistingFoldersOverLimit(const bool stopSyncing);
    [[nodiscard]] bool useNewBigFolderSizeLimit() const;
    [[nodiscard]] bool confirmExternalStorage() const;
    void setConfirmExternalStorage(bool);

    /** If we should move the files deleted on the server in the trash  */
    [[nodiscard]] bool moveToTrash() const;
    void setMoveToTrash(bool);

    /** Hydrated virtual files not used for this long are dehydrated automatically; zero disables it. */
    [[nodiscard]] std::chrono::days freeUpSpaceUnusedFor() const;
    void setFreeUpSpaceUnusedFor(std::chrono::days unusedFor);

    [[nodiscard]] bool showMainDialogAsNormalWindow() const;

    static bool setConfDir(const QString &value);

    [[nodiscard]] bool optionalServerNotifications() const;
    void setOptionalServerNotifications(bool show);

    [[nodiscard]] bool showChatNotifications() const;
    void setShowChatNotifications(bool show);

    [[nodiscard]] bool showCallNotifications() const;
    void setShowCallNotifications(bool show);

    [[nodiscard]] bool showQuotaWarningNotifications() const;
    void setShowQuotaWarningNotifications(bool show);

    [[nodiscard]] bool showInExplorerNavigationPane() const;
    void setShowInExplorerNavigationPane(bool show);

    [[nodiscard]] int timeout() const;
    [[nodiscard]] qint64 chunkSize() const;
    [[nodiscard]] qint64 maxChunkSize() const;
    [[nodiscard]] qint64 minChunkSize() const;
    [[nodiscard]] std::chrono::milliseconds targetChunkUploadDuration() const;

    void saveGeometry(QWidget *w);
    void restoreGeometry(QWidget *w);

    /** @brief Stores the size and position of @p window in the group named after its objectName(). */
    void saveGeometry(QWindow *window);
    /**
     * @brief Restores the size and position that saveGeometry(QWindow *) stored for @p window.
     *
     * The size stays within the window's minimum and maximum size. The position is only restored
     * when its top-left corner lies on an available screen area, so the window never opens off-screen
     * after a display was disconnected.
     */
    void restoreGeometry(QWindow *window);

    // how often the check about new versions runs
    [[nodiscard]] std::chrono::milliseconds updateCheckInterval(const QString &connectionGroupName = QString()) const;

    // skipUpdateCheck completely disables the updater and hides its UI
    [[nodiscard]] bool skipUpdateCheck(const QString &connectionGroupName = QString()) const;
    void setSkipUpdateCheck(bool, const QString &connectionGroupName);

    // autoUpdateCheck allows the user to make the choice in the UI
    [[nodiscard]] bool autoUpdateCheck(const QString &connectionGroupName = QString()) const;
    void setAutoUpdateCheck(bool, const QString &connectionGroupName);

    /** Query-parameter 'updatesegment' for the update check, value between 0 and 99.
        Used to throttle down desktop release rollout in order to keep the update servers alive at peak times.
        See: https://github.com/nextcloud/client_updater_server/pull/36 */
    [[nodiscard]] int updateSegment() const;

    [[nodiscard]] QString currentUpdateChannel() const;
    [[nodiscard]] QString defaultUpdateChannel() const;
    [[nodiscard]] QStringList validUpdateChannels() const;
    void setUpdateChannel(const QString &channel);

    [[nodiscard]] QString overrideServerUrl() const;
    [[nodiscard]] bool hasUserOverrideServerUrl() const;
    [[nodiscard]] bool isOverrideServerUrlLocked() const;
    bool setOverrideServerUrl(const QString &url);
    void clearOverrideServerUrl();

    [[nodiscard]] QString overrideLocalDir() const;
    [[nodiscard]] bool hasUserOverrideLocalDir() const;
    [[nodiscard]] QString overrideLocalDirForNewAccount(bool firstAccount) const;
    bool setOverrideLocalDir(const QString &localDir);
    void clearOverrideLocalDir();

    [[nodiscard]] bool isVfsEnabled() const;
    void setVfsEnabled(bool enabled);

    void saveGeometryHeader(QHeaderView *header);
    void restoreGeometryHeader(QHeaderView *header);

    [[nodiscard]] QString certificatePath() const;
    void setCertificatePath(const QString &cPath);
    [[nodiscard]] QString certificatePasswd() const;
    void setCertificatePasswd(const QString &cPasswd);

    /** The client version that last used this settings file.
        Updated by configVersionMigration() at client startup. */
    [[nodiscard]] QString clientVersionString() const;
    void setClientVersionString(const QString &version);

    [[nodiscard]] QString clientPreviousVersionString() const;
    void setClientPreviousVersionString(const QString &version);

    /** If the option 'Launch on system startup' is set
        Updated by configVersionMigration() at client startup. */
    [[nodiscard]] bool launchOnSystemStartup() const;
    void setLaunchOnSystemStartup(const bool autostart);

    [[nodiscard]] bool serverHasValidSubscription() const;
    void setServerHasValidSubscription(bool valid);

    [[nodiscard]] QString desktopEnterpriseChannel() const;
    void setDesktopEnterpriseChannel(const QString &channel);

    [[nodiscard]] ServerManagedSettings serverManagedSettings() const;
    void setServerManagedSettings(const ServerManagedSettings &settings);

    // Enforcement aware read: resolves across device, server, user and defaults, with source and enforcement.
    [[nodiscard]] ResolvedSetting getConfig(const QString &name, const QVariant &builtinDefault = {}, const QString &connectionGroupName = {}) const;
    // Typed read; the value is converted to the schema type, T is the caller's type.
    template<typename T>
    [[nodiscard]] T getConfig(const QString &name, const QString &connectionGroupName = {}) const
    {
        return getConfig(name, QVariant{}, connectionGroupName).value.template value<T>();
    }
    // Writes the user config, unless the effective value is enforced; returns false then.
    bool setConfig(const QString &name, const QVariant &value, const QString &connectionGroupName = {});
    // Removes the user config value, so the next source in the hierarchy applies again.
    void clearConfig(const QString &name, const QString &connectionGroupName = {});
    [[nodiscard]] bool isEnforced(const QString &name, const QString &connectionGroupName = {}) const;
    [[nodiscard]] SettingSourceType sourceOf(const QString &name, const QString &connectionGroupName = {}) const;
    // The label shown next to an enforced control, chosen by where the value came from.
    [[nodiscard]] QString sourceLabel(const QString &name) const;

    using DeviceSourcesFactory = std::function<std::vector<std::unique_ptr<SettingSource>>()>;
    // For tests; an empty factory restores the platform sources.
    static void setDeviceSourcesFactory(DeviceSourcesFactory factory);

    [[nodiscard]] bool hasDesktopEnterpriseChannel() const;

    /// Enforce a specific language used for the UI
    [[nodiscard]] QString language() const;
    void setLanguage(const QString &language);

    /// Store and retrieve the last selected account identifier
    [[nodiscard]] uint lastSelectedAccount() const;
    void setLastSelectedAccount(const uint accountId);

    /**  Returns a new settings pre-set in a specific group.  The Settings will be created
         with the given parent. If no parent is specified, the caller must destroy the settings */
    static std::unique_ptr<QSettings> settingsWithGroup(const QString &group, QObject *parent = nullptr);

    /// Add the system and user exclude file path to the ExcludedFiles instance.
    static void setupDefaultExcludeFilePaths(ExcludedFiles &excludedFiles);

    /// File Provider Domain UUID to Account ID mapping

    /**
     * @brief Completely removes the now obsolete "FileProviderAccountIds" and "FileProviderDomainUuids" groups from the configuration file.
     */
    void removeFileProviderDomainMapping();

    /// File Provider app sandbox migration flag
    [[nodiscard]] bool fileProviderDomainsAppSandboxMigrationCompleted() const;
    void setFileProviderDomainsAppSandboxMigrationCompleted(bool completed);

    [[nodiscard]] QStringList backupConfigFiles();
    void applyMigrationDefaults();

    /// App-level macOS File Provider mode: when enabled, every account gets a file
    /// provider domain and classic sync folders are unavailable (the File Provider
    /// extension and the FinderSync extension cannot run at the same time).
    [[nodiscard]] bool macFileProviderModeEnabled() const;
    [[nodiscard]] bool macFileProviderModeEnabledIsSet() const;
    void setMacFileProviderModeEnabled(bool enabled);

    /// Whether the user was already told that a policy turned virtual files off.
    [[nodiscard]] bool fileProviderVfsEnforcedOffNotified() const;
    void setFileProviderVfsEnforcedOffNotified(bool notified);

    static constexpr char unbrandedAppName[] = "Nextcloud";
    static constexpr char legacyAppName[] = "Owncloud";

    static constexpr char clientVersionC[] = "clientVersion";

    static constexpr char isVfsEnabledC[] = "isVfsEnabled";
    static constexpr char launchOnSystemStartupC[] = "launchOnSystemStartup";
    static constexpr char monoIconsC[] = "monoIcons";
    static constexpr char optionalServerNotificationsC[] = "optionalServerNotifications";
    static constexpr char promptDeleteC[] = "promptDeleteAllFiles";
    static constexpr char showCallNotificationsC[] = "showCallNotifications";
    static constexpr char showQuotaWarningNotificationsC[] = "showQuotaWarningNotifications";
    static constexpr char showChatNotificationsC[] = "showChatNotifications";
    static constexpr char showInExplorerNavigationPaneC[] = "showInExplorerNavigationPane";
    static constexpr char confirmExternalStorageC[] = "confirmExternalStorage";
    static constexpr char useNewBigFolderSizeLimitC[] = "useNewBigFolderSizeLimit";
    static constexpr char newBigFolderSizeLimitC[] = "newBigFolderSizeLimit";
    static constexpr char wizardSelectiveSyncDefaultNothingC[] = "wizardSelectiveSyncDefaultNothing";
    static constexpr char notifyExistingFoldersOverLimitC[] = "notifyExistingFoldersOverLimit";
    static constexpr char stopSyncingExistingFoldersOverLimitC[] = "stopSyncingExistingFoldersOverLimit";
    static constexpr char moveToTrashC[] = "moveToTrash";
    static constexpr char freeUpSpaceUnusedForDaysC[] = "freeUpSpaceUnusedForDays";
    static constexpr char updateChannelC[] = "updateChannel";
    static constexpr char autoUpdateCheckC[] = "autoUpdateCheck";
    static constexpr char skipUpdateCheckC[] = "skipUpdateCheck";
    static constexpr char overrideServerUrlC[] = "overrideServerUrl";
    static constexpr char overrideLocalDirC[] = "overrideLocalDir";
    static constexpr char useUploadLimitC[] = "BWLimit/useUploadLimit";
    static constexpr char useDownloadLimitC[] = "BWLimit/useDownloadLimit";
    static constexpr char uploadLimitC[] = "BWLimit/uploadLimit";
    static constexpr char downloadLimitC[] = "BWLimit/downloadLimit";

protected:
    void storeData(const QString &group, const QString &key, const QVariant &value);
    [[nodiscard]] QVariant retrieveData(const QString &group, const QString &key) const;
    void removeData(const QString &group, const QString &key);
    [[nodiscard]] bool dataExists(const QString &group, const QString &key) const;

private:
    [[nodiscard]] ResolvedSetting
    resolveSetting(const QString &name, const QVariant &builtinDefault, const QString &connectionGroupName, const ServerManagedSettings &serverSettings) const;

    [[nodiscard]] QVariant getValue(const QString &param, const QString &group = QString(),
        const QVariant &defaultValue = QVariant()) const;
    void setValue(const QString &key, const QVariant &value);

    [[nodiscard]] QString keychainProxyPasswordKey() const;

    using SharedCreds = QSharedPointer<AbstractCredentials>;

    static QString _confDir;
};
}
#endif // CONFIGFILE_H
