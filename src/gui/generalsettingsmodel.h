/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#pragma once

#include <QObject>
#include <QString>

namespace OCC
{

/**
 * @brief The state and behaviour of the General settings page, without any UI.
 *
 * Both the Qt Widgets page (GeneralSettings) and the native SwiftUI page on macOS are views
 * of this model, so they read and change the settings in the same way. Every setter applies
 * the change and emits the property's notify signal when the stored value changed; a view
 * that shows a value the model refused (e.g. a login item that could not be registered)
 * reads the property again after calling the setter.
 * @ingroup gui
 */
class GeneralSettingsModel : public QObject
{
    Q_OBJECT
    Q_PROPERTY(bool launchOnStartup READ launchOnStartup WRITE setLaunchOnStartup NOTIFY launchOnStartupChanged)
    /** False when a system-wide autostart entry starts the client for every user. */
    Q_PROPERTY(bool launchOnStartupEditable READ launchOnStartupEditable CONSTANT)
    /** OEM themes are not obliged to ship monochrome icons. */
    Q_PROPERTY(bool monoIconsAvailable READ monoIconsAvailable CONSTANT)
    Q_PROPERTY(bool monoIcons READ monoIcons WRITE setMonoIcons NOTIFY monoIconsChanged)
    Q_PROPERTY(bool serverNotifications READ serverNotifications WRITE setServerNotifications NOTIFY serverNotificationsChanged)
    Q_PROPERTY(bool chatNotifications READ chatNotifications WRITE setChatNotifications NOTIFY chatNotificationsChanged)
    Q_PROPERTY(bool callNotifications READ callNotifications WRITE setCallNotifications NOTIFY callNotificationsChanged)
    Q_PROPERTY(bool quotaWarningNotifications READ quotaWarningNotifications WRITE setQuotaWarningNotifications NOTIFY quotaWarningNotificationsChanged)
    Q_PROPERTY(bool fileProviderAvailable READ fileProviderAvailable CONSTANT)
    /** Read-only: changing the mode needs the user's confirmation, see fileProviderModeConfirmation(). */
    Q_PROPERTY(bool fileProviderModeEnabled READ fileProviderModeEnabled NOTIFY fileProviderChanged)
    Q_PROPERTY(bool fileProviderEditable READ fileProviderEditable NOTIFY fileProviderChanged)
    /** Says who turned the File Provider off by policy, empty unless it is enforced off. */
    Q_PROPERTY(QString fileProviderManagedText READ fileProviderManagedText NOTIFY fileProviderChanged)

public:
    /** @brief The texts of the dialog that asks before the File Provider mode is changed. */
    struct Confirmation {
        QString title;
        QString text;
        QString acceptButton;
        QString cancelButton;
    };

    explicit GeneralSettingsModel(QObject *parent = nullptr);

    [[nodiscard]] bool launchOnStartup() const;
    [[nodiscard]] bool launchOnStartupEditable() const;
    [[nodiscard]] bool monoIconsAvailable() const;
    [[nodiscard]] bool monoIcons() const;
    [[nodiscard]] bool serverNotifications() const;
    [[nodiscard]] bool chatNotifications() const;
    [[nodiscard]] bool callNotifications() const;
    [[nodiscard]] bool quotaWarningNotifications() const;
    [[nodiscard]] bool fileProviderAvailable() const;
    [[nodiscard]] bool fileProviderModeEnabled() const;
    [[nodiscard]] bool fileProviderEditable() const;
    [[nodiscard]] QString fileProviderManagedText() const;

    /**
     * @brief Registers or removes the login item and remembers the resulting state.
     *
     * Emits launchOnStartupApprovalRequired() when macOS registered the login item but the
     * user still has to allow it in System Settings. Does nothing while not editable.
     */
    void setLaunchOnStartup(bool enable);
    void setMonoIcons(bool enable);
    void setServerNotifications(bool enable);
    void setChatNotifications(bool enable);
    void setCallNotifications(bool enable);
    void setQuotaWarningNotifications(bool enable);

    /** @brief Returns the texts that ask the user to confirm switching the File Provider mode to @p enable. */
    [[nodiscard]] Confirmation fileProviderModeConfirmation(bool enable) const;
    /** @brief Switches the File Provider mode; call it only after the user confirmed. */
    void setFileProviderModeEnabled(bool enable);

    /** @brief The title of the message that explains launchOnStartupApprovalRequired(). */
    [[nodiscard]] static QString launchOnStartupApprovalTitle();
    /** @brief The text of the message that explains launchOnStartupApprovalRequired(). */
    [[nodiscard]] static QString launchOnStartupApprovalText();

public Q_SLOTS:
    /** @brief Reads all values again, e.g. after the account wizard changed some of them. */
    void reload();

Q_SIGNALS:
    void launchOnStartupChanged();
    void monoIconsChanged();
    void serverNotificationsChanged();
    void chatNotificationsChanged();
    void callNotificationsChanged();
    void quotaWarningNotificationsChanged();
    void fileProviderChanged();
    void launchOnStartupApprovalRequired();

private:
    /** Stores @p value in @p member and emits @p changed if that is a change. */
    void update(bool &member, bool value, void (GeneralSettingsModel::*changed)());

    bool _launchOnStartup = false;
    bool _launchOnStartupEditable = true;
    bool _monoIcons = false;
    bool _serverNotifications = false;
    bool _chatNotifications = false;
    bool _callNotifications = false;
    bool _quotaWarningNotifications = false;
    bool _fileProviderModeEnabled = false;
    bool _fileProviderEditable = false;
    QString _fileProviderManagedText;
};

} // namespace OCC
