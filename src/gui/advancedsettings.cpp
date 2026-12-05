/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "advancedsettings.h"
#include "ui_advancedsettings.h"

#include "accountmanager.h"
#include "application.h"
#include "autodehydration.h"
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

#ifdef BUILD_FILE_PROVIDER_MODULE
#include "macOS/fileproviderutils.h"
#endif

#ifdef Q_OS_MACOS
#include "macOS/macsandboxfilepicker.h"
#endif

#include <KZip>

#include <QAbstractButton>
#include <QComboBox>
#include <QCoreApplication>
#include <QDebug>
#include <QDir>
#include <QDirIterator>
#include <QFile>
#include <QFileDialog>
#include <QFileInfo>
#include <QLabel>
#include <QLoggingCategory>
#include <QMessageBox>
#include <QOperatingSystemVersion>
#include <QScopedValueRollback>
#include <QShowEvent>
#include <QSpinBox>
#include <QStandardPaths>
#include <QStringList>
#include <QStyle>
#include <QVector>

#include <algorithm>
#include <array>
#include <chrono>

Q_LOGGING_CATEGORY(lcAdvancedSettings, "nextcloud.settings.advanced")

using namespace Qt::StringLiterals;

namespace {
constexpr std::array freeUpSpaceDayOptions{7, 14, 30, 60};

struct ZipEntry {
    QString localFilename;
    QString zipFilename;
};

ZipEntry fileInfoToZipEntry(const QFileInfo &info)
{
    return {
        info.absoluteFilePath(),
        info.fileName()
    };
}

void appendLogDirectory(QVector<ZipEntry> &list, const QString &path, const QString &archivePrefix, const QStringList &nameFilters = {})
{
    const auto files = QDir(path).entryInfoList(nameFilters, QDir::Files);
    for (const auto &file : files) {
        list.append({file.absoluteFilePath(), archivePrefix + file.fileName()});
    }
}

QVector<ZipEntry> syncFolderToDatabaseZipEntry(OCC::Folder *f)
{
    QVector<ZipEntry> result;

    const auto journalPath = f->journalDb()->databaseFilePath();
    const auto journalInfo = QFileInfo(journalPath);
    const auto walJournalInfo = QFileInfo(journalPath + "-wal");
    const auto shmJournalInfo = QFileInfo(journalPath + "-shm");

    result += fileInfoToZipEntry(journalInfo);
    if (walJournalInfo.exists()) {
        result += fileInfoToZipEntry(walJournalInfo);
    }
    if (shmJournalInfo.exists()) {
        result += fileInfoToZipEntry(shmJournalInfo);
    }

    return result;
}

QVector<ZipEntry> createDebugArchiveFileList()
{
    auto list = QVector<ZipEntry>();
    OCC::ConfigFile cfg;

    list.append(fileInfoToZipEntry(QFileInfo(cfg.configFile())));

    const auto logger = OCC::Logger::instance();
    const auto logDir = logger->logDir();

    if (!logDir.isEmpty()) {
        appendLogDirectory(list, logDir, u"logs/"_s);
    } else if (!logger->logFile().isEmpty()) {
        list.append(fileInfoToZipEntry(QFileInfo(logger->logFile())));
    }

    const auto temporaryLogDir = logger->lastTemporaryLogDir();
    if (!temporaryLogDir.isEmpty() && (logDir.isEmpty() || QDir(temporaryLogDir) != QDir(logDir))) {
        appendLogDirectory(list, temporaryLogDir, u"temporary-logs/"_s, {u"*_nextcloud.log.*"_s, u"*_permanent_delete.log.*"_s});
    }

    const auto folders = OCC::FolderMan::instance()->map().values();
    std::for_each(std::cbegin(folders), std::cend(folders),
                  [&list] (auto &folderIt) {
                      const auto &newEntries = syncFolderToDatabaseZipEntry(folderIt);
                      std::copy(std::cbegin(newEntries), std::cend(newEntries), std::back_inserter(list));
                  });

    return list;
}

bool createDebugArchive(const QString &filename)
{
    auto entries = createDebugArchiveFileList();
    // An archive which overwrites a file in the log folder would otherwise read itself while it is written.
    const auto destination = QFileInfo(filename).canonicalFilePath();
    entries.removeIf([&destination](const ZipEntry &entry) {
        return !destination.isEmpty() && QFileInfo(entry.localFilename).canonicalFilePath() == destination;
    });

    // Write into the chosen file itself: the macOS sandbox grants access to that path only, so neither a temporary
    // file next to it (KZip with a file name) nor a copy across volumes (QFile::rename()) can be created.
    QFile archiveFile(filename);
    KZip zip(&archiveFile);

    if (!zip.open(QIODevice::WriteOnly)) {
        qWarning() << "Failed to open debug archive for writing:" << filename << "because of error:" << zip.errorString();

        QMessageBox::critical(
            nullptr,
            QObject::tr("Failed to create debug archive"),
            QObject::tr("Could not create debug archive in selected location!"),
            QMessageBox::Ok
        );

        return false;
    }

    for (const auto &entry : entries) {
        zip.addLocalFile(entry.localFilename, entry.zipFilename);
    }

#ifdef BUILD_FILE_PROVIDER_MODULE
    qDebug() << "Trying to add file provider domain database and log files...";
    const auto fileProviderDomainsSupportDirectory = OCC::Mac::FileProviderUtils::fileProviderDomainsSupportDirectory();

    if (fileProviderDomainsSupportDirectory.exists()) {
        QDirIterator it(fileProviderDomainsSupportDirectory.path(),
                        QStringList() << "*.jsonl" << "*.sqlite" << "*.sqlite-wal" << "*.realm" << "*.realm.import-failed",
                        QDir::Files | QDir::NoDotAndDotDot,
                        QDirIterator::Subdirectories);

        while (it.hasNext()) {
            const auto filePath = it.next();
            const auto relativePath = fileProviderDomainsSupportDirectory.relativeFilePath(filePath);
            const auto zipPath = QStringLiteral("File Provider Domains/%1").arg(relativePath);

            zip.addLocalFile(filePath, zipPath);
            qDebug() << "Added file from" << filePath;
        }
    } else {
        qWarning() << "file provider domain container log directory not found at" << fileProviderDomainsSupportDirectory.path();
    }
#endif

    const auto clientParameters = QCoreApplication::arguments().join(' ').toUtf8();
    zip.prepareWriting("_client_parameters.txt", {}, {}, clientParameters.size());
    zip.writeData(clientParameters, clientParameters.size());
    zip.finishWriting(clientParameters.size());

    const auto buildInfo = QString(OCC::Theme::instance()->aboutInfo() + "\n\n" + OCC::Theme::instance()->aboutDetails()).toUtf8();
    zip.prepareWriting("_client_buildinfo.txt", {}, {}, buildInfo.size());
    zip.writeData(buildInfo, buildInfo.size());
    zip.finishWriting(buildInfo.size());

    // KArchive ignores errors from closing a device it does not own, which flushes the last part of the archive.
    if (!zip.close() || archiveFile.error() != QFileDevice::NoError) {
        qWarning() << "Failed to write debug archive:" << filename << "because of error:" << zip.errorString() << archiveFile.errorString();
        archiveFile.remove();
        QMessageBox::critical(nullptr,
                              QObject::tr("Failed to create debug archive"),
                              QObject::tr("Could not create debug archive in selected location!"),
                              QMessageBox::Ok);
        return false;
    }

    return true;
}

} // namespace

namespace OCC {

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
    _ui->freeUpSpaceLabel->setWordWrap(true);

    _ui->newFolderLimitRow->setStretch(0, 1);
    _ui->existingFolderLimitRow->setStretch(0, 1);
    _ui->stopExistingFolderNowBigSyncRow->setStretch(0, 1);
    _ui->remotePollIntervalRow->setStretch(2, 1);
    _ui->newExternalStorageRow->setStretch(0, 1);
    _ui->moveFilesToTrashRow->setStretch(0, 1);
    _ui->showInExplorerNavigationPaneRow->setStretch(0, 1);
    _ui->freeUpSpaceRow->setStretch(0, 1);

    //: Name of the Advanced settings feature.
    auto *advancedActionsLabel = new QLabel(tr("Advanced"), this);
    advancedActionsLabel->setObjectName(QLatin1String("advancedActionsLabel"));
    _ui->advancedActionsLayout->insertWidget(0, advancedActionsLabel);

    connect(_ui->newFolderLimitCheckBox, &QAbstractButton::toggled, this, &AdvancedSettings::saveMiscSettings);
    connect(_ui->newFolderLimitSpinBox, static_cast<void (QSpinBox::*)(int)>(&QSpinBox::valueChanged), this, &AdvancedSettings::saveMiscSettings);
    connect(_ui->existingFolderLimitCheckBox, &QAbstractButton::toggled, this, &AdvancedSettings::saveMiscSettings);
    connect(_ui->stopExistingFolderNowBigSyncCheckBox, &QAbstractButton::toggled, this, &AdvancedSettings::saveMiscSettings);
    connect(_ui->newExternalStorage, &QAbstractButton::toggled, this, &AdvancedSettings::saveMiscSettings);
    connect(_ui->moveFilesToTrashCheckBox, &QAbstractButton::toggled, this, &AdvancedSettings::saveMiscSettings);
    connect(_ui->moveFilesToTrashCheckBox, &QAbstractButton::toggled, this, &AdvancedSettings::updateMoveFilesToTrashVfsWarningVisibility);
    connect(FolderMan::instance(), &FolderMan::folderListChanged, this, &AdvancedSettings::updateMoveFilesToTrashVfsWarningVisibility);
    populateFreeUpSpaceComboBox();
    connect(_ui->freeUpSpaceComboBox, &QComboBox::currentIndexChanged, this, &AdvancedSettings::saveMiscSettings);
    connect(FolderMan::instance(), &FolderMan::folderListChanged, this, &AdvancedSettings::updateFreeUpSpaceVisibility);
    connect(_ui->showInExplorerNavigationPaneCheckBox, &QAbstractButton::toggled, this, &AdvancedSettings::slotShowInExplorerNavigationPane);
    connect(_ui->remotePollIntervalSpinBox, static_cast<void (QSpinBox::*)(int)>(&QSpinBox::valueChanged), this, &AdvancedSettings::slotRemotePollIntervalChanged);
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
    return {
        ownCloudGui::settingsDialogSize().width(),
        QWidget::sizeHint().height()
    };
}

void AdvancedSettings::showEvent(QShowEvent *event)
{
    // Virtual files are switched on and off on the account page, which emits no folder list change.
    updateFreeUpSpaceVisibility();
    QWidget::showEvent(event);
}

void AdvancedSettings::loadMiscSettings()
{
    QScopedValueRollback<bool> scope(_currentlyLoading, true);
    ConfigFile cfgFile;

    _ui->newExternalStorage->setChecked(cfgFile.confirmExternalStorage());
    _ui->moveFilesToTrashCheckBox->setChecked(cfgFile.moveToTrash());
    updateMoveFilesToTrashVfsWarningVisibility();
    _ui->showInExplorerNavigationPaneCheckBox->setChecked(cfgFile.showInExplorerNavigationPane());
    selectFreeUpSpaceUnusedFor(cfgFile.freeUpSpaceUnusedFor());
    updateFreeUpSpaceVisibility();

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
    const auto freeUpSpaceUnusedFor = std::chrono::days(_ui->freeUpSpaceComboBox->currentData().toInt());
    if (cfgFile.freeUpSpaceUnusedFor() != freeUpSpaceUnusedFor) {
        cfgFile.setFreeUpSpaceUnusedFor(freeUpSpaceUnusedFor);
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
        _ignoreEditor = new IgnoreListEditor(this);
        _ignoreEditor->setAttribute(Qt::WA_DeleteOnClose, true);
        _ignoreEditor->open();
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
    const QPointer<AdvancedSettings> settings(this);
    _debugArchiveLocationPicker([settings](const QString &destination) {
        if (!settings || destination.isEmpty() || !createDebugArchive(destination)) {
            return;
        }

        QMessageBox::information(settings,
                                 tr("Debug Archive Created"),
                                 tr("Redact information deemed sensitive before sharing! Debug archive created at %1").arg(destination));
    });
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

void AdvancedSettings::updateFreeUpSpaceVisibility()
{
    const auto freesUpSpace = [](const auto *folder) {
        return folder->virtualFilesEnabled() && AutoDehydration::isSupported(folder->vfs().mode());
    };
    const auto visible = std::ranges::any_of(FolderMan::instance()->map(), freesUpSpace);
    _ui->freeUpSpaceRowWidget->setVisible(visible);
    _ui->freeUpSpaceSeparator->setVisible(visible);
}

void AdvancedSettings::populateFreeUpSpaceComboBox()
{
    //: Option of "Free up space for virtual files not opened in": files are never freed up automatically.
    _ui->freeUpSpaceComboBox->addItem(tr("Never"), 0);
    for (const auto days : freeUpSpaceDayOptions) {
        addFreeUpSpaceOption(days);
    }
}

void AdvancedSettings::addFreeUpSpaceOption(int days)
{
    //: Option of "Free up space for virtual files not opened in"; %n is a number of days, e.g. 7 or 30.
    _ui->freeUpSpaceComboBox->addItem(tr("%n day(s)", nullptr, days), days);
}

void AdvancedSettings::selectFreeUpSpaceUnusedFor(std::chrono::days unusedFor)
{
    const auto days = static_cast<int>(unusedFor.count());
    auto index = _ui->freeUpSpaceComboBox->findData(days);
    if (index < 0) {
        // A value set in the configuration file that is not one of the offered options.
        addFreeUpSpaceOption(days);
        index = _ui->freeUpSpaceComboBox->count() - 1;
    }
    _ui->freeUpSpaceComboBox->setCurrentIndex(index);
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
