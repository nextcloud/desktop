/*
 * SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
 * SPDX-License-Identifier: GPL-2.0-or-later
 */

import SwiftUI

/// What one settings page shows: the values of the properties of a C++ model object, and
/// the translated texts of the page.
///
/// The C++ side (`OCC::Mac::SwiftUISettingsPage`) pushes every property value here whenever
/// the model notifies a change, and receives the changes the user makes through
/// `writeHandler`. The model stays the only source of truth: a control never shows a value
/// that the model did not confirm.
@MainActor
@objc(NCSettingsPageModel)
public final class SettingsPageModel: NSObject, ObservableObject {
    /// An alert or confirmation dialog the page shows.
    struct Alert: Identifiable {
        let id = UUID()
        let title: String
        let message: String
        /// The button that runs `confirm`, or `nil` for an alert with just an OK button.
        let confirmButton: String?
        let cancelButton: String?
        let confirm: () -> Void
    }

    @Published private(set) var values: [String: Any] = [:]
    @Published var alert: Alert?

    private let texts: [String: String]
    private let writeHandler: (String, Any) -> Void

    /// - Parameters:
    ///   - texts: the page's translated texts by key; Qt's translation system provides them.
    ///   - writeHandler: called with the property name and the new value when the user changes a value.
    @objc public init(texts: [String: String], writeHandler: @escaping (String, Any) -> Void) {
        self.texts = texts
        self.writeHandler = writeHandler
    }

    /// Returns the current value of the property `name`, as pushed by `setValue(_:forProperty:)`.
    @objc public func value(forProperty name: String) -> Any? {
        values[name]
    }

    /// Updates the value of the property `name`.
    @objc(setValue:forProperty:) public func setValue(_ value: Any, forProperty name: String) {
        values[name] = value
    }

    /// Reports a change the user made to the property `name`, as a control does.
    @objc(writeValue:forProperty:) public func write(_ value: Any, forProperty name: String) {
        writeHandler(name, value)
        // The model may have refused or adjusted the change: show its value again.
        objectWillChange.send()
    }

    /// The title of the alert or confirmation dialog the page shows, or `nil`.
    @objc public var presentedAlertTitle: String? {
        alert?.title
    }

    /// Shows an alert with an OK button.
    @objc public func presentAlert(title: String, message: String) {
        alert = Alert(title: title, message: message, confirmButton: nil, cancelButton: nil, confirm: {})
    }

    /// Asks a question; `confirm` runs only when the user picks `confirmButton`.
    @objc public func presentConfirmation(title: String,
                                          message: String,
                                          confirmButton: String,
                                          cancelButton: String,
                                          confirm: @escaping () -> Void) {
        alert = Alert(title: title, message: message, confirmButton: confirmButton, cancelButton: cancelButton, confirm: confirm)
    }

    func text(_ key: String) -> String {
        texts[key] ?? ""
    }

    func bool(_ name: String) -> Bool {
        (values[name] as? Bool) ?? false
    }

    func string(_ name: String) -> String {
        (values[name] as? String) ?? ""
    }

    /// A binding for a control that changes the boolean property `name`.
    func binding(_ name: String) -> Binding<Bool> {
        Binding(
            get: { self.bool(name) },
            set: { self.write($0, forProperty: name) }
        )
    }
}
