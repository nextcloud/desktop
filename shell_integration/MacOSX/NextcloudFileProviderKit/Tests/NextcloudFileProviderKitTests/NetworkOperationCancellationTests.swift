// SPDX-FileCopyrightText: 2026 Nextcloud GmbH and Nextcloud contributors
// SPDX-License-Identifier: LGPL-3.0-or-later

import Alamofire
import Foundation
@testable import NextcloudFileProviderKit
import NextcloudFileProviderKitMocks
import Testing

@Suite(.timeLimit(.minutes(1)))
struct NetworkOperationCancellationTests {
    @Test
    func progressCancellationCancelsRunningTask() async throws {
        let progress = Progress()
        let (pending, continuation) = AsyncStream<Void>.makeStream()
        defer { continuation.finish() }
        let task = Task {
            await NetworkOperationCancellation(log: FileProviderLogMock()).run(progress: progress) { _ in
                progress.cancel()
                // Leave the worker suspended until its task is cancelled.
                var iterator = pending.makeAsyncIterator()
                _ = await iterator.next()
                return Task.isCancelled
            }
        }
        #expect(try await testTaskValue(of: task, timeout: progressCancellationTimeout))
        #expect(progress.cancellationHandler == nil)
    }

    @Test
    func parentCancellationReachesOperationTask() async throws {
        let progress = Progress()
        let (started, continuation) = AsyncStream<Void>.makeStream()
        defer { continuation.finish() }
        let task = Task {
            await NetworkOperationCancellation(log: FileProviderLogMock()).run(progress: progress) { _ in
                continuation.yield(())
                let cancelled = await waitForCancellation()
                #expect(cancelled)
                return Task.isCancelled
            }
        }
        defer { task.cancel() }
        try #require(try await nextTestValue(from: started) != nil)
        task.cancel()
        #expect(try await testTaskValue(of: task))
        #expect(progress.cancellationHandler == nil)
    }

    @Test(arguments: [false, true])
    func networkTaskIsCancelledEvenWhenRegisteredLate(cancelBeforeRegistration: Bool) async throws {
        let cancellation = NetworkOperationCancellation(log: FileProviderLogMock())
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (completion, continuation) = AsyncStream<Int>.makeStream()
        defer { continuation.finish() }
        let task = try session.dataTask(with: #require(URL(string: "https://example.invalid/resource"))) { _, _, error in
            continuation.yield((error as NSError?)?.code ?? 0)
            continuation.finish()
        }
        if cancelBeforeRegistration {
            cancellation.cancel()
        }
        cancellation.register(task: task)
        if !cancelBeforeRegistration {
            cancellation.cancel()
        }
        #expect(try await nextTestValue(from: completion) == NSURLErrorCancelled)
    }

    @Test
    func networkRequestIsCancelledAndHandlersAreReleased() async throws {
        let (cancelledRequests, continuation) = AsyncStream<ObjectIdentifier>.makeStream()
        defer { continuation.finish() }
        let monitor = ClosureEventMonitor()
        monitor.requestDidCancel = { continuation.yield(ObjectIdentifier($0)) }
        let session = Session(startRequestsImmediately: false, eventMonitors: [monitor])
        let requests: [Request] = [
            session.upload(Data(), to: "https://example.invalid/resource"),
            session.download("https://example.invalid/resource"),
            session.request("https://example.invalid/resource")
        ]
        for request in requests {
            let progress = Progress()
            let task = Task {
                await NetworkOperationCancellation(log: FileProviderLogMock()).run(progress: progress) { cancellation in
                    cancellation.register(request: request)
                    #expect(progress.pausingHandler != nil)
                    #expect(progress.resumingHandler != nil)
                    progress.cancel()
                    // Like a request callback, this wait outlives cancellation of the worker task.
                    return await Task.detached {
                        var iterator = cancelledRequests.makeAsyncIterator()
                        return await iterator.next()
                    }.value
                }
            }
            let cancelledRequest = try await testTaskValue(of: task, timeout: progressCancellationTimeout)
            #expect(cancelledRequest == ObjectIdentifier(request))
            #expect(request.isCancelled)
            #expect(progress.cancellationHandler == nil)
            #expect(progress.pausingHandler == nil)
            #expect(progress.resumingHandler == nil)
        }
    }

    @Test
    func drainingResumesAnUploadAndPreventsFurtherPausing() async {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [MockHTTPURLProtocol.self]
        let host = UUID().uuidString.lowercased() + ".example.invalid"
        MockHTTPURLProtocol.setHandlers(forHost: host, start: { _ in }, stop: { _ in })
        defer { MockHTTPURLProtocol.removeHandlers(forHost: host) }
        let session = Session(configuration: configuration, startRequestsImmediately: false)
        let request = session.upload(Data(), to: "https://" + host + "/file")
        let lateRequest = session.upload(Data(), to: "https://" + host + "/late")
        defer {
            request.cancel()
            lateRequest.cancel()
        }

        let progress = Progress()
        await NetworkOperationCancellation(log: FileProviderLogMock()).run(progress: progress) { cancellation in
            cancellation.register(request: request)
            let pause = progress.pausingHandler
            #expect(pause != nil)
            pause?()
            #expect(request.isSuspended)

            cancellation.prepareForDrain()
            #expect(request.isResumed)
            pause?()
            #expect(request.isResumed)

            cancellation.register(request: lateRequest)
            #expect(progress.pausingHandler == nil)
            #expect(!lateRequest.isSuspended)
            #expect(!lateRequest.isCancelled)
        }
    }

    @Test
    func requestRegisteredAfterCancellationIsCancelled() async throws {
        let (cancelledRequests, continuation) = AsyncStream<ObjectIdentifier>.makeStream()
        defer { continuation.finish() }
        let monitor = ClosureEventMonitor()
        monitor.requestDidCancel = { continuation.yield(ObjectIdentifier($0)) }
        let session = Session(startRequestsImmediately: false, eventMonitors: [monitor])
        let requests: [Request] = [
            session.upload(Data(), to: "https://example.invalid/resource"),
            session.download("https://example.invalid/resource"),
            session.request("https://example.invalid/resource")
        ]
        for request in requests {
            let cancellation = NetworkOperationCancellation(log: FileProviderLogMock())
            cancellation.cancel()
            cancellation.register(request: request)
            try #require(request.isCancelled)
            #expect(try await nextTestValue(from: cancelledRequests) == ObjectIdentifier(request))
        }
    }

    @Test
    func taskRegisteredAfterCompletionIsCancelled() async throws {
        let cancellation = NetworkOperationCancellation(log: FileProviderLogMock())
        await cancellation.run(progress: Progress()) { _ in }
        let session = URLSession(configuration: .ephemeral)
        defer { session.invalidateAndCancel() }
        let (completion, continuation) = AsyncStream<Int>.makeStream()
        defer { continuation.finish() }
        let task = try session.dataTask(with: #require(URL(string: "https://example.invalid/resource"))) { _, _, error in
            continuation.yield((error as NSError?)?.code ?? 0)
            continuation.finish()
        }
        cancellation.register(task: task)
        #expect(try await nextTestValue(from: completion) == NSURLErrorCancelled)
    }

    @Test
    func completionReleasesCancellationHandler() async {
        let progress = Progress()
        weak var released: NetworkOperationCancellation?
        do {
            let cancellation = NetworkOperationCancellation(log: FileProviderLogMock())
            released = cancellation
            let result = await cancellation.run(progress: progress) { _ in 42 }
            #expect(result == 42)
        }
        #expect(progress.cancellationHandler == nil)
        #expect(released == nil)
    }
}
