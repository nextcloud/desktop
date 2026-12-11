// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: LGPL-3.0-or-later

import Alamofire
import Foundation

/// Bridges Progress cancellation to the Swift task and registered network requests,
/// since cancelling the task alone does not stop requests managed through callbacks.
final class NetworkOperationCancellation: @unchecked Sendable {
    private let logger: FileProviderLogger
    private let lock = NSLock()
    private var cancelled = false
    private var cancelledBySessionStop = false
    private var finished = false
    private var allowsPause = true
    private var progress: Progress?
    private var taskCancellation: (@Sendable () -> Void)?
    private var request: Request?
    private var sessionTask: URLSessionTask?

    init(log: any FileProviderLogging) {
        logger = FileProviderLogger(category: "NetworkOperationCancellation", log: log)
    }

    var isCancelled: Bool {
        lock.lock()
        let wasCancelled = cancelled
        let activeProgress = progress
        lock.unlock()
        // Progress can report cancellation before its handler runs.
        return wasCancelled || activeProgress?.isCancelled == true
    }

    var wasCancelledBySessionStop: Bool {
        let (stopped, activeProgress) = lock.withLock { (cancelledBySessionStop, progress) }
        return stopped && activeProgress?.isCancelled != true
    }

    func checkCancellation() throws {
        guard !isCancelled else { throw CocoaError(.userCancelled) }
    }

    func cancel(forSessionStop: Bool = false) {
        lock.lock()
        let shouldLog = !cancelled && !finished
        cancelled = true
        cancelledBySessionStop = cancelledBySessionStop || forSessionStop
        let taskCancellation = taskCancellation
        let request = request
        let sessionTask = sessionTask
        lock.unlock()
        if shouldLog {
            logger.debug("Cancelling the network operation.")
        }
        taskCancellation?()
        request?.cancel()
        sessionTask?.cancel()
    }

    /// A sent write must be allowed to finish while the account session drains.
    func prepareForDrain() {
        lock.withLock {
            guard !finished, !cancelled, allowsPause else { return }
            allowsPause = false
            progress?.pausingHandler = nil
            progress?.resumingHandler = nil
            if let request, request.isSuspended {
                request.resume()
            }
        }
    }

    func register(request: Request) {
        lock.lock()
        if !finished {
            self.request = request
            if allowsPause, !cancelled {
                progress?.pausingHandler = { [weak self] in self?.setPaused(true, request: request) }
                progress?.resumingHandler = { [weak self] in self?.setPaused(false, request: request) }
            }
        }
        let cancelled = cancelled || finished
        lock.unlock()
        if cancelled {
            request.cancel()
        }
    }

    private func setPaused(_ paused: Bool, request: Request) {
        lock.withLock {
            guard allowsPause, !cancelled, self.request === request else { return }
            if paused {
                request.suspend()
            } else {
                request.resume()
            }
        }
    }

    func register(task: URLSessionTask) {
        lock.lock()
        if !finished {
            sessionTask = task
        }
        let cancelled = cancelled || finished
        lock.unlock()
        if cancelled {
            task.cancel()
        }
    }

    func run<Result: Sendable>(
        progress: Progress,
        operation: sending @escaping (NetworkOperationCancellation) async -> Result
    ) async -> Result {
        let session = AccountSyncSession.uploadSession
        let stopWrite: @Sendable () -> Void = { [weak session] in
            if session?.shouldCancelWrites == true {
                self.cancel(forSessionStop: true)
            } else {
                self.prepareForDrain()
            }
        }
        let drainOperation = session?.begin(cancellation: stopWrite)
        if session != nil, drainOperation == nil {
            stopWrite()
        }
        defer { drainOperation?.finish() }

        lock.withLock {
            self.progress = progress
            progress.cancellationHandler = { self.cancel() }
        }
        if progress.isCancelled || Task.isCancelled {
            cancel()
        }
        let task = Task { await operation(self) }
        registerTaskCancellation { task.cancel() }
        if progress.isCancelled {
            cancel()
        }
        defer { finish() }
        return await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            self.cancel()
        }
    }

    private func registerTaskCancellation(_ handler: @Sendable @escaping () -> Void) {
        lock.lock()
        taskCancellation = handler
        let cancelled = cancelled
        lock.unlock()
        if cancelled {
            handler()
        }
    }

    private func finish() {
        lock.lock()
        finished = true
        progress?.cancellationHandler = nil
        progress?.pausingHandler = nil
        progress?.resumingHandler = nil
        progress = nil
        taskCancellation = nil
        request = nil
        sessionTask = nil
        lock.unlock()
    }
}
