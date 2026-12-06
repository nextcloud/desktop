/*
 * SPDX-FileCopyrightText: 2018 Nextcloud GmbH and Nextcloud contributors
 * SPDX-FileCopyrightText: 2014 ownCloud GmbH
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "configfile.h"

#include "common/asserts.h"
#include "common/utility.h"
#include "common/vfs.h"
#include "config.h"
#include "creds/keychainchunk.h"
#include "csync_exclude.h"
#include "settings/devicesources.h"
#include "settings/managedconfig.h"
#include "settings/managedsettings.h"
#include "settings/managedsettingsschema.h"
#include "settings/migration.h"
#include "settings/servermanagedsettings.h"
#include "settings/settingpriorities.h"
#include "settings/settingsources.h"
#include "theme.h"
#include "updatechannel.h"
#include "version.h"

#ifndef TOKEN_AUTH_ONLY
#include <QGuiApplication>
#include <QHeaderView>
#include <QScreen>
#include <QWidget>
#include <QWindow>
#endif

#include <QCoreApplication>
#include <QDir>
#include <QFile>
#include <QFileInfo>
#include <QLoggingCategory>
#include <QMutex>
#include <QMutexLocker>
#include <QNetworkProxy>
#include <QOperatingSystemVersion>
#include <QSettings>
#include <QStandardPaths>

#include <algorithm>

#define DEFAULT_REMOTE_POLL_INTERVAL 30000
#define DEFAULT_MAX_LOG_LINES 20000

namespace {
static constexpr char showMainDialogAsNormalWindowC[] = "showMainDialogAsNormalWindow";
static constexpr char showConfigBackupWarningC[] = "showConfigBackupWarning";
static constexpr char remotePollIntervalC[] = "remotePollInterval";
static constexpr char forceSyncIntervalC[] = "forceSyncInterval";
static constexpr char fullLocalDiscoveryIntervalC[] = "fullLocalDiscoveryInterval";
static constexpr char notificationRefreshIntervalC[] = "notificationRefreshInterval";
static constexpr char deleteFilesThresholdC[] = "deleteFilesThreshold";
static constexpr char updateCheckIntervalC[] = "updateCheckInterval";
static constexpr char updateSegmentC[] = "updateSegment";
static constexpr char geometryC[] = "geometry";
static constexpr char timeoutC[] = "timeout";
static constexpr char chunkSizeC[] = "chunkSize";
static constexpr char minChunkSizeC[] = "minChunkSize";
static constexpr char maxChunkSizeC[] = "maxChunkSize";
static constexpr char targetChunkUploadDurationC[] = "targetChunkUploadDuration";
static constexpr char automaticLogDirC[] = "logToTemporaryLogDir";
static constexpr char logDirC[] = "logDir";
static constexpr char logDebugC[] = "logDebug";
static constexpr char logExpireC[] = "logExpire";
static constexpr char logFlushC[] = "logFlush";
static constexpr char showExperimentalOptionsC[] = "showExperimentalOptions";
static constexpr char clientPreviousVersionC[] = "clientPreviousVersion";
static constexpr char fileProviderDomainsAppSandboxMigrationCompletedC[] = "fileProviderDomainsAppSandboxMigrationCompleted";
static constexpr char macFileProviderModeEnabledC[] = "macFileProviderModeEnabled";
static constexpr char fileProviderVfsEnforcedOffNotifiedC[] = "fileProviderVfsEnforcedOffNotified";
static constexpr char foldersPausedByFocusC[] = "foldersPausedByFocus";
static constexpr char fileProviderDomainUuidsGroupC[] = "FileProviderDomainUuids";
static constexpr char fileProviderAccountIdsGroupC[] = "FileProviderAccountIds";

static constexpr char proxyHostC[] = "Proxy/host";
static constexpr char proxyTypeC[] = "Proxy/type";
static constexpr char proxyPortC[] = "Proxy/port";
static constexpr char proxyUserC[] = "Proxy/user";
static constexpr char proxyPassC[] = "Proxy/pass";
static constexpr char proxyNeedsAuthC[] = "Proxy/needsAuth";

static constexpr char certPath[] = "http_certificatePath";
static constexpr char certPasswd[] = "http_certificatePasswd";

static constexpr char serverHasValidSubscriptionC[] = "serverHasValidSubscription";
static constexpr char desktopEnterpriseChannelName[] = "desktopEnterpriseChannel";

static constexpr char languageC[] = "language";

static constexpr char lastSelectedAccountC[] = "lastSelectedAccount";

static constexpr int deleteFilesThresholdDefaultValue = 100;
}

namespace OCC {

namespace chrono = std::chrono;

Q_LOGGING_CATEGORY(lcConfigFile, "nextcloud.sync.configfile", QtInfoMsg)

QString ConfigFile::_confDir = {};

namespace
{
struct DeviceSourcesOverride {
    QMutex mutex;
    ConfigFile::DeviceSourcesFactory factory;
};

DeviceSourcesOverride &deviceSourcesOverride()
{
    static DeviceSourcesOverride instance;
    return instance;
}

std::vector<std::unique_ptr<SettingSource>> deviceSources()
{
    auto &sourcesOverride = deviceSourcesOverride();
    const auto factory = [&sourcesOverride] {
        const QMutexLocker locker(&sourcesOverride.mutex);
        return sourcesOverride.factory;
    }();
    return factory ? factory() : buildDeviceSources();
}
}

static chrono::milliseconds millisecondsValue(const QSettings &setting, const char *key,
    chrono::milliseconds defaultValue)
{
    return chrono::milliseconds(setting.value(QLatin1String(key), qlonglong(defaultValue.count())).toLongLong());
}

bool copy_dir_recursive(QString from_dir, QString to_dir)
{
    QDir dir;
    dir.setPath(from_dir);

    from_dir += QDir::separator();
    to_dir += QDir::separator();

    const auto fileEntries = dir.entryList(QDir::Files);
    const auto dirEntries = dir.entryList(QDir::Dirs | QDir::NoDotAndDotDot);

    for (const auto &copy_file : fileEntries) {
        QString from = from_dir + copy_file;
        QString to = to_dir + copy_file;

        if (QFile::copy(from, to) == false) {
            return false;
        }
    }

    for (const auto &copy_dir : dirEntries) {
        QString from = from_dir + copy_dir;
        QString to = to_dir + copy_dir;

        if (dir.mkpath(to) == false) {
            return false;
        }

        if (copy_dir_recursive(from, to) == false) {
            return false;
        }
    }

    return true;
}

ConfigFile::ConfigFile()
{
    // QDesktopServices uses the application name to create a config path
    qApp->setApplicationName(Theme::instance()->appNameGUI());

    QSettings::setDefaultFormat(QSettings::IniFormat);

    const QString config = configFile();

    QSettings settings(config, QSettings::IniFormat);
    settings.beginGroup(defaultConnectionGroupName());
}

bool ConfigFile::setConfDir(const QString &value)
{
    QString dirPath = value;
    if (dirPath.isEmpty()) {
        return false;
    }

    QFileInfo fi(dirPath);
    if (!fi.exists()) {
        QDir().mkpath(dirPath);
        fi.setFile(dirPath);
    }
    if (fi.exists() && fi.isDir()) {
        dirPath = fi.absoluteFilePath();
        qCInfo(lcConfigFile) << "Using custom config dir " << dirPath;
        _confDir = dirPath;
        return true;
    }
    return false;
}

bool ConfigFile::optionalServerNotifications() const
{
    QSettings settings(configFile(), QSettings::IniFormat);
    return settings.value(optionalServerNotificationsC, true).toBool();
}

bool ConfigFile::showChatNotifications() const
{
    const QSettings settings(configFile(), QSettings::IniFormat);
    return settings.value(showChatNotificationsC, true).toBool();
}

void ConfigFile::setShowChatNotifications(const bool show)
{
    QSettings settings(configFile(), QSettings::IniFormat);
    settings.setValue(showChatNotificationsC, show);
    settings.sync();
}

bool ConfigFile::showCallNotifications() const
{
    const QSettings settings(configFile(), QSettings::IniFormat);
    return settings.value(showCallNotificationsC, true).toBool();
}

void ConfigFile::setShowCallNotifications(bool show)
{
    QSettings settings(configFile(), QSettings::IniFormat);
    settings.setValue(showCallNotificationsC, show);
    settings.sync();
}

bool ConfigFile::showQuotaWarningNotifications() const
{
    const QSettings settings(configFile(), QSettings::IniFormat);
    return settings.value(showQuotaWarningNotificationsC, true).toBool();
}

void ConfigFile::setShowQuotaWarningNotifications(bool show)
{
    QSettings settings(configFile(), QSettings::IniFormat);
    settings.setValue(showQuotaWarningNotificationsC, show);
    settings.sync();
}

bool ConfigFile::showInExplorerNavigationPane() const
{
    const bool defaultValue =
#ifdef Q_OS_WIN
        QOperatingSystemVersion::current() >= QOperatingSystemVersion::Windows10;
#else
        false
#endif
        ;
    QSettings settings(configFile(), QSettings::IniFormat);
    return settings.value(showInExplorerNavigationPaneC, defaultValue).toBool();
}

void ConfigFile::setShowInExplorerNavigationPane(bool show)
{
    QSettings settings(configFile(), QSettings::IniFormat);
    settings.setValue(showInExplorerNavigationPaneC, show);
    settings.sync();
}

int ConfigFile::timeout() const
{
    QSettings settings(configFile(), QSettings::IniFormat);
    return settings.value(QLatin1String(timeoutC), 300).toInt(); // default to 5 min
}

qint64 ConfigFile::chunkSize() const
{
    QSettings settings(configFile(), QSettings::IniFormat);
    return settings.value(QLatin1String(chunkSizeC), 100LL * 1024LL * 1024LL).toLongLong(); // 100MiB
}

qint64 ConfigFile::maxChunkSize() const
{
    QSettings settings(configFile(), QSettings::IniFormat);
    return settings.value(QLatin1String(maxChunkSizeC), 100LL * 1024LL * 1024LL).toLongLong(); // default to 100 MiB
}

qint64 ConfigFile::minChunkSize() const
{
    QSettings settings(configFile(), QSettings::IniFormat);
    return settings.value(QLatin1String(minChunkSizeC), 5LL * 1024LL * 1024LL).toLongLong(); // default to 5 MiB
}

chrono::milliseconds ConfigFile::targetChunkUploadDuration() const
{
    QSettings settings(configFile(), QSettings::IniFormat);
    return millisecondsValue(settings, targetChunkUploadDurationC, chrono::minutes(1));
}

void ConfigFile::setOptionalServerNotifications(bool show)
{
    QSettings settings(configFile(), QSettings::IniFormat);
    settings.setValue(optionalServerNotificationsC, show);
    settings.sync();
}

void ConfigFile::saveGeometry(QWidget *w)
{
#ifndef TOKEN_AUTH_ONLY
    ASSERT(!w->objectName().isNull());
    QSettings settings(configFile(), QSettings::IniFormat);
    settings.beginGroup(w->objectName());
    settings.setValue(QLatin1String(geometryC), w->saveGeometry());
    settings.sync();
#else
    Q_UNUSED(w)
#endif
}

void ConfigFile::restoreGeometry(QWidget *w)
{
#ifndef TOKEN_AUTH_ONLY
    w->restoreGeometry(getValue(geometryC, w->objectName()).toByteArray());
#else
    Q_UNUSED(w)
#endif
}

void ConfigFile::saveGeometry(QWindow *window)
{
#ifndef TOKEN_AUTH_ONLY
    ASSERT(!window->objectName().isEmpty());
    QSettings settings(configFile(), QSettings::IniFormat);
    settings.beginGroup(window->objectName());
    settings.setValue(QLatin1String(geometryC), window->geometry());
    settings.sync();
#else
    Q_UNUSED(window)
#endif
}

void ConfigFile::restoreGeometry(QWindow *window)
{
#ifndef TOKEN_AUTH_ONLY
    ASSERT(!window->objectName().isEmpty());
    QSettings settings(configFile(), QSettings::IniFormat);
    settings.beginGroup(window->objectName());
    const auto savedGeometry = settings.value(QLatin1String(geometryC)).toRect();
    if (!savedGeometry.isValid()) {
        return;
    }

    const auto size = savedGeometry.size().expandedTo(window->minimumSize()).boundedTo(window->maximumSize());
    const auto screens = QGuiApplication::screens();
    const auto positionIsOnScreen = std::any_of(screens.cbegin(), screens.cend(), [&savedGeometry](const QScreen *screen) {
        return screen->availableGeometry().contains(savedGeometry.topLeft());
    });
    if (positionIsOnScreen) {
        window->setGeometry(QRect(savedGeometry.topLeft(), size));
    } else {
        window->resize(size);
    }
#else
    Q_UNUSED(window)
#endif
}

void ConfigFile::saveGeometryHeader(QHeaderView *header)
{
#ifndef TOKEN_AUTH_ONLY
    if (!header) {
        return;
    }
    ASSERT(!header->objectName().isEmpty());

    QSettings settings(configFile(), QSettings::IniFormat);
    settings.beginGroup(header->objectName());
    settings.setValue(QLatin1String(geometryC), header->saveState());
    settings.sync();
#else
    Q_UNUSED(header)
#endif
}

void ConfigFile::restoreGeometryHeader(QHeaderView *header)
{
#ifndef TOKEN_AUTH_ONLY
    if (!header) {
        return;
    }
    ASSERT(!header->objectName().isNull());

    QSettings settings(configFile(), QSettings::IniFormat);
    settings.beginGroup(header->objectName());
    header->restoreState(settings.value(geometryC).toByteArray());
#else
    Q_UNUSED(header)
#endif
}

QString ConfigFile::configPath() const
{
    if (_confDir.isEmpty()) {
        if (!Utility::isWindows()) {
            // On Unix, use the AppConfigLocation for the settings, that's configurable with the XDG_CONFIG_HOME env variable.
            _confDir = QStandardPaths::writableLocation(QStandardPaths::AppConfigLocation);
        } else {
            // On Windows, use AppDataLocation, that's where the roaming data is and where we should store the config file
             auto newLocation = QStandardPaths::writableLocation(QStandardPaths::AppDataLocation);

             // Check if this is the first time loading the new location
             if (!QFileInfo(newLocation).isDir()) {
                 // Migrate data to the new locations
                 auto oldLocation = QStandardPaths::writableLocation(QStandardPaths::AppConfigLocation);

                 // Only migrate if the old location exists.
                 if (QFileInfo(oldLocation).isDir()) {
                     QDir().mkpath(newLocation);
                     copy_dir_recursive(oldLocation, newLocation);
                 }
             }
            _confDir = newLocation;
        }
    }

    return Utility::trailingSlashPath(_confDir);
}

static const QLatin1String syncExclFile("sync-exclude.lst");
static const QLatin1String exclFile("exclude.lst");

QString ConfigFile::excludeFile(Scope scope) const
{
    if (scope == SystemScope) {
        return ConfigFile::excludeFileFromSystem();
    }

    const auto excludeFilePath = scope == LegacyScope
        ? Migration::discoveredLegacyConfigPath()
        : configPath();

    // prefer sync-exclude.lst, but if it does not exist, check for exclude.lst
    QFileInfo exclFileInfo(excludeFilePath, syncExclFile);
    if (!exclFileInfo.isReadable()) {
        exclFileInfo.setFile(excludeFilePath, exclFile);
    }
    if (!exclFileInfo.isReadable()) {
        exclFileInfo.setFile(excludeFilePath, syncExclFile);
    }

    return exclFileInfo.absoluteFilePath();
}

QString ConfigFile::excludeFileFromSystem()
{
    QFileInfo fi;
#ifdef Q_OS_WIN
    fi.setFile(QCoreApplication::applicationDirPath(), syncExclFile);
#endif
#ifdef Q_OS_UNIX
    fi.setFile(QString(SYSCONFDIR "/" + Theme::instance()->appName()), syncExclFile);
    if (!fi.exists()) {
        // Prefer to return the preferred path! Only use the fallback location
        // if the other path does not exist and the fallback is valid.
        QFileInfo nextToBinary(QCoreApplication::applicationDirPath(), syncExclFile);
        if (nextToBinary.exists()) {
            fi = nextToBinary;
        } else {
            // For AppImage, the file might reside under a temporary mount path
            QDir d(QCoreApplication::applicationDirPath()); // supposed to be /tmp/mount.xyz/usr/bin
            d.cdUp(); // go out of bin
            d.cdUp(); // go out of usr
            if (!d.isRoot()) { // it is really a mountpoint
                if (d.cd("etc") && d.cd(Theme::instance()->appName())) {
                    QFileInfo inMountDir(d, syncExclFile);
                    if (inMountDir.exists()) {
                        fi = inMountDir;
                    }
                };
            }
        }
    }
#endif
#ifdef Q_OS_MACOS
    // exec path is inside the bundle
    fi.setFile(QCoreApplication::applicationDirPath(),
        QLatin1String("../Resources/") + syncExclFile);
#endif

    return fi.absoluteFilePath();
}

namespace {
void removeUpdaterArtifact(const QString &path)
{
    if (path.isEmpty() || !QFile::exists(path)) {
        return;
    }

    if (QFile::remove(path)) {
        qCInfo(lcConfigFile) << "Removed leftover updater file:" << path;
    } else {
        qCWarning(lcConfigFile) << "Failed to remove leftover updater file:" << path;
    }
}
}

QString ConfigFile::msiLogFilePath() const
{
    return configPath() + QStringLiteral("msi.log");
}

void OCC::ConfigFile::cleanUpdaterConfiguration()
{
    QSettings settings(configFile(), QSettings::IniFormat);
    settings.beginGroup("Updater");

    // The config is the only record of where the downloaded installer lives.
    // Delete it before dropping the keys, or every version change orphans
    // another installer in the config folder with nothing left to find it by.
    // See https://github.com/nextcloud/desktop/issues/7009
    removeUpdaterArtifact(settings.value("updateAvailable").toString());
    removeUpdaterArtifact(msiLogFilePath());

    settings.remove("autoUpdateAttempted");
    settings.remove("updateTargetVersion");
    settings.remove("updateTargetVersionString");
    settings.remove("updateAvailable");
    settings.sync();
}

void OCC::ConfigFile::cleanupGlobalNetworkConfiguration()
{
    QSettings settings(configFile(), QSettings::IniFormat);
    settings.remove(useUploadLimitC);
    settings.remove(useDownloadLimitC);
    settings.remove(uploadLimitC);
    settings.remove(downloadLimitC);
    settings.sync();
}

QString ConfigFile::backup(const QString &fileName) const
{
    const QString baseFilePath = configPath() + fileName;
    auto versionString = clientVersionString();

    if (!versionString.isEmpty()) {
        versionString.prepend('_');
    }

    QString backupFile =
        QStringLiteral("%1.backup_%2%3")
            .arg(baseFilePath)
            .arg(QDateTime::currentDateTime().toString("yyyyMMdd_HHmmss"))
            .arg(versionString);

    // If this exact file already exists it's most likely that a backup was
    // already done. (two backup calls directly after each other, potentially
    // even with source alterations in between!)
    // QFile does not overwrite backupFile
    if(!QFile::copy(baseFilePath, backupFile)) {
        qCWarning(lcConfigFile) << "Failed to create a backup of the config file" << baseFilePath;
    }

    return backupFile;
}

bool ConfigFile::showConfigBackupWarning() const
{
    return getValue(showConfigBackupWarningC, QString(), false).toBool();
}

QString ConfigFile::configFile() const
{
    return configPath() + Theme::instance()->configFileName();
}

bool ConfigFile::exists()
{
    QFile file(configFile());
    return file.exists();
}

QString ConfigFile::defaultConnectionGroupName() const
{
    return Theme::instance()->appName();
}

void ConfigFile::storeData(const QString &group, const QString &key, const QVariant &value)
{
    const QString groupName(group.isEmpty() ? defaultConnectionGroupName() : group);
    QSettings settings(configFile(), QSettings::IniFormat);

    settings.beginGroup(groupName);
    settings.setValue(key, value);
    settings.sync();
}

QVariant ConfigFile::retrieveData(const QString &group, const QString &key) const
{
    const QString groupName(group.isEmpty() ? defaultConnectionGroupName() : group);
    QSettings settings(configFile(), QSettings::IniFormat);

    settings.beginGroup(groupName);
    return settings.value(key);
}

void ConfigFile::removeData(const QString &group, const QString &key)
{
    const QString groupName(group.isEmpty() ? defaultConnectionGroupName() : group);
    QSettings settings(configFile(), QSettings::IniFormat);

    settings.beginGroup(groupName);
    settings.remove(key);
}

bool ConfigFile::dataExists(const QString &group, const QString &key) const
{
    const QString groupName(group.isEmpty() ? defaultConnectionGroupName() : group);
    QSettings settings(configFile(), QSettings::IniFormat);

    settings.beginGroup(groupName);
    return settings.contains(key);
}

chrono::milliseconds ConfigFile::remotePollInterval(const QString &connectionGroupName) const
{
    const auto groupName = connectionGroupName.isEmpty() ? defaultConnectionGroupName() : connectionGroupName;
    QSettings settings(configFile(), QSettings::IniFormat);
    settings.beginGroup(groupName);

    auto defaultPollInterval = chrono::milliseconds(DEFAULT_REMOTE_POLL_INTERVAL);
    auto remoteInterval = millisecondsValue(settings, remotePollIntervalC, defaultPollInterval);
    if (remoteInterval < chrono::seconds(5)) {
        qCWarning(lcConfigFile) << "Remote Interval is less than 5 seconds, reverting to" << DEFAULT_REMOTE_POLL_INTERVAL;
        remoteInterval = defaultPollInterval;
    }
    return remoteInterval;
}

void ConfigFile::setRemotePollInterval(chrono::milliseconds interval, const QString &connectionGroupName)
{
    const auto groupName = connectionGroupName.isEmpty() ? defaultConnectionGroupName() : connectionGroupName;
    if (interval < chrono::seconds(5)) {
        qCWarning(lcConfigFile) << "Remote Poll interval of " << interval.count() << " is below five seconds.";
        return;
    }
    QSettings settings(configFile(), QSettings::IniFormat);
    settings.beginGroup(groupName);
    settings.setValue(QLatin1String(remotePollIntervalC), qlonglong(interval.count()));
    settings.sync();
}

chrono::milliseconds ConfigFile::forceSyncInterval(const QString &connectionGroupName) const
{
    const auto groupName = connectionGroupName.isEmpty() ? defaultConnectionGroupName() : connectionGroupName;
    auto pollInterval = remotePollInterval(groupName);
    QSettings settings(configFile(), QSettings::IniFormat);
    settings.beginGroup(groupName);
    auto defaultInterval = chrono::hours(2);
    auto interval = millisecondsValue(settings, forceSyncIntervalC, defaultInterval);
    if (interval < pollInterval) {
        qCWarning(lcConfigFile) << "Force sync interval is less than the remote poll interval, reverting to" << pollInterval.count();
        interval = pollInterval;
    }
    return interval;
}

chrono::milliseconds OCC::ConfigFile::fullLocalDiscoveryInterval() const
{
    QSettings settings(configFile(), QSettings::IniFormat);
    settings.beginGroup(defaultConnectionGroupName());
    return millisecondsValue(settings, fullLocalDiscoveryIntervalC, chrono::hours(1));
}

chrono::milliseconds ConfigFile::notificationRefreshInterval(const QString &connectionGroupName) const
{
    const auto groupName = connectionGroupName.isEmpty() ? defaultConnectionGroupName() : connectionGroupName;
    QSettings settings(configFile(), QSettings::IniFormat);
    settings.beginGroup(groupName);

    const auto defaultInterval = chrono::minutes(1);
    auto interval = millisecondsValue(settings, notificationRefreshIntervalC, defaultInterval);
    if (interval < chrono::minutes(1)) {
        qCWarning(lcConfigFile) << "Notification refresh interval smaller than one minute, setting to one minute";
        interval = chrono::minutes(1);
    }
    return interval;
}

chrono::milliseconds ConfigFile::updateCheckInterval(const QString &connectionGroupName) const
{
    const auto groupName = connectionGroupName.isEmpty() ? defaultConnectionGroupName() : connectionGroupName;
    QSettings settings(configFile(), QSettings::IniFormat);
    settings.beginGroup(groupName);

    auto defaultInterval = chrono::hours(10);
    auto interval = millisecondsValue(settings, updateCheckIntervalC, defaultInterval);

    auto minInterval = chrono::minutes(5);
    if (interval < minInterval) {
        qCWarning(lcConfigFile) << "Update check interval less than five minutes, resetting to 5 minutes";
        interval = minInterval;
    }
    return interval;
}

bool ConfigFile::skipUpdateCheck(const QString &connectionGroupName) const
{
    return getConfig<bool>(QLatin1String(skipUpdateCheckC), connectionGroupName);
}

void ConfigFile::setSkipUpdateCheck(bool skip, const QString &connectionGroupName)
{
    // Routed through setConfig so an enforced value is never overwritten.
    setConfig(QLatin1String(skipUpdateCheckC), skip, connectionGroupName);
}

bool ConfigFile::autoUpdateCheck(const QString &connectionGroupName) const
{
    return getConfig<bool>(QLatin1String(autoUpdateCheckC), connectionGroupName);
}

ResolvedSetting ConfigFile::getConfig(const QString &name, const QVariant &builtinDefault, const QString &connectionGroupName) const
{
    return resolveSetting(name, builtinDefault, connectionGroupName, serverManagedSettings());
}

ResolvedSetting ConfigFile::resolveSetting(const QString &name,
                                           const QVariant &builtinDefault,
                                           const QString &connectionGroupName,
                                           const ServerManagedSettings &serverSettings) const
{
    const auto groupName = connectionGroupName.isEmpty() ? defaultConnectionGroupName() : connectionGroupName;
    auto spec = ManagedSettingsSchema::find(name).value_or(SettingDefinition{name, builtinDefault, false});
    if (builtinDefault.isValid()) {
        spec.builtinDefault = builtinDefault;
    }
    ManagedSettings resolver;
    for (auto &deviceSource : deviceSources()) {
        resolver.addSource(std::move(deviceSource));
    }
    resolver.addSource(std::make_unique<UserConfigSource>(configFile(), groupName));
    resolver.addSource(std::make_unique<UserConfigSource>(configFile(), QString(), SettingPriority::legacyUserConfig));
    for (auto &serverSource : buildServerSources(serverSettings)) {
        resolver.addSource(std::move(serverSource));
    }
    return resolver.resolve(spec);
}

bool ConfigFile::setConfig(const QString &name, const QVariant &value, const QString &connectionGroupName)
{
    const auto groupName = connectionGroupName.isEmpty() ? defaultConnectionGroupName() : connectionGroupName;
    if (getConfig(name, value, groupName).isEnforced()) {
        return false;
    }

    QSettings settings(configFile(), QSettings::IniFormat);
    // Copy into the [General] section for older clients after a downgrade.
    settings.setValue(name, value);
    settings.beginGroup(groupName);
    settings.setValue(name, value);
    settings.sync();
    return true;
}

void ConfigFile::clearConfig(const QString &name, const QString &connectionGroupName)
{
    const auto groupName = connectionGroupName.isEmpty() ? defaultConnectionGroupName() : connectionGroupName;
    QSettings settings(configFile(), QSettings::IniFormat);
    settings.remove(name);
    settings.beginGroup(groupName);
    settings.remove(name);
    settings.sync();
}

bool ConfigFile::isEnforced(const QString &name, const QString &connectionGroupName) const
{
    return getConfig(name, {}, connectionGroupName).isEnforced();
}

SettingSourceType ConfigFile::sourceOf(const QString &name, const QString &connectionGroupName) const
{
    return getConfig(name, {}, connectionGroupName).source;
}

QString ConfigFile::sourceLabel(const QString &name) const
{
    if (sourceOf(name) == SettingSourceType::ServerEnforced) {
        return QCoreApplication::translate("ConfigFile", "Managed by your organization", "User label when setting is enforced and cannot be changed.");
    }
    return QCoreApplication::translate("ConfigFile", "Managed by your system administrator", "User label when setting is enforced and cannot be changed.");
}

void ConfigFile::setDeviceSourcesFactory(DeviceSourcesFactory factory)
{
    auto &sourcesOverride = deviceSourcesOverride();
    const QMutexLocker locker(&sourcesOverride.mutex);
    sourcesOverride.factory = std::move(factory);
}

void ConfigFile::setAutoUpdateCheck(bool autoCheck, const QString &connectionGroupName)
{
    // Routed through setConfig so an enforced value is never overwritten.
    setConfig(QLatin1String(autoUpdateCheckC), autoCheck, connectionGroupName);
}

int ConfigFile::updateSegment() const
{
    QSettings settings(configFile(), QSettings::IniFormat);
    int segment = settings.value(QLatin1String(updateSegmentC), -1).toInt();

    // Invalid? (Unset at the very first launch)
    if(segment < 0 || segment > 99) {
        // Save valid segment value, normally has to be done only once.
        segment = Utility::rand() % 99;
        settings.setValue(QLatin1String(updateSegmentC), segment);
    }

    return segment;
}

QStringList ConfigFile::validUpdateChannels() const
{
    const auto isBranded = Theme::instance()->isBranded();
    const QString defaultChannel = UpdateChannel::defaultUpdateChannel().toString();

    if (isBranded) {
        return {defaultChannel};
    }

    const QList<UpdateChannel> *channelList = &UpdateChannel::defaultUpdateChannelList();
    if (serverHasValidSubscription()) {
        channelList = &UpdateChannel::enterpriseUpdateChannelsList();
    }

    QStringList list;
    for (const auto &channel : *channelList) {
        list.append(channel.toString());
    }

    return list;
}

QString ConfigFile::defaultUpdateChannel() const
{
    const auto isBranded = Theme::instance()->isBranded();
    const QString defaultChannel = UpdateChannel::defaultUpdateChannel().toString();

    if (isBranded) {
        qCInfo(lcConfigFile()) << "Default update channel is" << defaultChannel
                               << "because branded clients only support the default channel.";
        return defaultChannel;
    }

    const QStringList validChannels = validUpdateChannels();
    const bool hasSubscription = serverHasValidSubscription();
    const bool hasServerChannel = hasDesktopEnterpriseChannel();

    if (hasSubscription && hasServerChannel) {
        const auto serverChannel = desktopEnterpriseChannel();
        if (validChannels.contains(serverChannel)) {
            qCInfo(lcConfigFile()) << "Default update channel is" << serverChannel
                                   << "because it was provided by the server.";
            return serverChannel;
        }
        qCInfo(lcConfigFile()) << "Ignoring invalid server-provided update channel" << serverChannel;
    }

    if (hasSubscription && !hasServerChannel) {
        qCDebug(lcConfigFile()) << "No desktop enterprise channel configured by server.";
    }

    const auto versionSuffix = Theme::instance()->versionSuffix();
    if (validChannels.contains(versionSuffix)) {
        qCInfo(lcConfigFile()) << "Default update channel is" << versionSuffix
                               << "because of the current client build.";
        return versionSuffix;
    }

    qCInfo(lcConfigFile()) << "Default update channel is" << defaultChannel;
    return defaultChannel;
}

QString ConfigFile::currentUpdateChannel() const
{
    const auto isBranded = Theme::instance()->isBranded();
    const QString defaultChannel = UpdateChannel::defaultUpdateChannel().toString();

    if (isBranded) {
        return defaultChannel;
    }

    const QStringList validChannels = validUpdateChannels();
    QSettings settings(configFile(), QSettings::IniFormat);

    auto currentChannel = UpdateChannel::fromString(
        settings.value(QLatin1String(updateChannelC), defaultUpdateChannel()).toString());

    if (!validChannels.contains(currentChannel.toString())) {
        currentChannel = UpdateChannel::fromString(defaultUpdateChannel());
    }

    if (serverHasValidSubscription()) {
        const auto enterpriseChannel = UpdateChannel::fromString(desktopEnterpriseChannel());
        currentChannel = UpdateChannel::mostStable(currentChannel, enterpriseChannel);

        if (!validChannels.contains(currentChannel.toString())) {
            currentChannel = UpdateChannel::fromString(defaultUpdateChannel());
        }
    }

    return currentChannel.toString();
}

void ConfigFile::setUpdateChannel(const QString &channel)
{
    if (!validUpdateChannels().contains(channel)) {
        qCWarning(lcConfigFile()) << "Received invalid update channel:"
                                  << channel
                                  << "can only accept" << validUpdateChannels() << ". Ignoring.";
        return;
    }

    QSettings settings(configFile(), QSettings::IniFormat);
    settings.setValue(QLatin1String(updateChannelC), channel);
}

[[nodiscard]] QString ConfigFile::overrideServerUrl() const
{
    return getConfig<QString>(QLatin1String(overrideServerUrlC));
}

[[nodiscard]] bool ConfigFile::hasUserOverrideServerUrl() const
{
    const auto resolved = getConfig(QLatin1String(overrideServerUrlC));
    return resolved.source == SettingSourceType::UserConfig && !resolved.value.toString().isEmpty();
}

[[nodiscard]] bool ConfigFile::isOverrideServerUrlLocked() const
{
    return isEnforced(QLatin1String(overrideServerUrlC)) || hasUserOverrideServerUrl();
}

bool ConfigFile::setOverrideServerUrl(const QString &url)
{
    return setConfig(QLatin1String(overrideServerUrlC), url);
}

void ConfigFile::clearOverrideServerUrl()
{
    clearConfig(QLatin1String(overrideServerUrlC));
}

[[nodiscard]] QString ConfigFile::overrideLocalDir() const
{
    return getConfig<QString>(QLatin1String(overrideLocalDirC));
}

[[nodiscard]] bool ConfigFile::hasUserOverrideLocalDir() const
{
    const auto resolved = getConfig(QLatin1String(overrideLocalDirC));
    return resolved.source == SettingSourceType::UserConfig && !resolved.value.toString().isEmpty();
}

[[nodiscard]] QString ConfigFile::overrideLocalDirForNewAccount(bool firstAccount) const
{
    if (!firstAccount && !hasUserOverrideLocalDir()) {
        return {};
    }
    return overrideLocalDir();
}

bool ConfigFile::setOverrideLocalDir(const QString &localDir)
{
    return setConfig(QLatin1String(overrideLocalDirC), localDir);
}

void ConfigFile::clearOverrideLocalDir()
{
    clearConfig(QLatin1String(overrideLocalDirC));
}

bool ConfigFile::isVfsEnabled() const
{
    QSettings settings(configFile(), QSettings::IniFormat);
    return settings.value({isVfsEnabledC}, {}).toBool();
}

void ConfigFile::setVfsEnabled(bool enabled)
{
    QSettings settings(configFile(), QSettings::IniFormat);
    settings.setValue({isVfsEnabledC}, enabled);
}

void ConfigFile::setProxyType(int proxyType,
    const QString &host,
    int port, bool needsAuth,
    const QString &user,
    const QString &pass)
{
    QSettings settings(configFile(), QSettings::IniFormat);

    settings.setValue(QLatin1String(proxyTypeC), proxyType);

    if (proxyType == QNetworkProxy::HttpProxy || proxyType == QNetworkProxy::Socks5Proxy) {
        settings.setValue(QLatin1String(proxyHostC), host);
        settings.setValue(QLatin1String(proxyPortC), port);
        settings.setValue(QLatin1String(proxyNeedsAuthC), needsAuth);
        settings.setValue(QLatin1String(proxyUserC), user);

        if (pass.isEmpty()) {
            // Security: Don't keep password in config file
            settings.remove(QLatin1String(proxyPassC));

            // Delete password from keychain
            auto job = new KeychainChunk::DeleteJob(keychainProxyPasswordKey());
            job->exec();
        } else {
            // Write password to keychain
            auto job = new KeychainChunk::WriteJob(keychainProxyPasswordKey(), pass.toUtf8());
            if (job->exec()) {
                // Security: Don't keep password in config file
                settings.remove(QLatin1String(proxyPassC));
            }
        }
    }
    settings.sync();
}

QVariant ConfigFile::getValue(const QString &param, const QString &group,
    const QVariant &defaultValue) const
{
    QVariant systemSetting;
    const auto appName = Migration::isUnbrandedToBrandedMigration() ? unbrandedAppName : Theme::instance()->appNameGUI();
    if (Utility::isMac()) {
        QSettings systemSettings(QLatin1String("/Library/Preferences/" APPLICATION_REV_DOMAIN ".plist"), QSettings::NativeFormat);
        if (!group.isEmpty()) {
            systemSettings.beginGroup(group);
        }
        systemSetting = systemSettings.value(param, defaultValue);
    } else if (Utility::isUnix()) {
        QSettings systemSettings(QString(SYSCONFDIR "/%1/%1.conf").arg(appName), QSettings::NativeFormat);
        if (!group.isEmpty()) {
            systemSettings.beginGroup(group);
        }
        systemSetting = systemSettings.value(param, defaultValue);
    } else { // Windows
        QSettings systemSettings(QString::fromLatin1(R"(HKEY_LOCAL_MACHINE\Software\%1\%2)").arg(APPLICATION_VENDOR, appName),
            QSettings::NativeFormat);
        if (!group.isEmpty()) {
            systemSettings.beginGroup(group);
        }
        systemSetting = systemSettings.value(param, defaultValue);
    }

    QSettings settings(configFile(), QSettings::IniFormat);
    if (!group.isEmpty()) {
        settings.beginGroup(group);
    }

    return settings.value(param, systemSetting);
}

void ConfigFile::setValue(const QString &key, const QVariant &value)
{
    QSettings settings(configFile(), QSettings::IniFormat);

    settings.setValue(key, value);
}

int ConfigFile::proxyType() const
{
    if (Theme::instance()->forceSystemNetworkProxy()) {
        return QNetworkProxy::DefaultProxy;
    }
    return getValue(QLatin1String(proxyTypeC)).toInt();
}

QString ConfigFile::proxyHostName() const
{
    return getValue(QLatin1String(proxyHostC)).toString();
}

int ConfigFile::proxyPort() const
{
    return getValue(QLatin1String(proxyPortC)).toInt();
}

ManagedProxySettings ConfigFile::managedProxySettings() const
{
    // Device policy only; a server proxy default must not reach the shared application proxy.
    return managedProxySettings(ServerManagedSettings{});
}

ManagedProxySettings ConfigFile::managedProxySettings(const ServerManagedSettings &accountServerSettings) const
{
    // Policy overlay only; the account keeps its own proxy.
    const auto fromPolicy = [](SettingSourceType source) {
        return source != SettingSourceType::BuiltinDefault && source != SettingSourceType::UserConfig;
    };

    const auto type = resolveSetting(QStringLiteral("proxyType"), QNetworkProxy::DefaultProxy, {}, accountServerSettings);
    const auto host = resolveSetting(QStringLiteral("proxyHost"), {}, {}, accountServerSettings);
    const auto port = resolveSetting(QStringLiteral("proxyPort"), {}, {}, accountServerSettings);

    ManagedProxySettings managed;
    managed.typeManaged = fromPolicy(type.source);
    managed.hostManaged = fromPolicy(host.source);
    managed.portManaged = fromPolicy(port.source);
    managed.typeEnforced = type.isEnforced();
    managed.hostEnforced = host.isEnforced();
    managed.portEnforced = port.isEnforced();
    managed.isEnforced = managed.typeEnforced || managed.hostEnforced || managed.portEnforced;
    managed.isManaged = managed.typeManaged || managed.hostManaged || managed.portManaged;
    managed.proxyType = type.value.toInt();
    managed.proxyHostName = host.value.toString();
    managed.proxyPort = port.value.toInt();
    return managed;
}

ManagedVirtualFilesMode ConfigFile::managedVirtualFilesMode() const
{
    return managedVirtualFilesMode(serverManagedSettings());
}

ManagedVirtualFilesMode ConfigFile::managedVirtualFilesMode(const ServerManagedSettings &accountServerSettings) const
{
    const auto key = QStringLiteral("virtualFilesMode");
    const auto resolved = resolveSetting(key, {}, {}, accountServerSettings);
    const auto mode = Vfs::modeFromString(resolved.value.toString());
    const auto fromPolicy = resolved.source != SettingSourceType::BuiltinDefault && resolved.source != SettingSourceType::UserConfig;

    ManagedVirtualFilesMode managed;
    managed.isManaged = fromPolicy && static_cast<bool>(mode);
    managed.isEnforced = managed.isManaged && resolved.isEnforced();
    managed.enabled = mode && *mode != Vfs::Off;
    return managed;
}

bool ConfigFile::proxyNeedsAuth() const
{
    return getValue(QLatin1String(proxyNeedsAuthC)).toBool();
}

QString ConfigFile::proxyUser() const
{
    return getValue(QLatin1String(proxyUserC)).toString();
}

QString ConfigFile::proxyPassword() const
{
    QByteArray passEncoded = getValue(proxyPassC).toByteArray();
    auto pass = QString::fromUtf8(QByteArray::fromBase64(passEncoded));
    passEncoded.clear();

    const auto key = keychainProxyPasswordKey();

    if (!pass.isEmpty()) {
        // Security: Migrate password from config file to keychain
        auto job = new KeychainChunk::WriteJob(key, pass.toUtf8());
        if (job->exec()) {
            QSettings settings(configFile(), QSettings::IniFormat);
            settings.remove(QLatin1String(proxyPassC));
            qCInfo(lcConfigFile()) << "Migrated proxy password to keychain";
        }
    } else {
        // Read password from keychain
        auto job = new KeychainChunk::ReadJob(key);
        if (job->exec()) {
            pass = job->textData();
        }
    }

    return pass;
}

QString ConfigFile::keychainProxyPasswordKey() const
{
    return QString::fromLatin1("proxy-password");
}

int ConfigFile::useUploadLimit() const
{
    return getValue(useUploadLimitC, QString(), 0).toInt();
}

int ConfigFile::useDownloadLimit() const
{
    return getValue(useDownloadLimitC, QString(), 0).toInt();
}

void ConfigFile::setUseUploadLimit(int val)
{
    setValue(useUploadLimitC, val);
}

void ConfigFile::setUseDownloadLimit(int val)
{
    setValue(useDownloadLimitC, val);
}

int ConfigFile::uploadLimit() const
{
    return getValue(uploadLimitC, QString(), 10).toInt();
}

int ConfigFile::downloadLimit() const
{
    return getValue(downloadLimitC, QString(), 80).toInt();
}

void ConfigFile::setUploadLimit(int kbytes)
{
    setValue(uploadLimitC, kbytes);
}

void ConfigFile::setDownloadLimit(int kbytes)
{
    setValue(downloadLimitC, kbytes);
}

QPair<bool, qint64> ConfigFile::newBigFolderSizeLimit() const
{
    const auto themeDefault = QVariant::fromValue<qint64>(Theme::instance()->newBigFolderSizeLimit());
    const auto value = getConfig(QLatin1String(newBigFolderSizeLimitC), themeDefault).value.toLongLong();
    const bool use = value >= 0 && useNewBigFolderSizeLimit();
    return qMakePair(use, qMax<qint64>(0, value));
}

void ConfigFile::setNewBigFolderSizeLimit(bool isChecked, qint64 mbytes)
{
    setConfig(QLatin1String(newBigFolderSizeLimitC), mbytes);
    setConfig(QLatin1String(useNewBigFolderSizeLimitC), isChecked);
}

bool ConfigFile::wizardSelectiveSyncDefaultNothing() const
{
    return getConfig<bool>(QLatin1String(wizardSelectiveSyncDefaultNothingC));
}

bool ConfigFile::confirmExternalStorage() const
{
    return getConfig<bool>(QLatin1String(confirmExternalStorageC));
}

bool ConfigFile::useNewBigFolderSizeLimit() const
{
    return getConfig<bool>(QLatin1String(useNewBigFolderSizeLimitC));
}

bool ConfigFile::notifyExistingFoldersOverLimit() const
{
    return getConfig<bool>(QLatin1String(notifyExistingFoldersOverLimitC));
}

void ConfigFile::setNotifyExistingFoldersOverLimit(const bool notify)
{
    setConfig(QLatin1String(notifyExistingFoldersOverLimitC), notify);
}

bool ConfigFile::stopSyncingExistingFoldersOverLimit() const
{
    return getConfig(QLatin1String(stopSyncingExistingFoldersOverLimitC), notifyExistingFoldersOverLimit()).value.toBool();
}

void ConfigFile::setStopSyncingExistingFoldersOverLimit(const bool stopSyncing)
{
    setConfig(QLatin1String(stopSyncingExistingFoldersOverLimitC), stopSyncing);
}

void ConfigFile::setConfirmExternalStorage(bool isChecked)
{
    setConfig(QLatin1String(confirmExternalStorageC), isChecked);
}

bool ConfigFile::moveToTrash() const
{
    return getValue(moveToTrashC, QString(), false).toBool();
}

void ConfigFile::setMoveToTrash(bool isChecked)
{
    setValue(moveToTrashC, isChecked);
}

bool ConfigFile::showMainDialogAsNormalWindow() const {
    return getValue(showMainDialogAsNormalWindowC, {}, false).toBool();
}

bool ConfigFile::promptDeleteFiles() const
{
    QSettings settings(configFile(), QSettings::IniFormat);
    return settings.value(promptDeleteC, false).toBool();
}

void ConfigFile::setPromptDeleteFiles(bool promptDeleteFiles)
{
    QSettings settings(configFile(), QSettings::IniFormat);
    settings.setValue(promptDeleteC, promptDeleteFiles);
}

int ConfigFile::deleteFilesThreshold() const
{
    QSettings settings(configFile(), QSettings::IniFormat);
    return settings.value(QLatin1String(deleteFilesThresholdC), deleteFilesThresholdDefaultValue).toInt();
}

void ConfigFile::setDeleteFilesThreshold(int thresholdValue)
{
    QSettings settings(configFile(), QSettings::IniFormat);
    settings.setValue(QLatin1String(deleteFilesThresholdC), thresholdValue);
}

bool ConfigFile::monoIcons() const
{
    QSettings settings(configFile(), QSettings::IniFormat);
    bool monoDefault = false; // On Mac we want bw by default
#ifdef Q_OS_MACOS
    // OEM themes are not obliged to ship mono icons
    monoDefault = QByteArrayLiteral("Nextcloud") == QByteArrayLiteral(APPLICATION_NAME);
#endif
    return settings.value(QLatin1String(monoIconsC), monoDefault).toBool();
}

void ConfigFile::setMonoIcons(bool useMonoIcons)
{
    QSettings settings(configFile(), QSettings::IniFormat);
    settings.setValue(QLatin1String(monoIconsC), useMonoIcons);
}

bool ConfigFile::automaticLogDir() const
{
    QSettings settings(configFile(), QSettings::IniFormat);
    return settings.value(QLatin1String(automaticLogDirC), false).toBool();
}

void ConfigFile::setAutomaticLogDir(bool enabled)
{
    QSettings settings(configFile(), QSettings::IniFormat);
    settings.setValue(QLatin1String(automaticLogDirC), enabled);
}

QString ConfigFile::logDir() const
{
    const auto defaultLogDir = QString(configPath() + QStringLiteral("/logs"));
    QSettings settings(configFile(), QSettings::IniFormat);
    return settings.value(QLatin1String(logDirC), defaultLogDir).toString();
}

void ConfigFile::setLogDir(const QString &dir)
{
    QSettings settings(configFile(), QSettings::IniFormat);
    settings.setValue(QLatin1String(logDirC), dir);
}

bool ConfigFile::logDebug() const
{
    QSettings settings(configFile(), QSettings::IniFormat);
    return settings.value(QLatin1String(logDebugC), false).toBool();
}

void ConfigFile::setLogDebug(bool enabled)
{
    QSettings settings(configFile(), QSettings::IniFormat);
    settings.setValue(QLatin1String(logDebugC), enabled);
}

int ConfigFile::logExpire() const
{
    QSettings settings(configFile(), QSettings::IniFormat);
    return settings.value(QLatin1String(logExpireC), 24).toInt();
}

void ConfigFile::setLogExpire(int hours)
{
    QSettings settings(configFile(), QSettings::IniFormat);
    settings.setValue(QLatin1String(logExpireC), hours);
}

bool ConfigFile::logFlush() const
{
    QSettings settings(configFile(), QSettings::IniFormat);
    return settings.value(QLatin1String(logFlushC), false).toBool();
}

void ConfigFile::setLogFlush(bool enabled)
{
    QSettings settings(configFile(), QSettings::IniFormat);
    settings.setValue(QLatin1String(logFlushC), enabled);
}

bool ConfigFile::showExperimentalOptions() const
{
    QSettings settings(configFile(), QSettings::IniFormat);
    return settings.value(QLatin1String(showExperimentalOptionsC), false).toBool();
}

QString ConfigFile::certificatePath() const
{
    return retrieveData(QString(), QLatin1String(certPath)).toString();
}

void ConfigFile::setCertificatePath(const QString &cPath)
{
    QSettings settings(configFile(), QSettings::IniFormat);
    settings.setValue(QLatin1String(certPath), cPath);
    settings.sync();
}

QString ConfigFile::certificatePasswd() const
{
    return retrieveData(QString(), QLatin1String(certPasswd)).toString();
}

void ConfigFile::setCertificatePasswd(const QString &cPasswd)
{
    QSettings settings(configFile(), QSettings::IniFormat);
    settings.setValue(QLatin1String(certPasswd), cPasswd);
    settings.sync();
}

QString ConfigFile::clientVersionString() const
{
    QSettings settings(configFile(), QSettings::IniFormat);
    return settings.value(QLatin1String(clientVersionC), QString()).toString();
}

void ConfigFile::setClientVersionString(const QString &version)
{
    QSettings settings(configFile(), QSettings::IniFormat);
    settings.setValue(QLatin1String(clientVersionC), version);
}

QString ConfigFile::clientPreviousVersionString() const
{
    QSettings settings(configFile(), QSettings::IniFormat);
    return settings.value(QLatin1String(clientPreviousVersionC), QString()).toString();
}

void ConfigFile::setClientPreviousVersionString(const QString &version)
{
    QSettings settings(configFile(), QSettings::IniFormat);
    settings.setValue(QLatin1String(clientPreviousVersionC), version);
}

bool ConfigFile::launchOnSystemStartup() const
{
    QSettings settings(configFile(), QSettings::IniFormat);
    return settings.value(launchOnSystemStartupC, true).toBool();
}

void ConfigFile::setLaunchOnSystemStartup(const bool autostart)
{
    QSettings settings(configFile(), QSettings::IniFormat);
    settings.setValue(launchOnSystemStartupC, autostart);
}

bool ConfigFile::serverHasValidSubscription() const
{
    QSettings settings(configFile(), QSettings::IniFormat);
    return settings.value(QLatin1String(serverHasValidSubscriptionC), false).toBool();
}

void ConfigFile::setServerHasValidSubscription(const bool valid)
{
    QSettings settings(configFile(), QSettings::IniFormat);
    settings.setValue(QLatin1String(serverHasValidSubscriptionC), valid);
}

QString ConfigFile::desktopEnterpriseChannel() const
{
    QSettings settings(configFile(), QSettings::IniFormat);
    return settings.value(QLatin1String(desktopEnterpriseChannelName), UpdateChannel::defaultUpdateChannel().toString()).toString();
}

bool ConfigFile::hasDesktopEnterpriseChannel() const
{
    QSettings settings(configFile(), QSettings::IniFormat);
    return settings.contains(QLatin1String(desktopEnterpriseChannelName));
}

void ConfigFile::setDesktopEnterpriseChannel(const QString &channel)
{
    QSettings settings(configFile(), QSettings::IniFormat);
    settings.setValue(QLatin1String(desktopEnterpriseChannelName), UpdateChannel::fromString(channel).toString());
}

ServerManagedSettings ConfigFile::serverManagedSettings() const
{
    return ManagedConfig::instance().serverSettings(configFile());
}

void ConfigFile::setServerManagedSettings(const ServerManagedSettings &settings)
{
    // Sanitize on the way in so the cache can never hold a key the server may not set.
    ManagedConfig::instance().setServerSettings(configFile(), sanitizeServerManagedSettings(settings));
}

QString ConfigFile::language() const
{
    QSettings settings(configFile(), QSettings::IniFormat);
    return settings.value(QLatin1String(languageC), QLatin1String("")).toString();
}

void ConfigFile::setLanguage(const QString& language)
{
    QSettings settings(configFile(), QSettings::IniFormat);
    settings.setValue(QLatin1String(languageC), language);
}

uint ConfigFile::lastSelectedAccount() const
{
    QSettings settings(configFile(), QSettings::IniFormat);
    return settings.value(QLatin1String(lastSelectedAccountC), QLatin1String("")).toUInt();
}

void ConfigFile::setLastSelectedAccount(const uint accountId)
{
    QSettings settings(configFile(), QSettings::IniFormat);
    settings.setValue(QLatin1String(lastSelectedAccountC), accountId);
}

Q_GLOBAL_STATIC(QString, g_configFileName)

std::unique_ptr<QSettings> ConfigFile::settingsWithGroup(const QString &group, QObject *parent)
{
    if (g_configFileName()->isEmpty()) {
        // cache file name
        ConfigFile cfg;
        *g_configFileName() = cfg.configFile();
    }
    std::unique_ptr<QSettings> settings(new QSettings(*g_configFileName(), QSettings::IniFormat, parent));
    settings->beginGroup(group);
    return settings;
}

void ConfigFile::setupDefaultExcludeFilePaths(ExcludedFiles &excludedFiles)
{
    ConfigFile cfg;
    const auto systemList = cfg.excludeFile(ConfigFile::SystemScope);
    const auto userList = cfg.excludeFile(ConfigFile::UserScope);
    const auto legacyList = cfg.excludeFile(ConfigFile::LegacyScope);

    if (Theme::instance()->isBranded() && QFile::exists(systemList) && QFile::copy(systemList, userList)) {
        qCInfo(lcConfigFile) << "Overwriting user list" << userList << "with system list" << systemList;
        excludedFiles.addExcludeFilePath(systemList);
        return;
    }

    if (!QFile::exists(userList)) {
        qCInfo(lcConfigFile) << "User defined ignore list does not exist:" << userList;

        if (QFile::exists(legacyList) && QFile::copy(legacyList, userList)) {
            qCInfo(lcConfigFile) << "Migrating legacy list" << legacyList << "to user list" << userList;

        } else if (QFile::copy(systemList, userList)) {
            qCInfo(lcConfigFile) << "Migrating system list" << legacyList << "to user list" << userList;
        }
    }

    if (!QFile::exists(userList)) {
        qCInfo(lcConfigFile) << "Adding system ignore list to csync:" << systemList;
        excludedFiles.addExcludeFilePath(systemList);
        return;
    }

    qCInfo(lcConfigFile) << "Adding user defined ignore list to csync:" << userList;
    excludedFiles.addExcludeFilePath(userList);
}

void ConfigFile::removeFileProviderDomainMapping()
{
    QSettings settings(configFile(), QSettings::IniFormat);
    settings.remove(QLatin1String(fileProviderDomainUuidsGroupC));
    settings.remove(QLatin1String(fileProviderAccountIdsGroupC));
    settings.sync();
}

bool ConfigFile::fileProviderDomainsAppSandboxMigrationCompleted() const
{
    QSettings settings(configFile(), QSettings::IniFormat);
    return settings.value(fileProviderDomainsAppSandboxMigrationCompletedC, false).toBool();
}

void ConfigFile::setFileProviderDomainsAppSandboxMigrationCompleted(const bool completed)
{
    QSettings settings(configFile(), QSettings::IniFormat);
    settings.setValue(fileProviderDomainsAppSandboxMigrationCompletedC, completed);
}

bool ConfigFile::macFileProviderModeEnabled() const
{
    // The File Provider is the macOS virtual files implementation, so an enforced mode of off turns it off too.
    if (const auto managedVfs = managedVirtualFilesMode(); managedVfs.isEnforced && !managedVfs.enabled) {
        return false;
    }
    QSettings settings(configFile(), QSettings::IniFormat);
    return settings.value(macFileProviderModeEnabledC, false).toBool();
}

bool ConfigFile::macFileProviderModeEnabledIsSet() const
{
    QSettings settings(configFile(), QSettings::IniFormat);
    return settings.contains(macFileProviderModeEnabledC);
}

void ConfigFile::setMacFileProviderModeEnabled(const bool enabled)
{
    QSettings settings(configFile(), QSettings::IniFormat);
    settings.setValue(macFileProviderModeEnabledC, enabled);
    settings.sync();
}

bool ConfigFile::fileProviderVfsEnforcedOffNotified() const
{
    QSettings settings(configFile(), QSettings::IniFormat);
    return settings.value(fileProviderVfsEnforcedOffNotifiedC, false).toBool();
}

void ConfigFile::setFileProviderVfsEnforcedOffNotified(const bool notified)
{
    QSettings settings(configFile(), QSettings::IniFormat);
    settings.setValue(fileProviderVfsEnforcedOffNotifiedC, notified);
    settings.sync();
}

QStringList ConfigFile::foldersPausedByFocus() const
{
    QSettings settings(configFile(), QSettings::IniFormat);
    return settings.value(foldersPausedByFocusC).toStringList();
}

void ConfigFile::setFoldersPausedByFocus(const QStringList &folderAliases)
{
    QSettings settings(configFile(), QSettings::IniFormat);
    if (folderAliases.isEmpty()) {
        settings.remove(foldersPausedByFocusC);
    } else {
        settings.setValue(foldersPausedByFocusC, folderAliases);
    }
    settings.sync();
}

void ConfigFile::applyMigrationDefaults()
{
    const auto theme = Theme::instance();
    // Launch on system startup defaults to true after 3.11.x.
    setLaunchOnSystemStartup(launchOnSystemStartup());
    Utility::setLaunchOnStartup(theme->appName(), theme->appNameGUI(), launchOnSystemStartup());
    // Do not warn about deleting many files by default.
    setPromptDeleteFiles(false);
}

QStringList ConfigFile::backupConfigFiles()
{
    QStringList backupFilesList;
    QDir configDir(configPath());
    const auto anyConfigFileNameList = configDir.entryInfoList({"*.cfg"}, QDir::Files);
    for (const auto &oldConfig : anyConfigFileNameList) {
        const auto oldConfigFilePath = oldConfig.filePath();
        const auto newConfigFilePath = configFile();
        backupFilesList.append(backup(oldConfig.fileName()));
        if (oldConfigFilePath == newConfigFilePath || QFileInfo::exists(newConfigFilePath)) {
            continue;
        }
        if (!QFile::rename(oldConfigFilePath, newConfigFilePath)) {
            qCWarning(lcConfigFile) << "Failed to rename configuration file from" << oldConfigFilePath << "to" << newConfigFilePath;
        }
    }

    return backupFilesList;
}

}
