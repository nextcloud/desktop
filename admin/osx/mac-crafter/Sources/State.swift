// SPDX-FileCopyrightText: Nextcloud GmbH
// SPDX-FileCopyrightText: 2025 Iva Horn
// SPDX-License-Identifier: GPL-2.0-or-later

import Foundation

///
/// Global state object.
///
actor State {
    private enum Termination {
        case immediate
        case deferred
        case requested
    }

    weak private var process: Process?
    private var termination = Termination.immediate

    static let shared = State()

    ///
    /// Register the shell command process.
    ///
    func register(_ process: Process) {
        self.process = process
    }

    func beginDeferredTermination() {
        termination = .deferred
    }

    func endDeferredTermination() -> Bool {
        let interrupted = termination == .requested
        termination = .immediate
        return interrupted
    }

    func checkForInterrupt() throws {
        if termination == .requested {
            throw CancellationError()
        }
    }

    /// Stop the current process and indicate whether the caller can exit immediately.
    func terminate() -> Bool {
        if let process, process.isRunning {
            process.terminate()
        }
        guard termination != .immediate else { return true }
        termination = .requested
        return false
    }
}
