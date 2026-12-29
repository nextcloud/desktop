/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "advancedsettings.h"
#include "ui_advancedsettings.h"

#include "account.h"
#include "accountmanager.h"
#include "application.h"
#include "capabilities.h"
#include "common/syncjournaldb.h"
#include "common/utility.h"
#include "common/vfs.h"
#include "configfile.h"
#include "folder.h"
#include "folderman.h"
#include "ignorelisteditor.h"
#include "logger.h"
#include "owncloudgui.h"
#include "settingspanelstyle.h"
#include "theme.h"

#include "archive/anonymizer.h"
#include "archive/debugarchiveanonymizer.h"
#include "archive/journalnamecollector.h"
#include "version.h"

#ifdef BUILD_FILE_PROVIDER_MODULE
#include "macOS/fileproviderutils.h"
#endif

#ifdef Q_OS_MACOS
#include "macOS/macsandboxfilepicker.h"
#endif

#include <KZip>

#include <QAbstractButton>
#include <QDateTime>
#include <QDebug>
#include <QDir>
#include <QDirIterator>
#include <QFile>
#include <QFileDialog>
#include <QFileInfo>
#include <QFutureWatcher>
#include <QLabel>
#include <QLoggingCategory>
#include <QMessageBox>
#include <QOperatingSystemVersion>
#include <QPointer>
#include <QScopedValueRollback>
#include <QSpinBox>
#include <QStandardPaths>
#include <QStringList>
#include <QStyle>
#include <QSysInfo>
#include <QTemporaryDir>
#include <QVector>
#include <QtConcurrent>

#include <algorithm>
#include <chrono>
#include <memory>

Q_LOGGING_CATEGORY(lcAdvancedSettings, "nextcloud.settings.advanced")

using namespace Qt::StringLiterals;

namespace
{
struct ZipEntry {
    QString localFilename;
    QString zipFilename;
};

void seedAnonymizer(OCC::Anonymizer &anonymizer)
{
    // A stock server reports these values, which are not a brand, so only custom values are hidden.
    const auto stockName = QStringLiteral("Nextcloud");
    const auto stockSlogan = QStringLiteral("a safe home for all your data");
    const auto stockHost = QStringLiteral("nextcloud.com");

    const auto theme = OCC::Theme::instance();
    // The stock name identifies nobody, so only a white label brand is hidden.
    if (theme->isBranded()) {
        anonymizer.seedApplicationName(theme->appNameGUI());
        // The short name only leaks a brand; keep the generic "nextcloud" log category prefix readable.
        anonymizer.seedApplicationName(theme->appName());
    }

    const auto accounts = OCC::AccountManager::instance()->accounts();
    for (const auto &accountState : accounts) {
        const auto account = accountState->account();
        if (!account) {
            continue;
        }
        anonymizer.seedServer(account->url().toString());
        anonymizer.seedUser(account->davUser());
        anonymizer.seedUser(account->davDisplayName());
        anonymizer.seedUser(account->displayName());
        if (account->credentials()) {
            anonymizer.seedUser(account->userFromCredentials());
        }
        // Accounts keep their own proxy, next to the global one seeded below.
        anonymizer.seedServer(account->proxyHostName());
        anonymizer.seedServer(account->accountProxyHostName());
        anonymizer.seedUser(account->proxyUser());
        // The server version is four numbers and would otherwise be scrubbed as an IPv4 address.
        anonymizer.protect(account->serverVersion());

        const auto themingMap = account->capabilities().serverThemingMap();
        const auto themingValue = [&themingMap](const QString &key) {
            return themingMap.value(key).toString();
        };

        for (const auto &key : {u"name"_s, u"productName"_s}) {
            if (themingValue(key) == stockName) {
                continue;
            }

            anonymizer.seedApplicationName(themingValue(key));
        }

        if (themingValue(u"slogan"_s) != stockSlogan) {
            anonymizer.seedApplicationName(themingValue(u"slogan"_s));
        }

        for (const auto &key : {u"url"_s, u"imprintUrl"_s, u"privacyUrl"_s}) {
            if (QUrl(themingValue(key)).host() == stockHost) {
                continue;
            }

            anonymizer.seedServer(themingValue(key));
        }
    }

    const OCC::ConfigFile configFile;
    anonymizer.seedServer(configFile.proxyHostName());
    anonymizer.seedUser(configFile.proxyUser());

    anonymizer.seedUser(QFileInfo(QDir::homePath()).fileName());

    // The machine name shows up in logs and paths, for example "workstation.local".
    const auto machineHostName = QSysInfo::machineHostName();
    const auto shortHostName = machineHostName.section(u'.', 0, 0);
    const auto isLocalhost = shortHostName.compare(u"localhost"_s, Qt::CaseInsensitive) == 0;
    // A default name such as "ubuntu" is also the system or app name in ordinary log text, so the short name stays readable then.
    const auto isCommonWord = isLocalhost || QSysInfo::prettyProductName().contains(shortHostName, Qt::CaseInsensitive)
        || shortHostName.compare(theme->appName(), Qt::CaseInsensitive) == 0 || shortHostName.compare(theme->appNameGUI(), Qt::CaseInsensitive) == 0;
    if (!isLocalhost && (!isCommonWord || machineHostName != shortHostName)) {
        anonymizer.seedUser(machineHostName);
    }
    if (!isCommonWord) {
        anonymizer.seedUser(shortHostName);
    }

    const auto homePrefix = QDir::homePath() + QLatin1Char('/');
    const auto folders = OCC::FolderMan::instance()->map().values();
    for (const auto folder : folders) {
        anonymizer.seedPath(folder->path());
        anonymizer.seedPath(folder->remotePath());
        // Logs also print the sync root relative to the home folder, e.g. "Documents/Nextcloud".
        if (folder->path().startsWith(homePrefix)) {
            anonymizer.seedPath(folder->path().mid(homePrefix.size()));
        }
    }
    anonymizer.seedPath(QDir::homePath());

    // The client's own file name helps support and is not user content.
    anonymizer.protect(QStringLiteral(".sync-exclude.lst"));
    anonymizer.protect(QStringLiteral(MIRALL_VERSION_STRING));
    anonymizer.protect(QString::fromLatin1(MIRALL_STRINGIFY(MIRALL_VERSION_FULL)));
    anonymizer.protect(QString::fromLatin1(qVersion()));
}

struct LogFile {
    QFileInfo fileInfo;
    QString zipPrefix;
};

// The log folder, plus the temporary capture folder when logging has moved on from it.
QList<LogFile> debugArchiveLogFiles()
{
    const auto logger = OCC::Logger::instance();
    const auto logDir = logger->logDir();
    QList<LogFile> logFiles;
    const auto addDirectory = [&logFiles](const QString &path, const QString &zipPrefix, const QStringList &nameFilters = {}) {
        const auto files = QDir(path).entryInfoList(nameFilters, QDir::Files);
        for (const auto &fileInfo : files) {
            logFiles.append({fileInfo, zipPrefix});
        }
    };

    if (!logDir.isEmpty()) {
        addDirectory(logDir, u"logs/"_s);
    } else if (!logger->logFile().isEmpty()) {
        logFiles.append({QFileInfo(logger->logFile()), {}});
    }

    const auto temporaryLogDir = logger->lastTemporaryLogDir();
    if (!temporaryLogDir.isEmpty() && (logDir.isEmpty() || QDir(temporaryLogDir) != QDir(logDir))) {
        addDirectory(temporaryLogDir, u"temporary-logs/"_s, {u"*_nextcloud.log.*"_s, u"*_permanent_delete.log.*"_s});
    }
    return logFiles;
}

// A log folder can also hold earlier debug archives and their private lookup files, which are not logs.
bool isDebugArchiveOutput(const QFileInfo &fileInfo)
{
    return fileInfo.suffix().compare(u"zip", Qt::CaseInsensitive) == 0 || fileInfo.fileName().endsWith(u"-lookup.txt");
}

QList<QPointer<OCC::SyncJournalDb>> folderJournals()
{
    QList<QPointer<OCC::SyncJournalDb>> journals;
    const auto folders = OCC::FolderMan::instance()->map().values();
    for (const auto folder : folders) {
        journals.append(folder->journalDb());
    }
    return journals;
}

// The macOS sandbox only allows the chosen archive file, so the lookup file falls back to the app data folder.
QString writeLookupFile(const OCC::Anonymizer &anonymizer, const QString &archivePath)
{
    const auto lookupName = QStringLiteral("%1-lookup.txt").arg(QFileInfo(archivePath).fileName());
    const auto nextToArchive = QFileInfo(archivePath).absoluteDir().filePath(lookupName);
    if (OCC::DebugArchiveAnonymizer::writeLookupTable(anonymizer, nextToArchive)) {
        return nextToArchive;
    }

    const auto appDataDirectory = QStandardPaths::writableLocation(QStandardPaths::AppLocalDataLocation);
    const auto inAppData = QDir(appDataDirectory).filePath(lookupName);
    if (QDir().mkpath(appDataDirectory) && OCC::DebugArchiveAnonymizer::writeLookupTable(anonymizer, inAppData)) {
        return inAppData;
    }
    qCWarning(lcAdvancedSettings) << "Failed to write anonymization lookup table for" << archivePath;
    return {};
}

// The files of a debug archive, ready to be zipped without a worker. Anonymized copies live in the staging directory,
// a complete archive points at the original files.
struct StagedDebugArchive {
    std::shared_ptr<QTemporaryDir> stagingDirectory;
    QVector<ZipEntry> entries;
    QStringList skippedFiles; // files left out because they could not be anonymized or added
    bool anonymized = false;
    OCC::Anonymizer anonymizer;
    QString errorMessage;
};

struct DebugArchiveResult {
    bool success = false;
    QString errorMessage;
    QString lookupFile; // empty when it could not be written or the archive is not anonymized
    QStringList skippedFiles;
};

constexpr auto stagingDirectoryPrefix = "debug-archive"_L1;
constexpr auto stagingDirectoryPattern = "debug-archive.*"_L1;
constexpr auto staleStagingDirectoryAge = std::chrono::hours(24);

// A crash or kill leaves its staging folder behind. The age limit keeps the folder of a run that is still going.
void removeStaleStagingDirectories(const QDir &cacheDirectory)
{
    const auto staleBefore = QDateTime::currentDateTime().addSecs(-std::chrono::duration_cast<std::chrono::seconds>(staleStagingDirectoryAge).count());
    const auto candidates = cacheDirectory.entryInfoList(QStringList{QString(stagingDirectoryPattern)}, QDir::Dirs | QDir::NoDotAndDotDot);
    for (const auto &candidate : candidates) {
        if (candidate.lastModified() < staleBefore) {
            QDir(candidate.absoluteFilePath()).removeRecursively();
        }
    }
}

std::shared_ptr<StagedDebugArchive> createStagedArchive()
{
    auto staged = std::make_shared<StagedDebugArchive>();
    // Staged logs can be large and the system temp folder is often a small tmpfs, so the cache folder comes first.
    const auto cacheDirectory = QStandardPaths::writableLocation(QStandardPaths::CacheLocation);
    if (!cacheDirectory.isEmpty() && QDir().mkpath(cacheDirectory)) {
        removeStaleStagingDirectories(QDir(cacheDirectory));
        staged->stagingDirectory = std::make_shared<QTemporaryDir>(QDir(cacheDirectory).filePath(QString(stagingDirectoryPrefix)));
    }
    if (!staged->stagingDirectory || !staged->stagingDirectory->isValid()) {
        staged->stagingDirectory = std::make_shared<QTemporaryDir>();
    }
    if (!staged->stagingDirectory->isValid()) {
        staged->errorMessage = QObject::tr("Could not create a temporary staging directory!");
    }
    return staged;
}

void stageText(StagedDebugArchive &staged, const QString &name, const QString &content)
{
    const auto stagedPath = staged.stagingDirectory->filePath(name);
    const auto bytes = content.toUtf8();
    QFile stagedFile(stagedPath);
    if (stagedFile.open(QIODevice::WriteOnly) && stagedFile.write(bytes) == bytes.size()) {
        staged.entries.append({stagedPath, name});
    } else {
        staged.skippedFiles.append(name);
    }
}

std::shared_ptr<StagedDebugArchive> collectCompleteDebugArchive(const QString &clientParameters, const QString &buildInfo)
{
    auto staged = createStagedArchive();
    if (!staged->errorMessage.isEmpty()) {
        return staged;
    }
    auto &entries = staged->entries;
    const auto addFile = [&entries](const QFileInfo &fileInfo, const QString &zipPrefix = {}) {
        entries.append({fileInfo.absoluteFilePath(), zipPrefix + fileInfo.fileName()});
    };

    addFile(QFileInfo(OCC::ConfigFile().configFile()));

    for (const auto &logFile : debugArchiveLogFiles()) {
        addFile(logFile.fileInfo, logFile.zipPrefix);
    }

    const auto folders = OCC::FolderMan::instance()->map().values();
    for (const auto folder : folders) {
        const auto journalPath = folder->journalDb()->databaseFilePath();
        addFile(QFileInfo(journalPath));
        for (const auto &sidecarSuffix : {QStringLiteral("-wal"), QStringLiteral("-shm")}) {
            if (const QFileInfo sidecarInfo(journalPath + sidecarSuffix); sidecarInfo.exists()) {
                addFile(sidecarInfo);
            }
        }
    }

#ifdef BUILD_FILE_PROVIDER_MODULE
    const auto fileProviderDomainsSupportDirectory = OCC::Mac::FileProviderUtils::fileProviderDomainsSupportDirectory();
    if (fileProviderDomainsSupportDirectory.exists()) {
        QDirIterator fileProviderFiles(fileProviderDomainsSupportDirectory.path(),
                                       QStringList() << "*.jsonl" << "*.sqlite" << "*.sqlite-wal" << "*.realm" << "*.realm.import-failed",
                                       QDir::Files | QDir::NoDotAndDotDot,
                                       QDirIterator::Subdirectories);
        while (fileProviderFiles.hasNext()) {
            const auto filePath = fileProviderFiles.next();
            entries.append({filePath, QStringLiteral("File Provider Domains/%1").arg(fileProviderDomainsSupportDirectory.relativeFilePath(filePath))});
        }
    } else {
        qWarning() << "file provider domain container log directory not found at" << fileProviderDomainsSupportDirectory.path();
    }
#endif

    stageText(*staged, QStringLiteral("_client_parameters.txt"), clientParameters);
    stageText(*staged, QStringLiteral("_client_buildinfo.txt"), buildInfo);
    return staged;
}

// The logger, the accounts and the config file settings belong to the GUI thread, so the caller reads them
// and the worker only uses this copy.
struct StagingInput {
    OCC::Anonymizer anonymizer;
    QList<LogFile> logFiles;
    QString configFilePath;
    QString clientParameters;
    QString buildInfo;
};

std::shared_ptr<StagedDebugArchive> stageDebugArchive(StagingInput input)
{
    auto staged = createStagedArchive();
    if (!staged->errorMessage.isEmpty()) {
        return staged;
    }
    staged->anonymized = true;
    staged->anonymizer = std::move(input.anonymizer);

    auto &anonymizer = staged->anonymizer;
    auto &entries = staged->entries;
    auto &skippedFiles = staged->skippedFiles;
    const auto &stagingDir = *staged->stagingDirectory;

    const auto configStaged = stagingDir.filePath(QStringLiteral("nextcloud.cfg"));
    if (OCC::DebugArchiveAnonymizer::anonymizeConfigFile(anonymizer, input.configFilePath, configStaged)) {
        entries.append({configStaged, QStringLiteral("nextcloud.cfg")});
    } else {
        skippedFiles.append(QStringLiteral("nextcloud.cfg"));
    }

    for (const auto &logFile : input.logFiles) {
        const auto &logInfo = logFile.fileInfo;
        if (isDebugArchiveOutput(logInfo)) {
            continue;
        }
        // A log can be named after a user or a folder, so the name is anonymized too, without path separators.
        auto anonymizedName = anonymizer.anonymizeText(logInfo.fileName());
        anonymizedName.replace(QLatin1Char('/'), QLatin1Char('_')).replace(QLatin1Char('\\'), QLatin1Char('_'));
        // Every log is staged and stored as gzip, so many large logs do not fill the temporary folder as plain text.
        QString zipName = logFile.zipPrefix + anonymizedName;
        if (!zipName.endsWith(QStringLiteral(".gz"))) {
            zipName.append(QStringLiteral(".gz"));
        }
        // "a.log" and "a.log.gz" both map to "a.log.gz", so the later one gets a counter instead of being dropped.
        const auto isStaged = [&entries](const QString &name) {
            return std::any_of(entries.cbegin(), entries.cend(), [&name](const ZipEntry &entry) {
                return entry.zipFilename == name;
            });
        };
        const auto zipBaseName = zipName.chopped(QStringLiteral(".gz").size());
        for (auto counter = 2; isStaged(zipName); ++counter) {
            zipName = QStringLiteral("%1-%2.gz").arg(zipBaseName).arg(counter);
        }
        const auto stagedLogPath = stagingDir.filePath(zipName);
        if (QDir().mkpath(QFileInfo(stagedLogPath).absolutePath())
            && OCC::DebugArchiveAnonymizer::anonymizeLogFile(anonymizer, logInfo.absoluteFilePath(), stagedLogPath)) {
            entries.append({stagedLogPath, zipName});
        } else {
            skippedFiles.append(logInfo.fileName());
        }
    }

    stageText(*staged, QStringLiteral("_client_parameters.txt"), anonymizer.anonymizeText(input.clientParameters));
    stageText(*staged, QStringLiteral("_client_buildinfo.txt"), anonymizer.anonymizeText(input.buildInfo));

    return staged;
}

// Writes straight into the chosen file, because the macOS sandbox grants access to that path only and only
// while the save panel completion runs. A temporary file next to it or a rename would be refused.
DebugArchiveResult writeDebugArchive(const QString &destination, const StagedDebugArchive &staged)
{
    QFile archiveFile(destination);
    KZip zip(&archiveFile);
    if (!zip.open(QIODevice::WriteOnly)) {
        qWarning() << "Failed to open debug archive for writing:" << destination << "because of error:" << zip.errorString();
        return {false, QObject::tr("Could not create debug archive in selected location!"), {}, {}};
    }

    // An archive that overwrites a file in the log folder would otherwise read itself while it is written.
    const auto destinationPath = QFileInfo(destination).canonicalFilePath();
    auto skippedFiles = staged.skippedFiles;
    for (const auto &entry : staged.entries) {
        if (!destinationPath.isEmpty() && QFileInfo(entry.localFilename).canonicalFilePath() == destinationPath) {
            continue;
        }
        // A gzip file does not shrink further, so store it as it is.
        zip.setCompression(entry.zipFilename.endsWith(QStringLiteral(".gz")) ? KZip::NoCompression : KZip::DeflateCompression);
        if (!zip.addLocalFile(entry.localFilename, entry.zipFilename)) {
            skippedFiles.append(entry.zipFilename);
        }
    }

    // KArchive ignores errors from closing a device it does not own, which flushes the last part of the archive.
    if (!zip.close() || archiveFile.error() != QFileDevice::NoError) {
        qWarning() << "Failed to write debug archive:" << destination << "because of error:" << zip.errorString() << archiveFile.errorString();
        archiveFile.remove();
        return {false, QObject::tr("Could not create debug archive in selected location!"), {}, {}};
    }

    return {true, {}, staged.anonymized ? writeLookupFile(staged.anonymizer, destination) : QString(), std::move(skippedFiles)};
}

} // namespace

namespace OCC
{

AdvancedSettings::AdvancedSettings(QWidget *parent)
    : QWidget(parent)
    , _ui(new Ui::AdvancedSettings)
    , _debugArchiveLocationPicker([this](std::function<void(const QString &)> completion) {
        pickDebugArchiveLocation(std::move(completion));
    })
{
    _ui->setupUi(this);

    _ui->newFolderLimitLabel->setWordWrap(true);
    _ui->existingFolderLimitLabel->setWordWrap(true);
    _ui->stopExistingFolderNowBigSyncLabel->setWordWrap(true);
    _ui->labelInterval->setWordWrap(true);
    _ui->newExternalStorageLabel->setWordWrap(true);
    _ui->moveFilesToTrashLabel->setWordWrap(true);
    _ui->showInExplorerNavigationPaneLabel->setWordWrap(true);

    _ui->newFolderLimitRow->setStretch(0, 1);
    _ui->existingFolderLimitRow->setStretch(0, 1);
    _ui->stopExistingFolderNowBigSyncRow->setStretch(0, 1);
    _ui->remotePollIntervalRow->setStretch(2, 1);
    _ui->newExternalStorageRow->setStretch(0, 1);
    _ui->moveFilesToTrashRow->setStretch(0, 1);
    _ui->showInExplorerNavigationPaneRow->setStretch(0, 1);

    connect(_ui->newFolderLimitCheckBox, &QAbstractButton::toggled, this, &AdvancedSettings::saveMiscSettings);
    connect(_ui->newFolderLimitSpinBox, static_cast<void (QSpinBox::*)(int)>(&QSpinBox::valueChanged), this, &AdvancedSettings::saveMiscSettings);
    connect(_ui->existingFolderLimitCheckBox, &QAbstractButton::toggled, this, &AdvancedSettings::saveMiscSettings);
    connect(_ui->stopExistingFolderNowBigSyncCheckBox, &QAbstractButton::toggled, this, &AdvancedSettings::saveMiscSettings);
    connect(_ui->newExternalStorage, &QAbstractButton::toggled, this, &AdvancedSettings::saveMiscSettings);
    connect(_ui->moveFilesToTrashCheckBox, &QAbstractButton::toggled, this, &AdvancedSettings::saveMiscSettings);
    connect(_ui->moveFilesToTrashCheckBox, &QAbstractButton::toggled, this, &AdvancedSettings::updateMoveFilesToTrashVfsWarningVisibility);
    connect(FolderMan::instance(), &FolderMan::folderListChanged, this, &AdvancedSettings::updateMoveFilesToTrashVfsWarningVisibility);
    connect(_ui->showInExplorerNavigationPaneCheckBox, &QAbstractButton::toggled, this, &AdvancedSettings::slotShowInExplorerNavigationPane);
    connect(_ui->remotePollIntervalSpinBox,
            static_cast<void (QSpinBox::*)(int)>(&QSpinBox::valueChanged),
            this,
            &AdvancedSettings::slotRemotePollIntervalChanged);
    connect(_ui->ignoredFilesButton, &QAbstractButton::clicked, this, &AdvancedSettings::slotIgnoreFilesEditor);
    connect(_ui->debugArchiveButton, &QAbstractButton::clicked, this, &AdvancedSettings::slotCreateDebugArchive);

#ifdef Q_OS_MACOS
    QString txt = _ui->showInExplorerNavigationPaneLabel->text();
    txt.replace(QString::fromLatin1("Explorer"), QString::fromLatin1("Finder"));
    _ui->showInExplorerNavigationPaneLabel->setText(txt);
#endif

#ifdef Q_OS_WIN
    if (QOperatingSystemVersion::current() < QOperatingSystemVersion::Windows10) {
        _ui->showInExplorerNavigationPaneCheckBox->setVisible(false);
        _ui->showInExplorerNavigationPaneLabel->setVisible(false);
        _ui->showInExplorerNavigationPaneRowWidget->setVisible(false);
        _ui->showInExplorerNavigationPaneSeparator->setVisible(false);
    }
#else
    _ui->showInExplorerNavigationPaneCheckBox->setVisible(false);
    _ui->showInExplorerNavigationPaneLabel->setVisible(false);
    _ui->showInExplorerNavigationPaneRowWidget->setVisible(false);
    _ui->showInExplorerNavigationPaneSeparator->setVisible(false);
#endif

    loadMiscSettings();

    // accountAdded means the wizard was finished and the wizard might change some options.
    connect(AccountManager::instance(), &AccountManager::accountAdded, this, &AdvancedSettings::loadMiscSettings);
    connect(AccountManager::instance(), &AccountManager::accountAdded, this, &AdvancedSettings::updatePollIntervalVisibility);
    connect(AccountManager::instance(), &AccountManager::accountRemoved, this, &AdvancedSettings::updatePollIntervalVisibility);
    connect(AccountManager::instance(), &AccountManager::capabilitiesChanged, this, &AdvancedSettings::updatePollIntervalVisibility);

    customizeStyle();
}

AdvancedSettings::~AdvancedSettings()
{
    delete _ui;
}

QSize AdvancedSettings::sizeHint() const
{
    return {ownCloudGui::settingsDialogSize().width(), QWidget::sizeHint().height()};
}

void AdvancedSettings::loadMiscSettings()
{
    QScopedValueRollback<bool> scope(_currentlyLoading, true);
    ConfigFile cfgFile;

    _ui->newExternalStorage->setChecked(cfgFile.confirmExternalStorage());
    _ui->moveFilesToTrashCheckBox->setChecked(cfgFile.moveToTrash());
    updateMoveFilesToTrashVfsWarningVisibility();
    _ui->showInExplorerNavigationPaneCheckBox->setChecked(cfgFile.showInExplorerNavigationPane());

    auto newFolderLimit = cfgFile.newBigFolderSizeLimit();
    _ui->newFolderLimitCheckBox->setChecked(newFolderLimit.first);
    _ui->newFolderLimitSpinBox->setValue(newFolderLimit.second);
    _ui->newExternalStorage->setEnabled(true);
    _ui->newFolderLimitCheckBox->setEnabled(true);
    _ui->newFolderLimitSpinBox->setEnabled(true);
    _ui->existingFolderLimitCheckBox->setEnabled(_ui->newFolderLimitCheckBox->isChecked());
    _ui->existingFolderLimitLabel->setEnabled(_ui->newFolderLimitCheckBox->isChecked());
    _ui->existingFolderLimitCheckBox->setChecked(_ui->newFolderLimitCheckBox->isChecked() && cfgFile.notifyExistingFoldersOverLimit());
    _ui->stopExistingFolderNowBigSyncCheckBox->setEnabled(_ui->existingFolderLimitCheckBox->isChecked());
    _ui->stopExistingFolderNowBigSyncLabel->setEnabled(_ui->existingFolderLimitCheckBox->isChecked());
    _ui->stopExistingFolderNowBigSyncCheckBox->setChecked(_ui->existingFolderLimitCheckBox->isChecked() && cfgFile.stopSyncingExistingFoldersOverLimit());

    // One label per group, so it never describes a control in another section.
    QString folderLimitEnforcedKey;
    QString externalStorageEnforcedKey;
    const auto disableIfEnforced = [&cfgFile](QWidget *widget, const QString &key, QString &groupEnforcedKey) {
        if (!cfgFile.isEnforced(key)) {
            return;
        }
        widget->setEnabled(false);
        if (groupEnforcedKey.isEmpty()) {
            groupEnforcedKey = key;
        }
    };
    disableIfEnforced(_ui->newExternalStorage, QLatin1String(ConfigFile::confirmExternalStorageC), externalStorageEnforcedKey);
    disableIfEnforced(_ui->newFolderLimitCheckBox, QLatin1String(ConfigFile::useNewBigFolderSizeLimitC), folderLimitEnforcedKey);
    disableIfEnforced(_ui->newFolderLimitSpinBox, QLatin1String(ConfigFile::newBigFolderSizeLimitC), folderLimitEnforcedKey);
    disableIfEnforced(_ui->existingFolderLimitCheckBox, QLatin1String(ConfigFile::notifyExistingFoldersOverLimitC), folderLimitEnforcedKey);
    disableIfEnforced(_ui->stopExistingFolderNowBigSyncCheckBox, QLatin1String(ConfigFile::stopSyncingExistingFoldersOverLimitC), folderLimitEnforcedKey);

    const auto showEnforcedLabel = [&cfgFile](QLabel *label, const QString &key) {
        label->setVisible(!key.isEmpty());
        if (key.isEmpty()) {
            return;
        }
        SettingsPanelStyle::applyManagedLabelStyle(label);
        label->setText(cfgFile.sourceLabel(key));
    };
    showEnforcedLabel(_ui->folderLimitEnforcedLabel, folderLimitEnforcedKey);
    showEnforcedLabel(_ui->externalStorageEnforcedLabel, externalStorageEnforcedKey);

    // Grey the labels out with their controls on load, not only after a toggle.
    _ui->existingFolderLimitLabel->setEnabled(_ui->existingFolderLimitCheckBox->isEnabled());
    _ui->stopExistingFolderNowBigSyncLabel->setEnabled(_ui->stopExistingFolderNowBigSyncCheckBox->isEnabled());

    const auto interval = cfgFile.remotePollInterval();
    _ui->remotePollIntervalSpinBox->setValue(static_cast<int>(interval.count() / 1000));
    updatePollIntervalVisibility();
}

void AdvancedSettings::saveMiscSettings()
{
    if (_currentlyLoading) {
        return;
    }

    ConfigFile cfgFile;

    const auto newFolderLimitEnabled = _ui->newFolderLimitCheckBox->isChecked();
    const auto existingFolderLimitEnabled = newFolderLimitEnabled && _ui->existingFolderLimitCheckBox->isChecked();
    const auto stopSyncingExistingFoldersOverLimit = existingFolderLimitEnabled && _ui->stopExistingFolderNowBigSyncCheckBox->isChecked();

    // Only changed controls are written. Persisting every key would turn a server default
    // into a user value as soon as any control on the page is toggled.
    const auto moveToTrash = _ui->moveFilesToTrashCheckBox->isChecked();
    if (cfgFile.moveToTrash() != moveToTrash) {
        cfgFile.setMoveToTrash(moveToTrash);
    }
    const auto folderSizeLimit = static_cast<qint64>(_ui->newFolderLimitSpinBox->value());
    if (cfgFile.newBigFolderSizeLimit() != qMakePair(newFolderLimitEnabled, folderSizeLimit)) {
        cfgFile.setNewBigFolderSizeLimit(newFolderLimitEnabled, folderSizeLimit);
    }
    const auto confirmExternalStorage = _ui->newExternalStorage->isChecked();
    if (cfgFile.confirmExternalStorage() != confirmExternalStorage) {
        cfgFile.setConfirmExternalStorage(confirmExternalStorage);
    }
    if (cfgFile.notifyExistingFoldersOverLimit() != existingFolderLimitEnabled) {
        cfgFile.setNotifyExistingFoldersOverLimit(existingFolderLimitEnabled);
    }
    if (cfgFile.stopSyncingExistingFoldersOverLimit() != stopSyncingExistingFoldersOverLimit) {
        cfgFile.setStopSyncingExistingFoldersOverLimit(stopSyncingExistingFoldersOverLimit);
    }

    _ui->existingFolderLimitCheckBox->setEnabled(newFolderLimitEnabled && !cfgFile.isEnforced(QLatin1String(ConfigFile::notifyExistingFoldersOverLimitC)));
    _ui->existingFolderLimitLabel->setEnabled(newFolderLimitEnabled && !cfgFile.isEnforced(QLatin1String(ConfigFile::notifyExistingFoldersOverLimitC)));
    _ui->stopExistingFolderNowBigSyncCheckBox->setEnabled(existingFolderLimitEnabled
                                                          && !cfgFile.isEnforced(QLatin1String(ConfigFile::stopSyncingExistingFoldersOverLimitC)));
    _ui->stopExistingFolderNowBigSyncLabel->setEnabled(existingFolderLimitEnabled
                                                       && !cfgFile.isEnforced(QLatin1String(ConfigFile::stopSyncingExistingFoldersOverLimitC)));
}

void AdvancedSettings::slotShowInExplorerNavigationPane(bool checked)
{
    ConfigFile cfgFile;
    cfgFile.setShowInExplorerNavigationPane(checked);

#ifdef Q_OS_WIN
    FolderMan::instance()->navigationPaneHelper().setShowInExplorerNavigationPane(checked);
#endif
}

void AdvancedSettings::slotIgnoreFilesEditor()
{
    if (_ignoreEditor.isNull()) {
        _ignoreEditor = IgnoreListEditor::openEditor(this);
    } else {
        ownCloudGui::raiseDialog(_ignoreEditor);
    }
}

void AdvancedSettings::pickDebugArchiveLocation(std::function<void(const QString &)> completion)
{
    const auto caption = tr("Create Debug Archive");
    const auto directory = QStandardPaths::writableLocation(QStandardPaths::DocumentsLocation);

#ifdef Q_OS_MACOS
    // QFileDialog gives up the sandbox access to the chosen file before returning, so only the
    // native panel can keep it while the archive is written.
    Mac::SandboxFilePicker::selectFileToSave(window()->windowHandle(), caption, directory, u"zip"_s, std::move(completion));
#else
    completion(QFileDialog::getSaveFileName(this, caption, directory, tr("Zip Archives") + u" (*.zip)"_s));
#endif
}

void AdvancedSettings::slotCreateDebugArchive()
{
    // The application already leaves out secrets such as the app password, so the raw arguments are never used.
    const auto *application = qobject_cast<Application *>(qApp);
    const auto clientParameters = application ? application->diagnosticCommandLineOptions().join(u' ') : QString();
    const auto buildInfo = Theme::instance()->aboutInfo() + u"\n\n"_s + Theme::instance()->aboutDetails();

    const auto buttonText = _ui->debugArchiveButton->text();
    const auto enableButton = [buttonText](QAbstractButton *button) {
        button->setEnabled(true);
        button->setText(buttonText);
    };

    // The chosen file can only be written while the save panel completion runs, so the files are collected first.
    const auto saveArchive = [enableButton](const QPointer<AdvancedSettings> &settings, const StagedDebugArchive &staged, const QString &destination) {
        if (!settings) {
            return;
        }
        enableButton(settings->_ui->debugArchiveButton);
        if (destination.isEmpty()) {
            return;
        }

        const auto result = writeDebugArchive(destination, staged);
        if (!result.success) {
            QMessageBox::critical(settings, tr("Failed to create debug archive"), result.errorMessage);
            return;
        }
        QMessageBox::information(settings,
                                 tr("Debug Archive Created"),
                                 settings->debugArchiveSummary(staged.anonymized, destination, result.lookupFile, result.skippedFiles));
    };

    const auto offerLocation = [this, enableButton, saveArchive](const std::shared_ptr<StagedDebugArchive> &staged) {
        if (!staged->errorMessage.isEmpty()) {
            enableButton(_ui->debugArchiveButton);
            QMessageBox::critical(this, tr("Failed to create debug archive"), staged->errorMessage);
            return;
        }
        if (!_debugArchiveLocationPicker) {
            enableButton(_ui->debugArchiveButton);
            return;
        }

        const QPointer<AdvancedSettings> settings(this);
        _debugArchiveLocationPicker([settings, staged, saveArchive](const QString &destination) {
            saveArchive(settings, *staged, destination);
        });
    };

    if (!_ui->anonymizeDebugArchiveCheckBox->isChecked()) {
        offerLocation(collectCompleteDebugArchive(clientParameters, buildInfo));
        return;
    }

    // Accounts and folders belong to the GUI thread, so seed them here and hand the result to the worker.
    StagingInput input;
    seedAnonymizer(input.anonymizer);
    input.logFiles = debugArchiveLogFiles();
    input.configFilePath = ConfigFile().configFile();
    input.clientParameters = clientParameters;
    input.buildInfo = buildInfo;

    // Anonymizing every log can take a while, so the button says what is going on until the save panel opens.
    _ui->debugArchiveButton->setEnabled(false);
    _ui->debugArchiveButton->setText(tr("Preparing debug archive…"));

    auto watcher = new QFutureWatcher<std::shared_ptr<StagedDebugArchive>>(this);
    connect(watcher, &QFutureWatcher<std::shared_ptr<StagedDebugArchive>>::finished, this, [watcher, offerLocation]() {
        const auto staged = watcher->result();
        watcher->deleteLater();
        offerLocation(staged);
    });

    // Without every file name an anonymized archive could still show real names.
    const auto reportUnreadableJournals = [this, enableButton]() {
        qCWarning(lcAdvancedSettings) << "Could not read all file names from the sync journals for the debug archive.";
        enableButton(_ui->debugArchiveButton);
        QMessageBox::critical(this,
                              tr("Debug Archive Not Created"),
                              tr("The file names in the sync journals could not be read, so the names cannot be anonymized. "
                                 "Try again, or turn off \"Anonymize logs\" to create a complete archive."));
    };

    // The journals are read here in short slices, because the folders that own them live on this thread.
    auto journalNameCollector = new OCC::JournalNameCollector(folderJournals(), OCC::JournalNameCollector::defaultSliceBudget, this);
    connect(journalNameCollector,
            &OCC::JournalNameCollector::finished,
            this,
            [watcher, journalNameCollector, reportUnreadableJournals, input = std::move(input)]() mutable {
                if (!journalNameCollector->isComplete()) {
                    watcher->deleteLater();
                    journalNameCollector->deleteLater();
                    reportUnreadableJournals();
                    return;
                }
                watcher->setFuture(QtConcurrent::run([input = std::move(input), journalNames = journalNameCollector->names()]() mutable {
                    OCC::DebugArchiveAnonymizer::seedJournalNames(input.anonymizer, journalNames);
                    return stageDebugArchive(std::move(input));
                }));
                journalNameCollector->deleteLater();
            });
    journalNameCollector->start();
}

QString
AdvancedSettings::debugArchiveSummary(const bool anonymized, const QString &destination, const QString &lookupFile, const QStringList &skippedFiles) const
{
    QStringList messageLines;
    if (anonymized) {
        const QFileInfo archiveInfo(destination);
        //: %1 is the archive file name, %2 the folder it was saved in.
        messageLines.append(tr("The anonymized debug archive %1 was created in %2.").arg(archiveInfo.fileName(), archiveInfo.absoluteDir().path()));
        if (!lookupFile.isEmpty()) {
            //: %1 is the full path of the lookup file.
            messageLines.append(tr("Keep %1 private and never share it with the archive.").arg(QDir::toNativeSeparators(lookupFile)));
        } else {
            messageLines.append(tr("The lookup file could not be written, so anonymized names cannot be matched to real ones."));
        }
        messageLines.append(tr("Names of files that are not in the sync journal yet may still appear in the logs."));
        messageLines.append(tr("Sync journals and other databases are not included. Turn off \"Anonymize logs\" to include them."));
        messageLines.append(tr("Redact information deemed sensitive before sharing!"));
    } else {
        //: %1 is the full path of the debug archive.
        messageLines.append(tr("Redact information deemed sensitive before sharing! Debug archive created at %1").arg(destination));
    }

    // A long list would make the dialog too tall, so many skipped files are only counted.
    constexpr auto maxListedSkippedFiles = 5;
    const auto skippedCount = static_cast<int>(skippedFiles.size());
    if (skippedCount > maxListedSkippedFiles) {
        //: %n is the number of files that are missing from the debug archive.
        messageLines.append(tr("%n file(s) could not be added and are missing from the archive.", nullptr, skippedCount));
    }
    if (skippedCount > 0 && skippedCount <= maxListedSkippedFiles) {
        //: %1 is a comma separated list of file names.
        messageLines.append(tr("These files could not be added and are missing from the archive: %1").arg(skippedFiles.join(u", "_s)));
    }
    return messageLines.join(u'\n');
}

void AdvancedSettings::slotRemotePollIntervalChanged(int seconds)
{
    if (_currentlyLoading) {
        return;
    }

    ConfigFile cfgFile;
    std::chrono::milliseconds interval(seconds * 1000);
    cfgFile.setRemotePollInterval(interval);
}

void AdvancedSettings::updatePollIntervalVisibility()
{
    const auto accounts = AccountManager::instance()->accounts();
    const auto pushAvailable = std::any_of(accounts.cbegin(), accounts.cend(), [](const AccountStatePtr &accountState) -> bool {
        if (!accountState) {
            return false;
        }
        const auto accountPtr = accountState->account();
        if (!accountPtr) {
            return false;
        }
        return accountPtr->capabilities().availablePushNotifications().testFlag(PushNotificationType::Files);
    });

    _ui->horizontalLayoutWidget_remotePollInterval->setVisible(!pushAvailable);
    _ui->remotePollIntervalSeparator->setVisible(!pushAvailable);
}

void AdvancedSettings::updateMoveFilesToTrashVfsWarningIcon()
{
    using namespace Qt::StringLiterals;
    const auto iconSize = style()->pixelMetric(QStyle::PM_SmallIconSize, nullptr, this);
    const auto warningIcon = Theme::createColorAwareIcon(u":/client/theme/black/warning.svg"_s);
    _ui->moveFilesToTrashVfsWarningIcon->setPixmap(warningIcon.pixmap(iconSize, iconSize));
}

void AdvancedSettings::updateMoveFilesToTrashVfsWarningVisibility()
{
    const auto usesAffectedVfsMode = [](const auto *folder) {
        if (!folder->virtualFilesEnabled()) {
            return false;
        }
        const auto mode = folder->vfs().mode();
        return mode == Vfs::WindowsCfApi || mode == Vfs::OpenVFS;
    };
    const auto showWarning = _ui->moveFilesToTrashCheckBox->isChecked() && std::ranges::any_of(FolderMan::instance()->map(), usesAffectedVfsMode);
    _ui->moveFilesToTrashVfsWarningBanner->setVisible(showWarning);
    if (showWarning) {
        updateMoveFilesToTrashVfsWarningIcon();
    }
}

void AdvancedSettings::slotStyleChanged()
{
    customizeStyle();
}

void AdvancedSettings::customizeStyle()
{
    SettingsPanelStyle::apply(this);

    if (!_ui->moveFilesToTrashVfsWarningBanner->isHidden()) {
        updateMoveFilesToTrashVfsWarningIcon();
    }
}

} // namespace OCC
