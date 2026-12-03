/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import SwiftUI

/// Hosts the SwiftUI view of one settings page in an AppKit view that a Qt window can embed.
@MainActor
@objc(NCSettingsPageHost)
public final class SettingsPageHost: NSObject {
    @objc public let model: SettingsPageModel
    private let controller: NSHostingController<AnyView>

    private init<Content: View>(model: SettingsPageModel, content: Content) {
        self.model = model
        controller = NSHostingController(rootView: AnyView(content))
        controller.sizingOptions = [.intrinsicContentSize]
    }

    /// The view that shows the page.
    @objc public var view: NSView {
        controller.view
    }

    /// The height the page needs when it is `width` wide.
    @objc public func height(forWidth width: CGFloat) -> CGFloat {
        controller.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude)).height
    }

    /// Creates the General settings page.
    @objc public static func generalSettings(model: SettingsPageModel) -> SettingsPageHost {
        SettingsPageHost(model: model, content: GeneralSettingsView(model: model))
    }
}
