/*
 * SPDX-FileCopyrightText: 2017 Nextcloud GmbH and Nextcloud contributors
 * SPDX-FileCopyrightText: 2014 ownCloud GmbH
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "application.h"

#include "account.h"
#include "accountmanager.h"
#include "accountsetupcommandlinemanager.h"
#include "accountstate.h"
#include "clientproxy.h"
#include "config.h"
#include "configfile.h"
#include "connectionvalidator.h"
#include "creds/abstractcredentials.h"
#include "folder.h"
#include "folderman.h"
#include "logger.h"
#include "networkinformation.h"
#include "pushnotifications.h"
#include "socketapi/socketapi.h"
#include "theme.h"
#include "urischemehandler.h"

#if defined(BUILD_UPDATER)
#include "updater/ocupdater.h"
#endif

#include "common/utility.h"
#include "common/vfs.h"
#include "csync_exclude.h"
#include "owncloudsetupwizard.h"
#include "version.h"

#include "config.h"
#include "settings/managedsettingsschema.h"
#include "settings/migration.h"

#if defined(Q_OS_WIN)
#include <windows.h>
#include "shellextensionsserver.h"
#elif defined(Q_OS_MACOS)
#include "macOS/fileprovider.h"
#include "macOS/fileprovidersettingscontroller.h"
#include "macOS/findersyncbrokerregistrar.h"
#include "macOS/findersyncservice.h"
#include "macOS/findersyncxpc.h"
#include "macOS/lowpowergpu_mac.h"
#include "macOS/quitrequest_mac.h"
#endif

#include <QLocale>
#include <QTranslator>
#include <QMenu>
#include <QMessageBox>
#include <QDesktopServices>
#include <QGuiApplication>
#include <QVersionNumber>
#include <QRandomGenerator>
#include <QHttp2Configuration>
#include <QPushButton>
#include <QAbstractButton>
#include <QFileOpenEvent>

#include <iostream>

using namespace Qt::StringLiterals;

class QSocket;

namespace OCC {

using namespace Qt::StringLiterals;

Q_LOGGING_CATEGORY(lcApplication, "nextcloud.gui.application", QtInfoMsg)

namespace {

static const char optionsC[] =
    "General options:\n"
    "  --help, -h                       Show the available command-line options and exit.\n"
    "  --version, -v                    Show version information and exit.\n"
    "  --quit, -q                       Quit the running desktop client.\n"
    "  --pause                          Pause synchronization of all folders.\n"
    "  --resume                         Resume synchronization of all folders.\n"
    "  --confdir <directory>            Use a different configuration directory.\n"
    "  --background                     Start without opening the main dialog.\n"
    "  --set-language <language>        Save the interface language and exit.\n"
    "  --overrideserverurl <url>        Save the server URL for the next account setup.\n"
    "  --overridelocaldir <path>        Save the local directory for the next account setup.\n"
#if !DISABLE_ACCOUNT_MIGRATION
    "  --forcelegacyconfigimport        Force import of an available legacy client configuration.\n"
#endif
    "  --reverse                         Reverse the interface layout direction for this run.\n"
    "\n"
    "Logging options:\n"
    "  --logwindow, -l                  Open the log output window.\n"
    "  --logfile <filename>             Write logs to this file. Use '-' for standard output.\n"
    "                                     Takes precedence over --logdir.\n"
    "  --logdir <directory>             Write rotating log files to this directory.\n"
    "  --logexpire <hours>              Set retention for rotating logs.\n"
    "  --logflush                       Flush the log after each write.\n"
    "  --logdebug                       Enable debug messages in Nextcloud logging categories.\n"
    "  --debug                          Also enable debug logging. Prefer --logdebug for diagnostics.\n"
    "\n"
    "Account setup options:\n"
    "  --userid <user-id>               User ID for the new account.\n"
    "  --apppassword <password>         App password for the new account.\n"
    "  --localdirpath <path>            Optional local sync folder path.\n"
    "  --isvfsenabled <0|1>             Create a non-VFS (0) or VFS (1) sync folder.\n"
    "  --remotedirpath <path>           Optional remote subfolder path.\n"
    "  --serverurl <url>                Server URL for the new account.\n";

    QString applicationTrPath()
    {
        QString devTrPath = qApp->applicationDirPath() + QString::fromLatin1("/../src/gui/");
        if (QDir(devTrPath).exists()) {
            // might miss Qt, QtKeyChain, etc.
            qCWarning(lcApplication) << "Running from build location! Translations may be incomplete!";
            return devTrPath;
        }
#if defined(Q_OS_WIN)
        return QApplication::applicationDirPath() + QLatin1String("/i18n/");
#elif defined(Q_OS_MACOS)
        return QApplication::applicationDirPath() + QLatin1String("/../Resources/Translations"); // path defaults to app dir.
#elif defined(Q_OS_UNIX)
        if (qEnvironmentVariableIsSet("APPIMAGE")) {
            return QApplication::applicationDirPath() + QLatin1String("/../share/" APPLICATION_EXECUTABLE "/i18n/");
        } else {
            return QString::fromLatin1(SHAREDIR "/" APPLICATION_EXECUTABLE "/i18n/");
        }
#endif
    }

#if defined(Q_OS_MACOS)
    /**
     * @brief Normalise a sync folder path for FinderSync registration.
     *
     * Folder::path() always carries a trailing slash. The shell integration protocol does not
     * want one: SocketApi::broadcastStatusPushMessage even asserts its absence, so registering
     * the slashed form makes the registered directory set and the pushed status paths disagree.
     * Relying on NSURL to normalise it away instead only works while the directory still
     * exists, which is exactly not the case when a folder is being removed.
     */
    QString finderSyncRegistrationPath(QString path)
    {
        while (path.endsWith(QLatin1Char('/'))) {
            path.chop(1);
        }
        return path;
    }
#endif
}

// ----------------------------------------------------------------------------------

bool Application::configVersionMigration()
{
    ConfigFile configFile;
    const auto shouldTryToMigrate = Migration::shouldTryToMigrate();
    if (!shouldTryToMigrate) {
        qCInfo(lcApplication) << "This is not an upgrade/downgrade/migration. Proceed to read current application config file.";
        Migration::setPhase(Migration::Phase::Done);
        return false;
    }

    Migration::setPhase(Migration::Phase::SetupConfigFile);
    QStringList deleteKeys, ignoreKeys;
    AccountManager::backwardMigrationSettingsKeys(&deleteKeys, &ignoreKeys);
    FolderMan::backwardMigrationSettingsKeys(&deleteKeys, &ignoreKeys);
    qCDebug(lcApplication) << "Migration is in progress:"  << Migration::isInProgress();
    const auto versionChanged = Migration::versionChanged();
    if (versionChanged) {
        qCInfo(lcApplication) << "Version changed. Removing updater settings from config.";
        configFile.cleanUpdaterConfiguration();
    }

    if (!versionChanged && !(!deleteKeys.isEmpty() || (!ignoreKeys.isEmpty() && versionChanged))) {
        return true;
    }

    configFile.applyMigrationDefaults();
    const auto backupFilesList = configFile.backupConfigFiles();

    // We want to message the user either for destructive changes,
    // or if we're ignoring something and the client version changed.
    if (configFile.showConfigBackupWarning() && backupFilesList.count() > 0) {
        QMessageBox box(QMessageBox::Warning,
                        APPLICATION_SHORTNAME,
                        //: %1 is either "newer" or "older". %2 is either "ignoring" or "deleting". %3 is a list of configuration backup file paths.
                        tr("Some settings were configured in %1 versions of this client and "
                           "use features that are not available in this version.<br>"
                           "<br>"
                           "Continuing will mean <b>%2 these settings</b>.<br>"
                           "<br>"
                           "The current configuration file was already backed up to <i>%3</i>.")
                            .arg((Migration::isDowngrade() ? tr("newer", "newer software version") : tr("older", "older software version")),
                                 deleteKeys.isEmpty() ? tr("ignoring") : tr("deleting"),
                                 backupFilesList.join("<br>")));
        box.addButton(tr("Quit"), QMessageBox::AcceptRole);
        auto continueBtn = box.addButton(tr("Continue"), QMessageBox::DestructiveRole);

        box.exec();
        if (box.clickedButton() != continueBtn) {
            qCInfo(lcApplication) << "Quitting because the user declined to continue with incompatible settings";
            QTimer::singleShot(0, qApp, &QCoreApplication::quit);
            return false;
        }
    }

    if (!deleteKeys.isEmpty()) {
        auto settings = ConfigFile::settingsWithGroup("foo");
        settings->endGroup();

        // Wipe confusing keys from the future, ignore the others
        for (const auto &badKey : std::as_const(deleteKeys)) {
            settings->remove(badKey);
            qCInfo(lcApplication) << "Migration: removed" << badKey << "key from settings.";
        }
    }

    configFile.setClientPreviousVersionString(configFile.clientVersionString());
    configFile.setClientVersionString(MIRALL_VERSION_STRING);
    return true;
}

ownCloudGui *Application::gui() const
{
    return _gui;
}

#if defined(Q_OS_MACOS)
Mac::FinderSyncXPC *Application::finderSyncXPC() const
{
    return _finderSyncXPC.get();
}
#endif

Application::Application(int &argc, char **argv)
    : Application(argc, argv, StartupMode::Desktop)
{
}

Application::Application(int &argc, char **argv, StartupMode startupMode)
    : QApplication{argc, argv}
    , _gui(nullptr)
#if defined KF6DBusAddons_FOUND && KF6DBusAddons_FOUND
    , _singleInstanceService(startupMode == StartupMode::Desktop ? std::make_unique<SingleInstanceService>(KDBusService::StartupOption::Unique) : nullptr)
#elif !defined(Q_OS_LINUX)
    , _singleInstanceService(startupMode == StartupMode::Desktop ? std::make_unique<SingleInstanceService>() : nullptr)
#endif
    , _theme(Theme::instance())
{
    _startedAt.start();

#ifdef Q_OS_WIN
    // Ensure OpenSSL config file is only loaded from app directory
    QString opensslConf = QCoreApplication::applicationDirPath() + QStringLiteral("/openssl.cnf");
    qputenv("OPENSSL_CONF", opensslConf.toLocal8Bit());

    const auto shouldDisableGraphicsAcceleration = [&]() {
        if (qEnvironmentVariableIsSet("VMWARE")) {
            return true;
        }

        if (qEnvironmentVariableIsSet("SESSIONNAME") && qEnvironmentVariable("SESSIONNAME").startsWith("RDP-")) {
            return true;
        }

        return false;
    };

    if (shouldDisableGraphicsAcceleration()) {
        qputenv("SVGA_ALLOW_LLVMPIPE", 0);
        qCInfo(lcApplication) << "Disabling graphics acceleration, application might be running in a virtual or in a remote desktop.";
    }
#elif defined(Q_OS_MACOS)
    // Must run before the tray creates any Qt Quick window.
    Mac::preferLowPowerGpu(this);
#endif

    // TODO: Can't set this without breaking current config paths
    //    setOrganizationName(QLatin1String(APPLICATION_VENDOR));
    setOrganizationDomain(QLatin1String(APPLICATION_REV_DOMAIN));

    setDesktopFileName(QString(LINUX_APPLICATION_ID));

    setApplicationName(_theme->appName());
    setWindowIcon(_theme->applicationIcon());

    const auto configDirectory = parseOptions(arguments(), OptionSource::Startup);
#if defined(Q_OS_LINUX) && !KF6DBusAddons_FOUND
    if (startupMode == StartupMode::Desktop) {
        const auto profile = configDirectory.isNull() ? ConfigFile().configPath() : configDirectory;
        setApplicationName(_theme->appName());
        _singleInstanceService = std::make_unique<SingleInstanceService>(QLatin1String(APPLICATION_EXECUTABLE),
                                                                         QFileInfo(applicationFilePath()).fileName(),
                                                                         SocketApi::runtimeSocketPath(),
                                                                         profile);
    }
#endif
    setupConfigDirectory(configDirectory);
    _startupCommandLineOptions = summarizeCommandLineOptions();
    //no need to waste time;
    if (_helpOnly || _versionOnly || startupMode == StartupMode::OptionsOnly) {
        return;
    }

    if (_quitInstance) {
        QTimer::singleShot(0, qApp, &QApplication::quit);
        return;
    }

#if defined KF6DBusAddons_FOUND && KF6DBusAddons_FOUND
    if (!_singleInstanceService->isRegistered()) {
        return;
    }
#else
    if (!_singleInstanceService->isPrimaryInstance()) {
        return;
    }
#endif

    if (!ConfigFile().exists()) {
        setApplicationName(_theme->appNameGUI());
        QString legacyDir = QStandardPaths::writableLocation(QStandardPaths::GenericConfigLocation) + "/" + APPLICATION_CONFIG_NAME;

        if (legacyDir.endsWith('/')) {
            legacyDir.chop(1); // macOS 10.11.x does not like trailing slash for rename/move.
        }
        setApplicationName(_theme->appName());
        if (QFileInfo(legacyDir).isDir()) {
            auto confDir = ConfigFile().configPath();

            // macOS 10.11.x does not like trailing slash for rename/move.
            if (confDir.endsWith('/')) {
                confDir.chop(1);
            }

            qCDebug(lcApplication) << "Migrating old config from" << legacyDir << "to" << confDir;

            if (!QFile::rename(legacyDir, confDir)) {
                qCDebug(lcApplication) << "Failed to move the old config directory to its new location (" << legacyDir << "to" << confDir << ")";

                // Try to move the files one by one
                if (QFileInfo(confDir).isDir() || QDir().mkdir(confDir)) {
                    const QStringList filesList = QDir(legacyDir).entryList(QDir::Files);
                    qCDebug(lcApplication) << "Will move the individual files" << filesList;
                    for (const auto &name : filesList) {
                        if (!QFile::rename(legacyDir + "/" + name,  confDir + "/" + name)) {
                            qCDebug(lcApplication) << "Fallback move of " << name << "also failed";
                        }
                    }
                }
            } else {
#ifndef Q_OS_WIN
                // Create a symbolic link so a downgrade of the client would still find the config.
                QFile::link(confDir, legacyDir);
#endif
            }
        }
    } else {
        setupConfigFile();
    }

    if (_theme->doNotUseProxy()) {
        ConfigFile().setProxyType(QNetworkProxy::NoProxy);
        const auto &allAccounts = AccountManager::instance()->accounts();
        for (const auto &accountState : allAccounts) {
            if (accountState && accountState->account()) {
                accountState->account()->setProxyType(QNetworkProxy::NoProxy);
            }
        }
    }

    setupLogging();
    setupTranslations();

    // try to migrate legacy accounts and folders from a previous client version
    // only copy the settings and check what should be skipped
    if (!AccountSetupCommandLineManager::instance()->isCommandLineParsed() && !configVersionMigration()) {
        qCWarning(lcApplication) << "Config version migration was not possible.";
    }

    ConfigFile cfg;
    {
        auto shouldExit = false;

        // these config values will always be empty after the first client run
        if (!_overrideServerUrl.isEmpty()) {
            if (!cfg.setOverrideServerUrl(_overrideServerUrl)) {
                qCWarning(lcApplication) << "Ignoring --overrideserverurl because overrideServerUrl is enforced by a policy.";
                showHint("--overrideserverurl cannot be used because overrideServerUrl is enforced by a policy");
            }
            shouldExit = true;
        }

        if (!_overrideLocalDir.isEmpty()) {
            if (!cfg.setOverrideLocalDir(_overrideLocalDir)) {
                qCWarning(lcApplication) << "Ignoring --overridelocaldir because overrideLocalDir is enforced by a policy.";
                showHint("--overridelocaldir cannot be used because overrideLocalDir is enforced by a policy");
            }
            shouldExit = true;
        }

        if (!_setLanguage.isNull()) {
            // checking for .isNull here as setting the value to an empty string will use the OS language again
            cfg.setLanguage(_setLanguage);
            shouldExit = true;
        }

        // Only a command line that actually provisions an account carries a meaningful
        // --isvfsenabled value; on a normal start this would overwrite the user's setting
        // with the default of an unused parser.
        if (AccountSetupCommandLineManager::instance()->isCommandLineParsed()) {
            cfg.setVfsEnabled(AccountSetupCommandLineManager::instance()->isVfsEnabled());
        }

        if (shouldExit) {
            std::exit(0);
        }
    }

    // The timeout is initialized with an environment variable, if not, override with the value from the config
    if (!AbstractNetworkJob::httpTimeout) {
        AbstractNetworkJob::httpTimeout = cfg.timeout() * 1000;
    }

    // Check vfs plugins
    if (Theme::instance()->showVirtualFilesOption() && bestAvailableVfsMode() == Vfs::Off) {
        qCWarning(lcApplication) << "Theme wants to show vfs mode, but no vfs plugins are available";
    }

    if (isVfsPluginAvailable(Vfs::WindowsCfApi)) {
        qCInfo(lcApplication) << "VFS windows plugin is available";
    }

    if (isVfsPluginAvailable(Vfs::WithSuffix)) {
        qCInfo(lcApplication) << "VFS suffix plugin is available";
    }

    if (isVfsPluginAvailable(Vfs::OpenVFS)) {
        qCInfo(lcApplication) << "VFS openvfs linux plugin is available";
    }

    _theme->setSystrayUseMonoIcons(ConfigFile().monoIcons());
    connect(this, &Application::systemPaletteChanged,
            _theme, &Theme::systemPaletteHasChanged);

#if defined(Q_OS_WIN)
    _shellExtensionsServer.reset(new ShellExtensionsServer);
#endif

#if defined KF6DBusAddons_FOUND && KF6DBusAddons_FOUND
    connect(_singleInstanceService.get(), &SingleInstanceService::activateRequested, this, &Application::slotActivateRequestedMessage);
#else
    connect(_singleInstanceService.get(), &SingleInstanceService::messageReceived, this, &Application::slotParseMessage);
#endif

    // create accounts and folders from a legacy desktop client or from the current config file
    setupAccountsAndFolders();
    applyRequestedSyncPaused();

    if (AccountSetupCommandLineManager::instance()->isCommandLineParsed()) {
        if (!AccountSetupCommandLineManager::instance()->setupAccountFromCommandLine()) {
            qCWarning(lcApplication()) << "setup of the account had some issues and could not be completed";
        }
        _quitInstance = true;
    }
    AccountSetupCommandLineManager::destroy();
    if (_quitInstance) {
        return;
    }

    setQuitOnLastWindowClosed(false);

    // Setting up the gui class will allow tray notifications for the
    // setup that follows, like folder setup
    _gui = new ownCloudGui(this);
    connect(_theme, &Theme::systrayUseMonoIconsChanged, _gui, &ownCloudGui::slotComputeOverallSyncStatus);
    if (_showLogWindow) {
        _gui->slotToggleLogBrowser(); // _showLogWindow is set in parseOptions.
    }

#if WITH_LIBCLOUDPROVIDERS
    _gui->setupCloudProviders();
#endif

    if (_theme->doNotUseProxy()) {
        ConfigFile().setProxyType(QNetworkProxy::NoProxy);
        const auto &allAccounts = AccountManager::instance()->accounts();
        for (const auto &accountState : allAccounts) {
            if (accountState && accountState->account()) {
                accountState->account()->setProxyType(QNetworkProxy::NoProxy);
            }
        }
    }

    _proxy.setupQtProxyFromConfig(); // folders have to be defined first, than we set up the Qt proxy.

    connect(AccountManager::instance(), &AccountManager::accountAdded,
        this, &Application::slotAccountStateAdded);
    connect(AccountManager::instance(), &AccountManager::accountRemoved,
        this, &Application::slotAccountStateRemoved);
    const auto accounts = AccountManager::instance()->accounts();
    for (const auto &ai : accounts) {
        slotAccountStateAdded(ai.data());
    }

    connect(FolderMan::instance()->socketApi(), &SocketApi::shareCommandReceived,
        _gui.data(), &ownCloudGui::slotShowShareDialog);

    connect(FolderMan::instance()->socketApi(), &SocketApi::governanceLabelsCommandReceived,
            _gui.data(), &ownCloudGui::slotShowGovernanceLabelsDialog);

    connect(FolderMan::instance()->socketApi(), &SocketApi::fileActivityCommandReceived,
        _gui.data(), &ownCloudGui::slotShowFileActivityDialog);

    connect(FolderMan::instance()->socketApi(), &SocketApi::fileActionsCommandReceived,
            _gui.data(), &ownCloudGui::slotShowFileActionsDialog);

    connect(FolderMan::instance()->socketApi(), &SocketApi::resolveConflictCommandReceived,
            _gui.data(), &ownCloudGui::slotResolveConflict);

    connect(FolderMan::instance()->socketApi(), &SocketApi::moveItemCommandReceived,
            _gui.data(), &ownCloudGui::slotMoveItem);

    // startup procedure.
    connect(&_checkConnectionTimer, &QTimer::timeout, this, &Application::slotCheckConnection);
    _checkConnectionTimer.setInterval(ConnectionValidator::DefaultCallingIntervalMsec); // check for connection every 32 seconds.
    _checkConnectionTimer.start();
    // Also check immediately
    QTimer::singleShot(0, this, &Application::slotCheckConnection);

    // Can't use onlineStateChanged because it is always true on modern systems because of many interfaces
    const auto networkInformation = NetworkInformation::loadBackend();
    if (networkInformation && networkInformation->supports(QNetworkInformation::Feature::Reachability)) {
        connect(networkInformation, &QNetworkInformation::reachabilityChanged, this, &Application::slotSystemOnlineConfigurationChanged);
    } else {
        qCInfo(lcApplication) << "Network reachability is not reported, relying on periodic connection checks";
    }

#if defined(BUILD_UPDATER)
    // Update checks
    auto *updaterScheduler = new UpdaterScheduler(this);
    connect(updaterScheduler, &UpdaterScheduler::updaterAnnouncement,
        _gui.data(), &ownCloudGui::slotShowTrayUpdateMessage);
    connect(updaterScheduler, &UpdaterScheduler::requestRestart,
        _folderManager.data(), &FolderMan::slotScheduleAppRestart);
#endif

    // Cleanup at Quit.
    connect(this, &QCoreApplication::aboutToQuit, this, &Application::slotCleanup);

    // Allow other classes to hook into isShowingSettingsDialog() signals (re-auth widgets, for example)
    connect(_gui.data(), &ownCloudGui::isShowingSettingsDialog, this, &Application::slotGuiIsShowingSettings);

    _gui->createTray();

    handleUriFromOptions();

#ifdef Q_OS_MACOS
    // If any sync folder needs sandbox reapproval after upgrading to v33+,
    // automatically open the settings dialog on the first affected account
    // so the user is guided to grant access as quickly as possible.
    for (const auto &folder : FolderMan::instance()->map()) {
        if (folder->needsSandboxBookmark()) {
            QTimer::singleShot(0, _gui.data(), &ownCloudGui::slotShowSettingsForSandboxReapproval);
            break;
        }
    }
#endif

#if defined(BUILD_FILE_PROVIDER_MODULE)
    Mac::FileProvider::instance();

    // Instantiating the settings controller runs its startup migrations: initialising
    // the app-level File Provider mode flag, and — on macOS 13 Ventura, where the file
    // provider feature is unsupported — gracefully tearing down any pre-existing VFS
    // domains.
    Mac::FileProviderSettingsController::instance();

    if (Mac::FileProvider::available()) {
        Mac::FileProvider::instance()->configureXPC();

        // Deferred so that the event loop is running: reconciles the file provider
        // domains with the app-level mode and, if both File Provider mode and classic
        // sync folders are configured, asks the user which one to keep.
        QTimer::singleShot(0, this, [] {
            Mac::FileProviderSettingsController::instance()->performStartupReconciliation();
        });
    }
#endif

#if defined(Q_OS_MACOS)
    // Initialize FinderSync XPC
    _finderSyncService = std::make_unique<Mac::FinderSyncService>(this);
    _finderSyncService->setSocketApi(FolderMan::instance()->socketApi());

    // Reconcile the broker login item before the listener needs it. Its registration lives in
    // the system's Background Task Management database rather than in our config, so it can
    // already be registered from a previous version, or switched off by the user — neither of
    // which we can assume either way.
    qCInfo(lcApplication) << "FinderSync broker login item is"
                          << Mac::FinderSyncBrokerRegistrar::describe(Mac::FinderSyncBrokerRegistrar::status());

    switch (Mac::FinderSyncBrokerRegistrar::ensureRegistered()) {
    case Mac::FinderSyncBrokerRegistrar::Status::Enabled:
        break;
    case Mac::FinderSyncBrokerRegistrar::Status::RequiresApproval:
        qCWarning(lcApplication) << "FinderSync broker login item needs approval in System Settings; "
                                    "Finder badges and the context menu will not work until then";
        break;
    case Mac::FinderSyncBrokerRegistrar::Status::NotFound:
    case Mac::FinderSyncBrokerRegistrar::Status::NotRegistered:
        // Not fatal: FinderSyncXPC retries and, if the registration is merely missing, repairs it.
        qCWarning(lcApplication) << "FinderSync broker login item is not available yet; "
                                    "the endpoint publish will retry";
        break;
    }

    _finderSyncXPC = std::make_unique<Mac::FinderSyncXPC>(this);

    if (!_finderSyncXPC->startListener(_finderSyncService.get())) {
        qCCritical(lcApplication) << "Could not start the FinderSync listener; "
                                     "Finder badges and the context menu will not work";
    }

    // Report the broker link honestly. The extension can only reach us through it, so when it
    // is down there is no Finder integration at all — and nothing else would say so.
    connect(_finderSyncXPC.get(), &Mac::FinderSyncXPC::brokerReachableChanged, this, [](bool reachable) {
        if (reachable) {
            qCInfo(lcApplication) << "FinderSync broker is reachable; the extension can connect";
        } else {
            qCCritical(lcApplication) << "FinderSync broker is not reachable; Finder badges and the "
                                         "context menu will not work until it is";
        }
    });

    // Push all currently-registered sync folder paths to a newly-connected extension.
    // The extension has no prior knowledge of active folders when it first connects,
    // so we must bootstrap it on every new connection.
    connect(_finderSyncXPC.get(), &Mac::FinderSyncXPC::extensionConnected, this, [this] {
        qCDebug(lcApplication) << "FinderSync extension connected, registering paths...";

        // Seed the bookkeeping as well as registering. Without this the first
        // folderListChanged below diffs against an empty set and unregisters nothing, so a
        // folder removed between connecting and that signal stays registered forever.
        QSet<QString> currentPaths;
        for (const auto folder : FolderMan::instance()->map()) {
            if (folder->canSync()) {
                const auto path = finderSyncRegistrationPath(folder->path());
                currentPaths.insert(path);
                _finderSyncXPC->registerPath(path);
            }
        }
        _registeredFinderSyncPaths = currentPaths;
    });

    // Keep extensions in sync as folders are added or removed at runtime.
    connect(FolderMan::instance(), &FolderMan::folderListChanged,
            this, [this](const OCC::Folder::Map &folderMap) {
        qCDebug(lcApplication) << "Folder list changed, updating FinderSync extension paths...";

        QSet<QString> currentPaths;
        for (const auto folder : std::as_const(folderMap)) {
            if (folder->canSync()) {
                const auto path = finderSyncRegistrationPath(folder->path());
                currentPaths.insert(path);
                _finderSyncXPC->registerPath(path);
            }
        }

        // Unregister paths that were removed or can no longer sync
        for (const auto &path : std::as_const(_registeredFinderSyncPaths)) {
            if (!currentPaths.contains(path)) {
                _finderSyncXPC->unregisterPath(path);
            }
        }
        _registeredFinderSyncPaths = currentPaths;
    });

    qCInfo(lcApplication) << "FinderSync XPC initialized";
#endif
}

Application::~Application()
{
    // Make sure all folders are gone, otherwise removing the
    // accounts will remove the associated folders from the settings.
    if (_folderManager) {
        _folderManager->unloadAndDeleteAllFolders();
    }

    // Remove the account from the account manager so it can be deleted.
    disconnect(AccountManager::instance(), &AccountManager::accountRemoved,
        this, &Application::slotAccountStateRemoved);
    AccountManager::instance()->shutdown();
}

void Application::setupAccountsAndFolders()
{
    _folderManager = FolderMan::instance();
    ConfigFile configFile;
    Migration::setPhase(Migration::Phase::SetupUsers);
    const auto accountsRestoreResult = restoreLegacyAccount();
    if (accountsRestoreResult == AccountManager::AccountsNotFound || accountsRestoreResult == AccountManager::AccountsRestoreFailure) {
        qCWarning(lcApplication) << "Migration result: " << accountsRestoreResult;
        qCDebug(lcApplication) << "is migration disabled?" << DISABLE_ACCOUNT_MIGRATION;
        qCWarning(lcApplication) << "No accounts were migrated, prompting user to set up accounts and folders from scratch.";
        Migration::setPhase(Migration::Phase::Done);
        return;
    }

    Migration::setPhase(Migration::Phase::SetupFolders);
    const auto foldersListSize = FolderMan::instance()->setupFolders();
    FolderMan::instance()->setSyncEnabled(true);

    const auto prettyNamesList = [](const QList<AccountStatePtr> &accounts) {
        QStringList list;
        for (const auto &account : accounts) {
            list << account->account()->prettyName().prepend("- ");
        }
        return list.join("\n");
    };

    const auto accounts = AccountManager::instance()->accounts();
    const auto accountsListSize = accounts.size();
    if (accountsRestoreResult == AccountManager::AccountsRestoreSuccessFromLegacyVersion
        && accountsListSize > 0
        && Theme::instance()->displayLegacyImportDialog()
        && !AccountManager::instance()->forceLegacyImport()) {
        const auto accountsRestoreMessage = accountsListSize > 1
            ? tr("%1 accounts", "number of accounts imported").arg(QString::number(accountsListSize))
            : tr("1 account");
        const auto foldersRestoreMessage = foldersListSize > 1
            ? tr("%1 folders", "number of folders imported").arg(QString::number(foldersListSize))
            : tr("1 folder");
        const auto messageBox = new QMessageBox(QMessageBox::Information,
                                                tr("Legacy import"),
                                                tr("Imported %1 and %2 from a legacy desktop client.\n%3",
                                                   "number of accounts and folders imported. list of users.")
                                                    .arg(accountsRestoreMessage,
                                                         foldersRestoreMessage,
                                                         prettyNamesList(accounts))
                                                );
        messageBox->setWindowModality(Qt::NonModal);
        messageBox->open();
    }

    qCWarning(lcApplication) << "Account(s) setup result:" << accountsRestoreResult;
    qCWarning(lcApplication) << foldersListSize << "folder(s) migrated";
    qCWarning(lcApplication) << accountsListSize << "account(s) migrated:" << prettyNamesList(accounts);
}

void Application::showMainDialogRemoteCommand()
{
    qCInfo(lcApplication) << "Running for" << _startedAt.elapsed() / 1000.0 << "sec";
    if (_startedAt.elapsed() < 10 * 1000) {
        // This call is mirrored with the one in int main()
        qCWarning(lcApplication) << "Ignoring MSG_SHOWMAINDIALOG, possibly double-invocation of client via session restore and auto start";
        return;
    }

           // Show the main dialog only if there is at least one account configured
    if (!AccountManager::instance()->accounts().isEmpty()) {
        showMainDialog();
    } else {
        _gui->slotNewAccountWizard();
    }
}

void Application::parseOptionsRemoteCommand(const QStringList &options)
{
    _showLogWindow = false;
    _requestedSyncPaused.reset();
    parseOptions(options, OptionSource::Forwarded);
    setupLogging();
    if (_showLogWindow) {
        _gui->slotToggleLogBrowser(); // _showLogWindow is set in parseOptions.
    }
    applyRequestedSyncPaused();
    if (_quitInstance) {
        qCInfo(lcApplication) << "Quitting because another instance was started with --quit";
        qApp->quit();
    }

    handleUriFromOptions();

    if (AccountSetupCommandLineManager::instance()->isCommandLineParsed()) {
        if (!AccountSetupCommandLineManager::instance()->setupAccountFromCommandLine()) {
            qCWarning(lcApplication()) << "setup of the account had some issues and could not be completed";
        }
    }
    AccountSetupCommandLineManager::destroy();
}

void Application::setupConfigFile()
{
    // Migrate from version <= 2.4
    setApplicationName(_theme->appNameGUI());
#ifndef QT_WARNING_DISABLE_DEPRECATED // Was added in Qt 5.9
    #define QT_WARNING_DISABLE_DEPRECATED QT_WARNING_DISABLE_GCC("-Wdeprecated-declarations")
#endif
    QT_WARNING_PUSH
    QT_WARNING_DISABLE_DEPRECATED
    QT_WARNING_POP
    setApplicationName(_theme->appName());

    auto oldDir = QStandardPaths::writableLocation(QStandardPaths::AppDataLocation);

    // macOS 10.11.x does not like trailing slash for rename/move.
    if (oldDir.endsWith('/')) {
        oldDir.chop(1);
    }

    if (!QFileInfo(oldDir).isDir()) {
        return;
    }

    auto confDir = ConfigFile().configPath();

    // macOS 10.11.x does not like trailing slash for rename/move.
    if (confDir.endsWith('/')) {
        confDir.chop(1);
    }

    qCDebug(lcApplication) << "Migrating old config from" << oldDir << "to" << confDir;
    if (!QFile::rename(oldDir, confDir)) {
        qCDebug(lcApplication) << "Failed to move the old config directory to its new location (" << oldDir << "to" << confDir << ")";

        // Try to move the files one by one
        if (QFileInfo(confDir).isDir() || QDir().mkdir(confDir)) {
            const QStringList filesList = QDir(oldDir).entryList(QDir::Files);
            qCDebug(lcApplication) << "Will move the individual files" << filesList;
            for (const auto &name : filesList) {
                if (!QFile::rename(oldDir + "/" + name,  confDir + "/" + name)) {
                    qCDebug(lcApplication) << "Fallback move of " << name << "also failed";
                }
            }
        }
    } else {
#ifndef Q_OS_WIN
        // Create a symbolic link so a downgrade of the client would still find the config.
        QFile::link(confDir, oldDir);
#endif
    }
}

AccountManager::AccountsRestoreResult Application::restoreLegacyAccount()
{
    ConfigFile cfg;
    const auto tryMigrate = !cfg.hasUserOverrideServerUrl();
    auto accountsRestoreResult = AccountManager::AccountsRestoreFailure;
    if (accountsRestoreResult = AccountManager::instance()->restore(tryMigrate);
        accountsRestoreResult == AccountManager::AccountsRestoreFailure) {
        // If there is an error reading the account settings, try again
        // after a couple of seconds, if that fails, give up.
        // (non-existence is not an error)
        Utility::sleep(5);
        if (accountsRestoreResult = AccountManager::instance()->restore(tryMigrate);
            accountsRestoreResult == AccountManager::AccountsRestoreFailure) {
            qCCritical(lcApplication) << "Could not read the account settings, quitting";
            QMessageBox::critical(
                nullptr,
                tr("Error accessing the configuration file"),
                tr("There was an error while accessing the configuration "
                   "file at %1. Please make sure the file can be accessed by your system account.")
                    .arg(ConfigFile().configFile()),
                QMessageBox::Ok
            );
            QTimer::singleShot(0, qApp, &QCoreApplication::quit);
        }
    }
    return accountsRestoreResult;
}

void Application::slotAccountStateRemoved(AccountState *accountState)
{
    if (_gui) {
        disconnect(accountState, &AccountState::stateChanged,
            _gui.data(), &ownCloudGui::slotComputeOverallSyncStatus);
        disconnect(accountState->account().data(), &Account::serverVersionChanged,
            _gui.data(), &ownCloudGui::slotTrayMessageIfServerUnsupported);
    }
    if (_folderManager) {
        disconnect(accountState, &AccountState::stateChanged,
            _folderManager.data(), &FolderMan::slotAccountStateChanged);
        disconnect(accountState->account().data(), &Account::serverVersionChanged,
            _folderManager.data(), &FolderMan::slotServerVersionChanged);
    }

    // if there is no more account, show the wizard.
    if (_gui && AccountManager::instance()->accounts().isEmpty()) {
        // allow to add a new account if there is non any more. Always think
        // about single account theming!
        OwncloudSetupWizard::runWizard(this, SLOT(slotownCloudWizardDone(int)));
    }
}

void Application::slotAccountStateAdded(AccountState *accountState)
{
    connect(accountState, &AccountState::stateChanged,
        _gui.data(), &ownCloudGui::slotComputeOverallSyncStatus);
    connect(accountState->account().data(), &Account::serverVersionChanged,
        _gui.data(), &ownCloudGui::slotTrayMessageIfServerUnsupported);
    connect(accountState, &AccountState::termsOfServiceChanged,
            _gui.data(), &ownCloudGui::slotNeedToAcceptTermsOfService);
    connect(accountState, &AccountState::stateChanged,
        _folderManager.data(), &FolderMan::slotAccountStateChanged);
    connect(accountState->account().data(), &Account::serverVersionChanged,
        _folderManager.data(), &FolderMan::slotServerVersionChanged);

    _gui->slotTrayMessageIfServerUnsupported(accountState->account());
}

void Application::slotCleanup()
{
    AccountManager::instance()->save();
    FolderMan::instance()->unloadAndDeleteAllFolders();

    _gui->slotShutdown();
    _gui->deleteLater();
}

// FIXME: This is not ideal yet since a ConnectionValidator might already be running and is in
// progress of timing out in some seconds.
// Maybe we need 2 validators, one triggered by timer, one by network configuration changes?
void Application::slotSystemOnlineConfigurationChanged(QNetworkInformation::Reachability reachability)
{
    if (!NetworkInformation::isReachable(reachability)) {
        return;
    }

    const auto list = AccountManager::instance()->accounts();
    for (const auto &accountState : list) {
        accountState->systemOnlineConfigurationChanged();
    }
}

void Application::slotCheckConnection()
{
    if (AccountManager::instance()->accounts().isEmpty()) {
        if (_suppressNextEmptyAccountCheck) {
            qCInfo(lcApplication) << "Suppressing empty-account check after handling login URI.";
            _suppressNextEmptyAccountCheck = false;
            return;
        }

        // let gui open the setup wizard
        _gui->slotOpenSettingsDialog();

        _checkConnectionTimer.stop(); // don't popup the wizard on interval;
    }
}

void Application::slotCrash()
{
    Utility::crash();
}

void Application::slotownCloudWizardDone(int res)
{
    FolderMan *folderMan = FolderMan::instance();

    // During the wizard, scheduling of new syncs is disabled
    folderMan->setSyncEnabled(true);

    if (res == QDialog::Accepted) {
        // Check connectivity of the newly created account
        _checkConnectionTimer.start();
        slotCheckConnection();

        Utility::setLaunchOnStartup(_theme->appName(), _theme->appNameGUI(), true);

        Systray::instance()->showTrayPopup();
    }
}

bool Application::hasLogOutputOverride() const
{
    return !_logFile.isEmpty() || !_logDir.isEmpty();
}

void Application::setTemporaryFolderLoggingEnabled(bool enabled)
{
    if (hasLogOutputOverride()) {
        return;
    }
    setupLogOutput(enabled);
    ConfigFile().setAutomaticLogDir(Logger::instance()->isLoggingToTemporaryFolder());
}

void Application::setupLogOutput(bool temporaryFolder)
{
    const auto config = ConfigFile();
    const auto expiry = _logExpire > 0 ? _logExpire : config.logExpire();
    auto logger = Logger::instance();
    _logFile = logger->configureLogOutput(_logFile, config.logDir(), expiry, temporaryFolder, _logDir);
    _logDir = logger->explicitLogDir();
    Q_EMIT logOutputChanged();
}

void Application::setupLogging()
{
    // might be called from second instance
    auto logger = Logger::instance();
#if defined NEXTCLOUD_DEV && NEXTCLOUD_DEV
    logger->setLogFlush(true);
    logger->setLogDebug(true);
#else
    logger->setLogFlush(_logFlush || ConfigFile().logFlush());
    logger->setLogDebug(_logDebug || ConfigFile().logDebug());
#endif

#if defined QT_DEBUG
    logger->setLogFlush(true);
    logger->setLogDebug(true);
#endif

    setupLogOutput(ConfigFile().automaticLogDir());

    qCInfo(lcApplication) << "##################" << _theme->appName()
                          << "locale:" << QLocale::system().name()
                          << "ui_lang:" << property("ui_lang")
                          << "version:" << _theme->version()
                          << "os:" << Utility::platformName()
                          << "platform:" << QApplication::platformName();
    qCInfo(lcApplication) << "Command-line options:" << diagnosticCommandLineOptions();
}

const QStringList &Application::diagnosticCommandLineOptions() const
{
    return _startupCommandLineOptions;
}

QStringList Application::summarizeCommandLineOptions() const
{
    // Command-line values can contain credentials. Report only selected parsed flags.
    auto options = QStringList{};
    if (_backgroundMode) {
        options.append(u"--background"_s);
    }
    if (_showLogWindow) {
        options.append(u"--logwindow"_s);
    }
    if (_logFlush) {
        options.append(u"--logflush"_s);
    }
    if (_debugMode) {
        options.append(u"--debug"_s);
    } else if (_logDebug) {
        options.append(u"--logdebug"_s);
    }
    return options;
}

void Application::slotParseMessage(const QByteArray &message)
{
    const auto msg = QString::fromUtf8(message);
    if (msg.startsWith(QLatin1String("MSG_PARSEOPTIONS:"))) {
        const int lengthOfMsgPrefix = 17;
        const auto options = msg.mid(lengthOfMsgPrefix).split(QLatin1Char{'|'});
        parseOptionsRemoteCommand(options);
    } else if (msg.startsWith(QLatin1String("MSG_SHOWMAINDIALOG"))) {
        showMainDialogRemoteCommand();
    }
}

void Application::slotActivateRequestedMessage(const QStringList &arguments, const QString &workingDirectory)
{
    Q_UNUSED(workingDirectory)

    if (arguments.size() == 1) {
        showMainDialogRemoteCommand();
    } else {
        parseOptionsRemoteCommand(arguments);
    }
}

QString Application::parseOptions(const QStringList &options, OptionSource source)
{
    // Accept both "--option value" and "--option=value" for every option below.
    const auto expandedOptions = Utility::expandCommandLineOptionValues(options);

    QStringListIterator it(expandedOptions);
    // skip file name;
    if (it.hasNext()) {
        it.next();
    }

    bool shouldExit = false;
    auto configDirectory = QString();

    //parse options; if help or bad option exit
    while (it.hasNext()) {
        QString option = it.next();
        if (option == QLatin1String("--help") || option == QLatin1String("-h")) {
            setHelp();
            break;
        } else if (option == QLatin1String("--quit") || option == QLatin1String("-q")) {
            _quitInstance = true;
        } else if (const auto requestedSyncPaused = requestedSyncPausedForOption(option); requestedSyncPaused.has_value()) {
            _requestedSyncPaused = requestedSyncPaused;
        } else if (option == QLatin1String("--logwindow") || option == QLatin1String("-l")) {
            _showLogWindow = true;
        } else if (option == QLatin1String("--logfile")) {
            if (it.hasNext() && !it.peekNext().startsWith(QLatin1String("--"))) {
                _logFile = it.next();
            } else {
                showHint("Log file not specified");
            }
        } else if (option == QLatin1String("--logdir")) {
            if (it.hasNext() && !it.peekNext().startsWith(QLatin1String("--"))) {
                _logDir = it.next();
            } else {
                showHint("Log dir not specified");
            }
        } else if (option == QLatin1String("--logexpire")) {
            if (it.hasNext() && !it.peekNext().startsWith(QLatin1String("--"))) {
                _logExpire = it.next().toInt();
            } else {
                showHint("Log expiration not specified");
            }
        } else if (option == QLatin1String("--logflush")) {
            _logFlush = true;
        } else if (option == QLatin1String("--logdebug")) {
            _logDebug = true;
        } else if (option == QLatin1String("--confdir")) {
            const auto confDir = it.hasNext() && !it.peekNext().startsWith(QLatin1String("--")) ? it.next() : QString{};
            if (source == OptionSource::Forwarded) {
                continue;
            }
            if (confDir.isNull()) {
                showHint("Path for confdir not specified");
            }
            configDirectory = confDir;
        } else if (option == QLatin1String("--debug")) {
            _logDebug = true;
            _debugMode = true;
        } else if (option == QLatin1String("--background")) {
            _backgroundMode = true;
        } else if (option == QLatin1String("--version") || option == QLatin1String("-v")) {
            _versionOnly = true;
        } else if (option == QLatin1String("--reverse")) {
            setLayoutDirection(layoutDirection() == Qt::LeftToRight ? Qt::RightToLeft : Qt::LeftToRight);
        } else if (option.endsWith(QStringLiteral(APPLICATION_DOTVIRTUALFILE_SUFFIX))) {
            // virtual file, open it after the Folder were created (if the app is not terminated)
            QTimer::singleShot(0, this, [this, option] { openVirtualFile(option); });
        } else if (option.startsWith(QStringLiteral(APPLICATION_URI_HANDLER_SCHEME "://"))) {
            _uriSchemeUrl = QUrl{option};
            qCInfo(lcApplication) << "Command line contains custom URI scheme request:"
                                  << "scheme=" << _uriSchemeUrl.scheme()
                                  << "host=" << _uriSchemeUrl.host()
                                  << "path=" << _uriSchemeUrl.path();
            if (!_uriSchemeUrl.isValid()) {
                _uriSchemeUrl.clear();
                const auto errorParsingUri = QStringLiteral("The supplied url '%1' is invalid!").arg(option);
                qCInfo(lcApplication) << errorParsingUri;
                showHint(errorParsingUri.toStdString());
            }
        } else if (option == QStringLiteral("--overrideserverurl")) {
            if (it.hasNext() && !it.peekNext().startsWith(QLatin1String("--"))) {
                const auto overrideUrl = it.next();
                const auto isUrlValid = (overrideUrl.startsWith(QStringLiteral("http://")) || overrideUrl.startsWith(QStringLiteral("https://")))
                    && QUrl::fromUserInput(overrideUrl).isValid();
                if (!isUrlValid) {
                    showHint("Invalid URL passed to --overrideserverurl");
                    shouldExit = true;
                } else {
                    _overrideServerUrl = overrideUrl;
                }
            } else {
                showHint("Invalid URL passed to --overrideserverurl");
            }
        } else if (option == QStringLiteral("--overridelocaldir")) {
            if (it.hasNext() && !it.peekNext().startsWith(QLatin1String("--"))) {
                const auto overrideLocalDir = it.next();
                if (!ManagedSettingsSchema::isValidOverrideLocalDir(overrideLocalDir)) {
                    showHint("Invalid path passed to --overridelocaldir, the path must be absolute");
                } else {
                    _overrideLocalDir = overrideLocalDir;
                }
            } else {
                showHint("Invalid path passed to --overridelocaldir");
            }
        } else if (option == QStringLiteral("--set-language")) {
            if (it.hasNext() && !it.peekNext().startsWith(QLatin1String("--"))) {
                _setLanguage = it.next();
            }
        }
#if !DISABLE_ACCOUNT_MIGRATION
        else if (option == QStringLiteral("--forcelegacyconfigimport")) {
            AccountManager::instance()->setForceLegacyImport(true);
        }
#endif
        else {
            QString errorMessage;
            if (!AccountSetupCommandLineManager::instance()->parseCommandlineOption(option, it, errorMessage)) {
                if (!errorMessage.isEmpty()) {
                    showHint(errorMessage.toStdString());
                    return {};
                }
                showHint("Unrecognized option '" + option.toStdString() + "'");
            }
        }
    }
    if (shouldExit) {
        std::exit(0);
    }
    return configDirectory;
}

void Application::setupConfigDirectory(const QString &directory)
{
#if defined(Q_OS_LINUX) && !KF6DBusAddons_FOUND
    if (isRunning() && !directory.isNull()) {
        // A secondary must never create or change a profile.
        if (!QFileInfo(directory).isDir() && !_helpOnly && !_versionOnly) {
            showHint("Quit the running desktop client before using --confdir");
        }
        return;
    }
#endif
    if (!directory.isNull() && !ConfigFile::setConfDir(directory)) {
        showHint("Invalid path passed to --confdir");
    }
}

std::optional<bool> Application::requestedSyncPausedForOption(const QString &option)
{
    if (option == "--pause"_L1) {
        return true;
    }
    if (option == "--resume"_L1) {
        return false;
    }
    return {};
}

void Application::applyRequestedSyncPaused()
{
    if (!_requestedSyncPaused.has_value()) {
        return;
    }

    qCInfo(lcApplication) << "Setting all sync folders paused from the command line:" << *_requestedSyncPaused;
    FolderMan::instance()->setSyncPausedForAllFolders(*_requestedSyncPaused);
}

// Helpers for displaying messages. Note that there is no console on Windows.
#ifdef Q_OS_WIN
// Format as <pre> HTML
static inline void toHtml(QString &t)
{
    t.replace(QLatin1Char('&'), QLatin1String("&amp;"));
    t.replace(QLatin1Char('<'), QLatin1String("&lt;"));
    t.replace(QLatin1Char('>'), QLatin1String("&gt;"));
    t.insert(0, QLatin1String("<html><pre>"));
    t.append(QLatin1String("</pre></html>"));
}

static void displayHelpText(QString t) // No console on Windows.
{
    toHtml(t);
    QMessageBox::information(nullptr, Theme::instance()->appNameGUI(), t);
}

#else

static void displayHelpText(const QString &t)
{
    std::cout << qUtf8Printable(t);
}
#endif

void Application::showHelp()
{
    setHelp();
    QString helpText;
    QTextStream stream(&helpText);
    stream << _theme->appName()
           << QLatin1String(" version ")
           << _theme->version() << Qt::endl;

    stream << QLatin1String("File synchronisation desktop utility.") << Qt::endl
           << Qt::endl
           << QLatin1String(optionsC);

    displayHelpText(helpText);
}

void Application::showVersion()
{
    displayHelpText(Theme::instance()->versionSwitchOutput());
}

bool Application::isRunning() const
{
#if defined KF6DBusAddons_FOUND && KF6DBusAddons_FOUND
    return false;
#else
    return _singleInstanceService && !_singleInstanceService->isPrimaryInstance();
#endif
}

QStringList Application::argumentsForPrimaryInstance() const
{
#if defined(Q_OS_LINUX) && !KF6DBusAddons_FOUND
    // Both flags only affect startup. A configuration path can also contain the message delimiter.
    auto options = Utility::expandCommandLineOptionValues(arguments());
    options.removeAll("--background"_L1);
    constexpr auto optionAndValue = 2;
    for (auto index = options.indexOf("--confdir"_L1); index >= 0; index = options.indexOf("--confdir"_L1, index)) {
        options.remove(index, optionAndValue);
    }
    return options;
#else
    return arguments();
#endif
}

bool Application::sendMessage(const QString &message)
{
#if defined KF6DBusAddons_FOUND && KF6DBusAddons_FOUND
    Q_UNUSED(message)

    return true;
#else
    return _singleInstanceService && _singleInstanceService->sendMessage(message.toUtf8());
#endif
}

void Application::showHint(std::string errorHint)
{
    static QString binName = QFileInfo(QCoreApplication::applicationFilePath()).fileName();
    std::cerr << errorHint << std::endl;
    std::cerr << "Try '" << binName.toStdString() << " --help' for more information" << std::endl;
    std::exit(1);
}

bool Application::debugMode()
{
    return _debugMode;
}

bool Application::backgroundMode() const
{
    return _backgroundMode;
}

void Application::setHelp()
{
    _helpOnly = true;
}

void Application::handleUriFromOptions()
{
    if (!_uriSchemeUrl.isValid()) {
        qCDebug(lcApplication) << "No pending custom URI scheme request from command line options.";
        return;
    }

    handleUriSchemeRequest(_uriSchemeUrl);
    _uriSchemeUrl.clear();
}

bool Application::handleUriSchemeRequest(const QUrl &url)
{
    const auto parsedUri = UriSchemeHandler::parseUri(url);
    const auto suppressEmptyAccountCheck = parsedUri.action == UriSchemeHandler::Action::Login
        && AccountManager::instance()->accounts().isEmpty();
    const auto wasCheckConnectionTimerActive = _checkConnectionTimer.isActive();
    if (suppressEmptyAccountCheck) {
        _suppressNextEmptyAccountCheck = true;
        _checkConnectionTimer.stop();
    }

    const auto handled = UriSchemeHandler::handleUri(url);
    if (!handled && suppressEmptyAccountCheck) {
        _suppressNextEmptyAccountCheck = false;
        if (wasCheckConnectionTimerActive) {
            _checkConnectionTimer.start();
        }
    }

    return handled;
}

QString enforcedLanguage()
{
    const ConfigFile cfg;
    const auto configLanguage = cfg.language();
    if (!configLanguage.isEmpty()) {
        // always prefer value from configuration
        return configLanguage;
    }

    return Theme::instance()->enforcedLocale();
}

void Application::setupTranslations()
{
    auto translator = std::make_unique<QTranslator>();
    auto qtTranslator = std::make_unique<QTranslator>();
    auto qtkeychainTranslator = std::make_unique<QTranslator>();

    const auto trPath = applicationTrPath();
    const auto trFolder = QDir{trPath};
    if (!trFolder.exists()) {
        qCWarning(lcApplication()) << trPath << "folder containing translations is missing. Impossible to load translations";
        return;
    }

    qCInfo(lcApplication) << "System UI languages are:" << QLocale::system().uiLanguages();
    auto choosenLanguage = enforcedLanguage();
    if (choosenLanguage.isEmpty()) {
        for(const auto &localeToTest : QLocale::system().uiLanguages(QLocale::TagSeparator::Underscore)){
            const auto trFile = QString{QLatin1String{"client_"} + localeToTest};
            qCDebug(lcApplication()) << "trying to load" << localeToTest << "in" << trFile << "from" << trPath;
            if (translator->load(trFile, trPath)) {
                choosenLanguage = localeToTest;
                break;
            }
        }
    } else {
        const QString trFile = QLatin1String("client_") + choosenLanguage;
        qCDebug(lcApplication()) << "trying to load" << choosenLanguage << "in" << trFile << "from" << trPath;
        static_cast<void>(translator->load(trFile, trPath));
    }

    qCInfo(lcApplication) << "selected application language:" << choosenLanguage;
    if (!translator->isEmpty() || choosenLanguage.startsWith(QLatin1String("en"))) {
        // Permissive approach: Qt and keychain translations
        // may be missing, but Qt translations must be there in order
        // for us to accept the language. Otherwise, we try with the next.
        // "en" is an exception as it is the default language and may not
        // have a translation file provided.
        qCInfo(lcApplication) << "Using" << choosenLanguage << "translation";
        setProperty("ui_lang", choosenLanguage);
        const QString qtTrPath = QLibraryInfo::path(QLibraryInfo::TranslationsPath);
        const QString qtTrFile = QLatin1String("qt_") + choosenLanguage;
        const QString qtBaseTrFile = QLatin1String("qtbase_") + choosenLanguage;
        if (!qtTranslator->load(qtTrFile, qtTrPath)) {
            if (!qtTranslator->load(qtTrFile, trPath)) {
                if (!qtTranslator->load(qtBaseTrFile, qtTrPath)) {
                    if (!qtTranslator->load(qtBaseTrFile, trPath)) {
                        qCDebug(lcApplication()) << "impossible to load Qt translation catalog" << qtBaseTrFile;
                    }
                }
            }
        }
        const QString qtkeychainTrFile = QLatin1String("qtkeychain_") + choosenLanguage;
        if (!qtkeychainTranslator->load(qtkeychainTrFile, qtTrPath)) {
            if (!qtkeychainTranslator->load(qtkeychainTrFile, trPath)) {
                qCDebug(lcApplication()) << "impossible to load QtKeychain translation catalog" << qtkeychainTrFile;
            }
        }
        if (!translator->isEmpty()) {
            translator->setParent(this);
            installTranslator(translator.release());
        }

        if (!qtTranslator->isEmpty()) {
            qtTranslator->setParent(this);
            installTranslator(qtTranslator.release());
        }

        if (!qtkeychainTranslator->isEmpty()) {
            qtkeychainTranslator->setParent(this);
            installTranslator(qtkeychainTranslator.release());
        }
    } else {
        qCWarning(lcApplication()) << "translation catalog failed to load";
        const auto folderContent = trFolder.entryList();
        qCDebug(lcApplication()) << "folder content" << folderContent.join(QStringLiteral(", "));
    }
    if (property("ui_lang").isNull()) {
        setProperty("ui_lang", "C");
    }
}

bool Application::giveHelp()
{
    return _helpOnly;
}

bool Application::versionOnly()
{
    return _versionOnly;
}

void Application::showMainDialog()
{
    _gui->slotOpenMainDialog();
}

void Application::slotGuiIsShowingSettings()
{
    Q_EMIT isShowingSettingsDialog();
}

void Application::openVirtualFile(const QString &filename)
{
    QString virtualFileExt = QStringLiteral(APPLICATION_DOTVIRTUALFILE_SUFFIX);
    if (!filename.endsWith(virtualFileExt)) {
        qWarning(lcApplication) << "Can only handle file ending in .owncloud. Unable to open" << filename;
        return;
    }
    auto folder = FolderMan::instance()->folderForPath(filename);
    if (!folder) {
        qWarning(lcApplication) << "Can't find sync folder for" << filename;
        // TODO: show a QMessageBox for errors
        return;
    }
    QString relativePath = QDir::cleanPath(filename).mid(folder->cleanPath().length() + 1);
    folder->implicitlyHydrateFile(relativePath);
    QString normalName = filename.left(filename.size() - virtualFileExt.size());
    auto con = QSharedPointer<QMetaObject::Connection>::create();
    *con = connect(folder, &Folder::syncFinished, folder, [folder, con, normalName] {
        folder->disconnect(*con);
        if (QFile::exists(normalName)) {
            QDesktopServices::openUrl(QUrl::fromLocalFile(normalName));
        }
    });
}

void Application::tryTrayAgain()
{
    qCInfo(lcApplication) << "Trying tray icon, tray available:" << QSystemTrayIcon::isSystemTrayAvailable();
    _gui->hideAndShowTray();
}

bool Application::event(QEvent *event)
{
    if (event->type() == QEvent::FileOpen) {
        const auto openEvent = dynamic_cast<QFileOpenEvent *>(event);
        qCDebug(lcApplication) << "macOS: Received a QFileOpenEvent";

        if(!openEvent->file().isEmpty()) {
            qCDebug(lcApplication) << "QFileOpenEvent" << openEvent->file();
            // virtual file, open it after the Folder were created (if the app is not terminated)
            const auto fn = openEvent->file();
            QTimer::singleShot(0, this, [this, fn] { openVirtualFile(fn); });
        } else if (!openEvent->url().isEmpty() && openEvent->url().isValid()) {
            // On macOS, Qt does not handle receiving a custom URI as it does on other systems (as an application argument).
            // Instead, it sends out a QFileOpenEvent. We therefore need custom handling for our URI handling on macOS.
            qCInfo(lcApplication) << "macOS QFileOpenEvent contains custom URI scheme request:"
                                  << "scheme=" << openEvent->url().scheme()
                                  << "host=" << openEvent->url().host()
                                  << "path=" << openEvent->url().path();
            handleUriSchemeRequest(openEvent->url());
        } else {
            const auto errorParsingLocalFileEditingUrl = QStringLiteral("The supplied url for local file editing '%1' is invalid!").arg(openEvent->url().toString());
            qCInfo(lcApplication) << errorParsingLocalFileEditingUrl;
            showHint(errorParsingLocalFileEditingUrl.toStdString());
        }
    } else if (event->type() == QEvent::ApplicationPaletteChange) {
        qCInfo(lcApplication) << "application palette changed";
        Q_EMIT systemPaletteChanged();
    } else if (event->type() == QEvent::Quit) {
#ifdef Q_OS_MACOS
        qCInfo(lcApplication) << "Quit requested:" << Mac::currentQuitRequestDescription();
#else
        qCInfo(lcApplication) << "Quit requested";
#endif
    }
    return QGuiApplication::event(event);
}

} // namespace OCC
