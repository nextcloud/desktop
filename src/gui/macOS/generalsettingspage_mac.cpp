/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

#include "generalsettingspage.h"

#include "generalsettings.h"
#include "generalsettingsmodel.h"
#include "swiftuisettingspage.h"

#include <QHash>

using namespace Qt::StringLiterals;

namespace
{

/** Returns @p text without its keyboard mnemonic marker, which macOS does not show. */
QString withoutMnemonic(QString text)
{
    return text.remove(u'&');
}

/**
 * The texts of GeneralSettingsView.swift by key. They have the same source texts and context as
 * the Qt Widgets page, so both pages share one set of translations.
 */
QHash<QString, QString> generalSettingsTexts()
{
    using OCC::GeneralSettings;
    return {
        {u"launchOnStartup"_s, withoutMnemonic(GeneralSettings::tr("&Launch on System Startup"))},
        {u"launchOnStartupManaged"_s, GeneralSettings::tr("You cannot disable autostart because system-wide autostart is enabled.")},
        {u"monoIcons"_s, withoutMnemonic(GeneralSettings::tr("Use &Monochrome Icons"))},
        {u"monoIconsHelp"_s, GeneralSettings::tr("For System Tray")},
        {u"fileProvider"_s, withoutMnemonic(GeneralSettings::tr("Enable &File Provider"))},
        {u"fileProviderDescription"_s,
         GeneralSettings::tr("Files appear in Finder under the \"Locations\" section and do not use local storage space; contents download automatically when "
                             "you open a file. Applies to all accounts and replaces classic sync folders and their Finder integration.")},
        //: Header of the section with the notification settings on the General settings page
        {u"notifications"_s, GeneralSettings::tr("Notifications")},
        {u"serverNotifications"_s, withoutMnemonic(GeneralSettings::tr("Show Server &Notifications"))},
        {u"serverNotificationsHelp"_s, GeneralSettings::tr("Server notifications that require attention.")},
        {u"chatNotifications"_s, GeneralSettings::tr("Show Chat Notifications")},
        {u"chatNotificationsHelp"_s, GeneralSettings::tr("Show chat notification dialogs.")},
        {u"callNotifications"_s, GeneralSettings::tr("Show Call Notifications")},
        {u"callNotificationsHelp"_s, GeneralSettings::tr("Show call notification dialogs.")},
        {u"quotaWarningNotifications"_s, withoutMnemonic(GeneralSettings::tr("Show &Quota Warning Notifications"))},
        {u"quotaWarningNotificationsHelp"_s, GeneralSettings::tr("Show notification when quota usage exceeds 80%.")},
    };
}

}

namespace OCC::Mac
{

SwiftUISettingsPage *createGeneralSettingsPage(QWidget *parent)
{
    auto *const model = new GeneralSettingsModel;
    auto *const page = new SwiftUISettingsPage(SwiftUISettingsPage::View::General, model, generalSettingsTexts(), parent);
    model->setParent(page);

    // The mode is read-only in the model: it only changes once the user confirmed.
    page->setPropertyWriter(u"fileProviderModeEnabled"_s, [page, model](const QVariant &value) {
        const auto enable = value.toBool();
        if (enable == model->fileProviderModeEnabled()) {
            return;
        }
        const auto confirmation = model->fileProviderModeConfirmation(enable);
        page->presentConfirmation(confirmation.title, confirmation.text, confirmation.acceptButton, confirmation.cancelButton, [model, enable] {
            model->setFileProviderModeEnabled(enable);
        });
    });

    QObject::connect(model, &GeneralSettingsModel::launchOnStartupApprovalRequired, page, [page] {
        page->presentAlert(GeneralSettingsModel::launchOnStartupApprovalTitle(), GeneralSettingsModel::launchOnStartupApprovalText());
    });

    return page;
}

}
