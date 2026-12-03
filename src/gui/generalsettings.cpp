/*
 * SPDX-FileCopyrightText: 2018 Nextcloud GmbH and Nextcloud contributors
 * SPDX-FileCopyrightText: 2014 ownCloud GmbH
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "generalsettings.h"
#include "ui_generalsettings.h"

#include "generalsettingsmodel.h"
#include "owncloudgui.h"
#include "settingspanelstyle.h"
#include "theme.h"

#include <QAbstractButton>
#include <QMessageBox>
#include <QPushButton>
#include <QSignalBlocker>

#include <vector>

namespace OCC {

namespace
{

/**
 * Shows @p getter's value in @p button and calls @p setter when the user toggles it. The
 * button then shows the model's value again, in case the model refused the change.
 */
void bindSwitch(QAbstractButton *button, GeneralSettingsModel *model, bool (GeneralSettingsModel::*getter)() const, void (GeneralSettingsModel::*setter)(bool))
{
    QObject::connect(button, &QAbstractButton::toggled, model, [button, model, getter, setter](bool checked) {
        (model->*setter)(checked);
        const QSignalBlocker blocker(button);
        button->setChecked((model->*getter)());
    });
}

}

GeneralSettings::GeneralSettings(QWidget *parent)
    : QWidget(parent)
    , _ui(new Ui::GeneralSettings)
    , _model(new GeneralSettingsModel(this))
{
    _ui->setupUi(this);

    _ui->serverNotificationsCheckBox->setToolTip(tr("Server notifications that require attention."));
    _ui->chatNotificationsCheckBox->setToolTip(tr("Show chat notification dialogs."));
    _ui->callNotificationsCheckBox->setToolTip(tr("Show call notification dialogs."));
    _ui->quotaWarningNotificationsCheckBox->setToolTip(tr("Show notification when quota usage exceeds 80%."));

    if (!_model->launchOnStartupEditable()) {
        _ui->autostartCheckBox->setDisabled(true);
        _ui->autostartCheckBox->setToolTip(tr("You cannot disable autostart because system-wide autostart is enabled."));
    }

    loadMiscSettings();

    bindSwitch(_ui->autostartCheckBox, _model, &GeneralSettingsModel::launchOnStartup, &GeneralSettingsModel::setLaunchOnStartup);
    bindSwitch(_ui->monoIconsCheckBox, _model, &GeneralSettingsModel::monoIcons, &GeneralSettingsModel::setMonoIcons);
    bindSwitch(_ui->serverNotificationsCheckBox, _model, &GeneralSettingsModel::serverNotifications, &GeneralSettingsModel::setServerNotifications);
    bindSwitch(_ui->chatNotificationsCheckBox, _model, &GeneralSettingsModel::chatNotifications, &GeneralSettingsModel::setChatNotifications);
    bindSwitch(_ui->callNotificationsCheckBox, _model, &GeneralSettingsModel::callNotifications, &GeneralSettingsModel::setCallNotifications);
    bindSwitch(_ui->quotaWarningNotificationsCheckBox,
               _model,
               &GeneralSettingsModel::quotaWarningNotifications,
               &GeneralSettingsModel::setQuotaWarningNotifications);

    for (const auto changed : {&GeneralSettingsModel::launchOnStartupChanged,
                               &GeneralSettingsModel::monoIconsChanged,
                               &GeneralSettingsModel::serverNotificationsChanged,
                               &GeneralSettingsModel::chatNotificationsChanged,
                               &GeneralSettingsModel::callNotificationsChanged,
                               &GeneralSettingsModel::quotaWarningNotificationsChanged,
                               &GeneralSettingsModel::fileProviderChanged}) {
        connect(_model, changed, this, &GeneralSettings::loadMiscSettings);
    }

    connect(_model, &GeneralSettingsModel::launchOnStartupApprovalRequired, this, [this] {
        QMessageBox::information(this, GeneralSettingsModel::launchOnStartupApprovalTitle(), GeneralSettingsModel::launchOnStartupApprovalText());
    });

    const auto monoIconsAvailable = _model->monoIconsAvailable();
    _ui->monoIconsCheckBox->setVisible(monoIconsAvailable);
    _ui->monoIconsLabel->setVisible(monoIconsAvailable);
    _ui->monoIconsRowWidget->setVisible(monoIconsAvailable);
    _ui->startupSeparator->setVisible(monoIconsAvailable);

    if (_model->fileProviderAvailable()) {
        // "clicked" rather than "toggled": only direct user interaction may open the
        // confirmation flow, never the programmatic setChecked in loadMiscSettings().
        connect(_ui->fileProviderCheckBox, &QAbstractButton::clicked,
                this, &GeneralSettings::slotFileProviderSwitchClicked);
    } else {
        _ui->fileProviderGroupBox->setVisible(false);
    }

    customizeStyle();
}

GeneralSettings::~GeneralSettings()
{
    delete _ui;
}

QSize GeneralSettings::sizeHint() const
{
    return {
        ownCloudGui::settingsDialogSize().width(),
        QWidget::sizeHint().height()
    };
}

void GeneralSettings::loadMiscSettings()
{
    const auto switches = findChildren<QAbstractButton *>();
    const auto blockers = std::vector<QSignalBlocker>(switches.cbegin(), switches.cend());

    _ui->autostartCheckBox->setChecked(_model->launchOnStartup());
    _ui->monoIconsCheckBox->setChecked(_model->monoIcons());
    const auto serverNotifications = _model->serverNotifications();
    _ui->serverNotificationsCheckBox->setChecked(serverNotifications);
    _ui->chatNotificationsLabel->setEnabled(serverNotifications);
    _ui->chatNotificationsCheckBox->setEnabled(serverNotifications);
    _ui->chatNotificationsCheckBox->setChecked(_model->chatNotifications());
    _ui->callNotificationsLabel->setEnabled(serverNotifications);
    _ui->callNotificationsCheckBox->setEnabled(serverNotifications);
    _ui->callNotificationsCheckBox->setChecked(_model->callNotifications());
    _ui->quotaWarningNotificationsLabel->setEnabled(serverNotifications);
    _ui->quotaWarningNotificationsCheckBox->setEnabled(serverNotifications);
    _ui->quotaWarningNotificationsCheckBox->setChecked(_model->quotaWarningNotifications());

    if (_model->fileProviderAvailable()) {
        const auto managedText = _model->fileProviderManagedText();
        _ui->fileProviderCheckBox->setChecked(_model->fileProviderModeEnabled());
        _ui->fileProviderCheckBox->setEnabled(_model->fileProviderEditable());
        _ui->fileProviderLabel->setEnabled(_model->fileProviderEditable());
        _ui->fileProviderEnforcedLabel->setVisible(!managedText.isEmpty());
        if (!managedText.isEmpty()) {
            SettingsPanelStyle::applyManagedLabelStyle(_ui->fileProviderEnforcedLabel);
            _ui->fileProviderEnforcedLabel->setText(managedText);
        }
    }
}

void GeneralSettings::slotFileProviderSwitchClicked(bool checked)
{
    // The switch must not lead the actual state: snap it back immediately and only let
    // it move once the controller confirms the change via fileProviderChanged.
    {
        const QSignalBlocker blocker(_ui->fileProviderCheckBox);
        _ui->fileProviderCheckBox->setChecked(_model->fileProviderModeEnabled());
    }

    if (checked == _model->fileProviderModeEnabled()) {
        return;
    }

    const auto confirmation = _model->fileProviderModeConfirmation(checked);
    const auto messageBox = new QMessageBox(QMessageBox::Question, confirmation.title, confirmation.text, QMessageBox::NoButton, this);
    messageBox->setAttribute(Qt::WA_DeleteOnClose);
    const auto acceptButton = messageBox->addButton(confirmation.acceptButton, QMessageBox::AcceptRole);
    messageBox->addButton(confirmation.cancelButton, QMessageBox::RejectRole);
    connect(messageBox, &QMessageBox::finished, this, [this, messageBox, acceptButton, checked] {
        if (messageBox->clickedButton() == acceptButton) {
            _model->setFileProviderModeEnabled(checked);
        }
    });
    messageBox->open();
}

void GeneralSettings::slotStyleChanged()
{
    customizeStyle();
}

void GeneralSettings::customizeStyle()
{
    SettingsPanelStyle::apply(this);

    // SettingsPanelStyle gives every row equal margins on all sides. For the File
    // Provider description we only want a left indent that matches the switch label
    // above it, and no padding on the other sides — so copy the row's left margin and
    // zero the rest. Done after apply() so it is not overwritten.
    const auto rowLeftMargin = _ui->fileProviderRow->contentsMargins().left();
    _ui->fileProviderDescriptionRow->setContentsMargins(rowLeftMargin, 0, 0, 0);
}

} // namespace OCC
