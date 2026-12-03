/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import SwiftUI

/// The General settings page, laid out like the panes of System Settings.
///
/// The property names are those of `OCC::GeneralSettingsModel`, the text keys those of
/// `OCC::Mac::createGeneralSettingsPage()`.
struct GeneralSettingsView: View {
    @ObservedObject var model: SettingsPageModel

    var body: some View {
        Form {
            Section {
                Toggle(model.text("launchOnStartup"), isOn: model.binding("launchOnStartup"))
                    .disabled(!model.bool("launchOnStartupEditable"))
                    .help(model.bool("launchOnStartupEditable") ? "" : model.text("launchOnStartupManaged"))
                if model.bool("monoIconsAvailable") {
                    Toggle(model.text("monoIcons"), isOn: model.binding("monoIcons"))
                        .help(model.text("monoIconsHelp"))
                }
            }

            if model.bool("fileProviderAvailable") {
                Section {
                    Toggle(isOn: model.binding("fileProviderModeEnabled")) {
                        Text(model.text("fileProvider"))
                        if !model.string("fileProviderManagedText").isEmpty {
                            Text(model.string("fileProviderManagedText"))
                        }
                    }
                    .disabled(!model.bool("fileProviderEditable"))
                } footer: {
                    Text(model.text("fileProviderDescription"))
                        .foregroundStyle(.secondary)
                }
            }

            Section(model.text("notifications")) {
                Toggle(model.text("serverNotifications"), isOn: model.binding("serverNotifications"))
                    .help(model.text("serverNotificationsHelp"))
                Group {
                    Toggle(model.text("chatNotifications"), isOn: model.binding("chatNotifications"))
                        .help(model.text("chatNotificationsHelp"))
                    Toggle(model.text("callNotifications"), isOn: model.binding("callNotifications"))
                        .help(model.text("callNotificationsHelp"))
                    Toggle(model.text("quotaWarningNotifications"), isOn: model.binding("quotaWarningNotifications"))
                        .help(model.text("quotaWarningNotificationsHelp"))
                }
                .disabled(!model.bool("serverNotifications"))
            }
        }
        .formStyle(.grouped)
        .toggleStyle(.switch)
        // The settings window sizes itself to the page, so the form neither scrolls nor
        // paints a background of its own.
        .scrollDisabled(true)
        .scrollContentBackground(.hidden)
        .fixedSize(horizontal: false, vertical: true)
        .settingsAlert(model: model)
    }
}
