/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "advancedsettings.h"
#include "ui_advancedsettings.h"

#include "accountmanager.h"
#include "application.h"
#include "capabilities.h"
#include "common/utility.h"
#include "common/vfs.h"
#include "configfile.h"
#include "folderman.h"
#include "folder.h"
#include "ignorelisteditor.h"
#include "owncloudgui.h"
#include "settingspanelstyle.h"
#include "theme.h"


#include <QAbstractButton>
#include <QLoggingCategory>
#include <QLabel>
#include <QOperatingSystemVersion>
#include <QScopedValueRollback>
#include <QSpinBox>
#include <QStyle>

#include <algorithm>
#include <chrono>

Q_LOGGING_CATEGORY(lcAdvancedSettings, "nextcloud.settings.advanced")

using namespace Qt::StringLiterals;

namespace OCC {

AdvancedSettings::AdvancedSettings(QWidget *parent)
    : QWidget(parent)
    , _ui(new Ui::AdvancedSettings)
    , _debugArchiveLocationPicker([this](std::function<void(const QString &)> completion) {
        pickDebugArchiveLocation(this, std::move(completion));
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
        _ignoreEditor = new IgnoreListEditor(this);
        _ignoreEditor->setAttribute(Qt::WA_DeleteOnClose, true);
        _ignoreEditor->open();
    } else {
        ownCloudGui::raiseDialog(_ignoreEditor);
    }
}

void AdvancedSettings::slotCreateDebugArchive()
{
    createDebugArchive(this, _debugArchiveLocationPicker);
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
