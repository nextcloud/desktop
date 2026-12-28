/*
 * SPDX-FileCopyrightText: 2018 Nextcloud GmbH and Nextcloud contributors
 * SPDX-FileCopyrightText: 2014 ownCloud GmbH
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#ifndef APPLICATION_H
#define APPLICATION_H

#include "owncloudgui.h"
#include "progressdispatcher.h"
#include "clientproxy.h"
#include "folderman.h"

#ifdef Q_OS_MACOS
#include "macOS/singleinstancemanager_mac.h"
#elif defined(Q_OS_LINUX) && !KF6DBusAddons_FOUND
#include "linuxsingleapplication.h"
#else
#include <KDSingleApplication>
#endif

#if defined KF6DBusAddons_FOUND && KF6DBusAddons_FOUND
#include <KDBusService>
#endif

#include <QApplication>
#include <QPointer>
#include <QQueue>
#include <QSet>
#include <QTimer>
#include <QElapsedTimer>
#include <QNetworkInformation>

#include <memory>
#include <optional>

class QMessageBox;
class QSystemTrayIcon;
class QSocket;

namespace OCC {

Q_DECLARE_LOGGING_CATEGORY(lcApplication)

class Theme;
class Folder;
class ShellExtensionsServer;
class SslErrorDialog;

#if defined(Q_OS_MACOS)
namespace Mac {
class FinderSyncXPC;
class FinderSyncService;
}
#endif

/**
 * @brief The Application class
 * @ingroup gui
 */
class Application : public QApplication
{
    Q_OBJECT
public:
    explicit Application(int &argc, char **argv);
    ~Application() override;

    bool giveHelp();
    void showHelp();
    void showHint(std::string errorHint);
    bool debugMode();
    [[nodiscard]] bool backgroundMode() const;
    [[nodiscard]] const QStringList &diagnosticCommandLineOptions() const;
    bool versionOnly(); // only display the version?
    void showVersion();

    [[nodiscard]] bool isRunning() const;
    [[nodiscard]] QStringList argumentsForPrimaryInstance() const;

    bool sendMessage(const QString &message);

    void showMainDialog();
    bool handleUriSchemeRequest(const QUrl &url);
    [[nodiscard]] bool hasLogOutputOverride() const;
    void setTemporaryFolderLoggingEnabled(bool enabled);

    [[nodiscard]] ownCloudGui *gui() const;

#if defined(Q_OS_MACOS)
    [[nodiscard]] Mac::FinderSyncXPC *finderSyncXPC() const;
#endif

    bool event(QEvent *event) override;

    /**
     * Returns the paused state of all sync folders that a command-line option
     * asks for: true for --pause, false for --resume, no value for any other option.
     */
    [[nodiscard]] static std::optional<bool> requestedSyncPausedForOption(const QString &option);

public Q_SLOTS:
    // TODO: this should not be public
    void slotownCloudWizardDone(int);
    void slotCrash();
    /**
     * Will download a virtual file, and open the result.
     * The argument is the filename of the virtual file (including the extension)
     */
    void openVirtualFile(const QString &filename);

    /// Attempt to show() the tray icon again. Used if no systray was available initially.
    void tryTrayAgain();

protected:
    enum class OptionSource {
        Startup,
        Forwarded,
    };
    QString parseOptions(const QStringList &options, OptionSource source);
    void setupTranslations();
    void setupLogging();

Q_SIGNALS:
    void folderRemoved();
    void folderStateChanged(OCC::Folder *);
    void isShowingSettingsDialog();
    void systemPaletteChanged();
    void logOutputChanged();

protected Q_SLOTS:
    void slotParseMessage(const QByteArray &msg);
    void slotActivateRequestedMessage(const QStringList &arguments, const QString &workingDirectory);
    void slotCheckConnection();
    void slotCleanup();
    void slotAccountStateAdded(OCC::AccountState *accountState);
    void slotAccountStateRemoved(OCC::AccountState *accountState);
    void slotSystemOnlineConfigurationChanged(QNetworkInformation::Reachability reachability);
    void slotGuiIsShowingSettings();

private:
    friend class ApplicationTestAccess;

    enum class StartupMode {
        Desktop,
        OptionsOnly,
    };
    Application(int &argc, char **argv, StartupMode startupMode);

    void setHelp();
    void setupConfigDirectory(const QString &directory);
    void setupLogOutput(bool temporaryFolder);
    [[nodiscard]] QStringList summarizeCommandLineOptions() const;

    void handleUriFromOptions();

    AccountManager::AccountsRestoreResult restoreLegacyAccount();
    void setupConfigFile();
    void setupAccountsAndFolders();

    void showMainDialogRemoteCommand();
    void parseOptionsRemoteCommand(const QStringList &options);
    void applyRequestedSyncPaused();

    /**
     * Maybe a newer version of the client was used with this config file:
     * if so, backup, confirm with user and remove the config that can't be read.
     */
    bool configVersionMigration();

    QPointer<ownCloudGui> _gui;

#ifdef Q_OS_MACOS
    using SingleInstanceService = OCC::SingleInstanceManager;
#elif defined KF6DBusAddons_FOUND && KF6DBusAddons_FOUND
    using SingleInstanceService = KDBusService;
#elif defined(Q_OS_LINUX)
    using SingleInstanceService = LinuxSingleApplication;
#else
    using SingleInstanceService = KDSingleApplication;
#endif
    std::unique_ptr<SingleInstanceService> _singleInstanceService;

    Theme *_theme;

    bool _helpOnly = false;
    bool _versionOnly = false;

    QElapsedTimer _startedAt;

    // options from command line:
    QStringList _startupCommandLineOptions;
    bool _showLogWindow = false;
    bool _quitInstance = false;
    std::optional<bool> _requestedSyncPaused;
    QString _logFile;
    QString _logDir;
    int _logExpire = 0;
    bool _logFlush = false;
    bool _logDebug = false;
    bool _userTriggeredConnect = false;
    bool _debugMode = false;
    bool _backgroundMode = false;
    bool _suppressNextEmptyAccountCheck = false;
    QUrl _uriSchemeUrl;

    ClientProxy _proxy;

    QTimer _checkConnectionTimer;

    QString _overrideServerUrl;
    QString _overrideLocalDir;
    QString _setLanguage;

    QPointer<FolderMan> _folderManager;
#if defined(Q_OS_WIN)
    QScopedPointer<ShellExtensionsServer> _shellExtensionsServer;
#endif
#if defined(Q_OS_MACOS)
    std::unique_ptr<Mac::FinderSyncXPC> _finderSyncXPC;
    std::unique_ptr<Mac::FinderSyncService> _finderSyncService;
    QSet<QString> _registeredFinderSyncPaths;
#endif
};

} // namespace OCC

#endif // APPLICATION_H
