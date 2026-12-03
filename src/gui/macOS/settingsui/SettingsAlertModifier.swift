/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import SwiftUI

extension View {
    /// Shows the alerts and confirmation dialogs that `model` presents.
    func settingsAlert(model: SettingsPageModel) -> some View {
        alert(model.alert?.title ?? "",
              isPresented: Binding(get: { model.alert != nil }, set: { if !$0 { model.alert = nil } }),
              presenting: model.alert) { alert in
            if let confirmButton = alert.confirmButton {
                Button(confirmButton, action: alert.confirm)
                Button(alert.cancelButton ?? "", role: .cancel) {}
            }
        } message: { alert in
            Text(alert.message)
        }
    }
}
