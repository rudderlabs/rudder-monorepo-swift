//
//  DuplicateInstanceTests.swift
//  RudderStackAnalyticsTests
//

import Foundation
import Testing
@_spi(RudderStackWrapper) @testable import RudderStackAnalytics

@Suite("Duplicate Instance Tests")
struct DuplicateInstanceTests {

    private let refusedMessage = "An instance for this write key already runs in this process"

    private func makeConfiguration(writeKey: String, logger: MockLogger = MockLogger()) -> Configuration {
        let config = MockProvider.createMockConfiguration(writeKey: writeKey)
        config.trackApplicationLifecycleEvents = false
        config.sessionConfiguration.automaticSessionTracking = false
        config.logger = logger
        return config
    }

    private func makeAnalytics(writeKey: String, logger: MockLogger = MockLogger()) -> Analytics {
        Analytics(configuration: makeConfiguration(writeKey: writeKey, logger: logger))
    }

    @Test("given a running instance, when a second instance starts for its write key, then the second logs one error and ignores calls, and the first keeps sending")
    func testSecondInstanceIsRefused() async {
        let writeKey = MockConstant.mockWriteKey
        let firstLogger = MockLogger()
        let secondLogger = MockLogger()
        let first = makeAnalytics(writeKey: writeKey, logger: firstLogger)
        let firstPlugin = MockEventCapturePlugin()
        first.add(plugin: firstPlugin)

        let second = makeAnalytics(writeKey: writeKey, logger: secondLogger)
        second.track(name: "from second")
        first.track(name: "from first")

        let events = await firstPlugin.waitForEvents(TrackEvent.self, timeout: 1)
        #expect(events.map(\.event) == ["from first"])
        #expect(!first.isAnalyticsShutdown)
        #expect(second.isAnalyticsShutdown)
        #expect(secondLogger.logs.filter { $0.message.contains(refusedMessage) }.count == 1)
        #expect(!firstLogger.hasLog(level: "ERROR", containing: refusedMessage))
        first.shutdown()
    }

    @Test("given a running and a refused instance for a write key, when a wrapper looks up the write key, then it finds only the running instance while it runs")
    func testFindReturnsOnlyTheRunningInstance() {
        let writeKey = MockConstant.mockWriteKey
        #expect(RunningWriteKeys.find(writeKey) == nil)

        let running = makeAnalytics(writeKey: writeKey)
        _ = makeAnalytics(writeKey: writeKey)
        #expect(RunningWriteKeys.find(writeKey) === running)

        running.shutdown()
        #expect(RunningWriteKeys.find(writeKey) == nil)
    }

    @Test("given an instance that is starting, when a wrapper looks up its write key, then it finds the instance only after the start completes")
    func testFindWaitsForTheStartToComplete() {
        let writeKey = MockConstant.mockWriteKey
        let logger = LookupLogger(writeKey: writeKey)
        let config = MockProvider.createMockConfiguration(writeKey: writeKey)
        config.trackApplicationLifecycleEvents = false
        config.sessionConfiguration.automaticSessionTracking = false
        // Consent without consent IDs makes the start log a line after it claims the write key.
        config.consentManagement = ConsentManagementConfiguration(enabled: true)
        config.logger = logger

        let analytics = Analytics(configuration: config)

        #expect(logger.foundDuringStart == [false])
        #expect(RunningWriteKeys.find(writeKey) === analytics)
        analytics.shutdown()
    }

    @Test("given a refused instance, when it shuts down, then the running instance keeps the write key")
    func testRefusedInstanceDoesNotFreeWriteKey() {
        let writeKey = MockConstant.mockWriteKey
        let first = makeAnalytics(writeKey: writeKey)
        let refused = makeAnalytics(writeKey: writeKey)

        refused.shutdown()
        let third = makeAnalytics(writeKey: writeKey)

        #expect(!first.isAnalyticsShutdown)
        #expect(third.isAnalyticsShutdown)
        first.shutdown()
    }

    @Test("given a running instance, when it stops, then a new instance for its write key starts",
          arguments: [false, true])
    func testStoppedInstanceFreesWriteKey(invalidWriteKey: Bool) {
        let writeKey = MockConstant.mockWriteKey
        let first = makeAnalytics(writeKey: writeKey)
        let logger = MockLogger()

        if invalidWriteKey {
            first.handleInvalidWriteKey()
        } else {
            first.shutdown()
        }
        let next = makeAnalytics(writeKey: writeKey, logger: logger)

        #expect(!next.isAnalyticsShutdown)
        #expect(!logger.hasLog(level: "ERROR", containing: refusedMessage))
        next.shutdown()
    }

#if !os(watchOS) // URLProtocol-based mocks don’t work on watchOS..
    @Test("given an instance that shut down and still uploads from its store, when later instances start for its write key, then each starts at once with the identity, and writes to the store only after the instance before it closes the store")
    func testNewInstancesWriteOnlyAfterTheStoreCloses() async throws {
        let writeKey = MockConstant.mockWriteKey
        let host = "store-close-\(UUID().uuidString).dataplane.com"
        let storage = MockStorage()
        let configurations = (0..<4).map { _ in
            let config = MockProvider.createMockConfiguration(writeKey: writeKey, dataPlaneUrl: "https://\(host)", storage: storage)
            config.trackApplicationLifecycleEvents = false
            config.sessionConfiguration.automaticSessionTracking = false
            config.flushPolicies = []
            return config
        }
        let uploads = HeldUploads()
        MockProvider.setupMockURLSession(host: host)
        defer { MockProvider.teardownMockURLSession(host: host) }
        MockURLProtocol.requestHandler = { uploads.receive($0) }

        let first = Analytics(configuration: configurations[0])
        first.identify(userId: "user-1")
        first.track(name: "First Event")
        #expect(await storage.waitForCurrentBatchEvents(expectedCount: 2))
        first.flush()
        #expect(await waitUntil { uploads.bodies.count == 1 })
        let anonymousId = first.anonymousId
        first.shutdown()

        let second = Analytics(configuration: configurations[1])
        #expect(second.userId == "user-1")
        #expect(second.anonymousId == anonymousId)
        second.track(name: "Second Event")
        second.shutdown()
        let third = Analytics(configuration: configurations[2])
        third.track(name: "Third Event")
        let refused = Analytics(configuration: configurations[3])

        #expect(third.userId == "user-1")
        #expect(RunningWriteKeys.find(writeKey) === third)
        #expect(refused.isAnalyticsShutdown)
        try await Task.sleep(nanoseconds: 300_000_000)
        #expect(storage.currentBatchEventCount == 0)
        #expect(uploads.bodies.count == 1)

        uploads.release()
        #expect(await waitUntil(timeout: 5) { storage.currentBatchEventCount == 2 })
        #expect(await storage.waitForEventsContaining("Third Event"))
        let stored = await storage.read().dataItems.map(\.batch).joined()
        let secondIndex = try #require(stored.range(of: "Second Event")?.lowerBound)
        let thirdIndex = try #require(stored.range(of: "Third Event")?.lowerBound)
        #expect(secondIndex < thirdIndex)

        third.flush()
        #expect(await waitUntil(timeout: 5) { uploads.bodies.contains { $0.contains("Third Event") } })
        #expect(uploads.bodies.filter { $0.contains("First Event") }.count == 1)
        #expect(uploads.bodies.allSatisfy { (try? JSONSerialization.jsonObject(with: Data($0.utf8))) != nil })
        third.shutdown()
    }

    @Test("given an instance that shut down and still uploads, when its replacement starts a manual session, the app goes to the background and back, and the old instance closes, then the replacement keeps its manual session and its flush timer")
    func testReplacementKeepsItsSessionAndFlushTimer() async throws {
        let writeKey = MockConstant.mockWriteKey
        let host = "store-close-\(UUID().uuidString).dataplane.com"
        let storage = MockStorage()
        // One policy object for both, as the default configurations share one.
        let frequencyPolicy = FrequencyFlushPolicy(flushIntervalInMillis: 3_600_000)
        let configurations = (0..<2).map { _ in
            let config = MockProvider.createMockConfiguration(writeKey: writeKey, dataPlaneUrl: "https://\(host)", storage: storage)
            config.trackApplicationLifecycleEvents = false
            config.flushPolicies = [frequencyPolicy]
            return config
        }
        // With no timeout, a session handler that still listens starts a new automatic session on the next foreground.
        configurations[0].sessionConfiguration = SessionConfiguration(sessionTimeoutInMillis: 0)
        let uploads = HeldUploads()
        MockProvider.setupMockURLSession(host: host)
        defer { MockProvider.teardownMockURLSession(host: host) }
        MockURLProtocol.requestHandler = { uploads.receive($0) }

        var old: Analytics? = Analytics(configuration: configurations[0])
        weak var closingOld = old
        old?.track(name: "Old Event")
        #expect(await storage.waitForEvents())
        old?.flush()
        #expect(await waitUntil { uploads.bodies.count == 1 })
        #expect(await waitUntil { old.flatMap { frequencyPolicy.flushTimer(for: $0) } != nil })
        let oldTimer = old.flatMap { frequencyPolicy.flushTimer(for: $0) }
        old?.shutdown()
        old = nil
        #expect(await waitUntil { oldTimer?.isValid == false })

        let replacement = Analytics(configuration: configurations[1])
        #expect(await waitUntil { frequencyPolicy.flushTimer(for: replacement) != nil })
        let manualSessionId: UInt64 = 1_234_567_890
        replacement.startSession(sessionId: manualSessionId)
        NotificationCenter.default.post(name: AppLifecycleEvent.background.notificationName, object: nil)
        try await Task.sleep(nanoseconds: 50_000_000)
        NotificationCenter.default.post(name: AppLifecycleEvent.foreground.notificationName, object: nil)
        try await Task.sleep(nanoseconds: 300_000_000)

        uploads.release()
        #expect(await waitUntil(timeout: 5) { closingOld == nil })
        let storedSessionId: String? = storage.read(key: Constants.storageKeys.sessionId)
        #expect(storedSessionId == String(manualSessionId))
        #expect(replacement.sessionId == manualSessionId)
        #expect(frequencyPolicy.flushTimer(for: replacement)?.isValid == true)
        replacement.shutdown()
    }

    @Test("given an instance that shut down and still uploads, when its replacement identifies a user and the old upload then gets a 401, then a restarted instance has the replacement's identity")
    func testLateInvalidWriteKeyKeepsTheReplacementIdentity() async {
        let writeKey = MockConstant.mockWriteKey
        let host = "store-close-\(UUID().uuidString).dataplane.com"
        let storage = MockStorage()
        let configurations = (0..<3).map { _ in
            let config = MockProvider.createMockConfiguration(writeKey: writeKey, dataPlaneUrl: "https://\(host)", storage: storage)
            config.trackApplicationLifecycleEvents = false
            config.sessionConfiguration.automaticSessionTracking = false
            config.flushPolicies = []
            return config
        }
        let uploads = HeldUploads(statusCode: 401)
        MockProvider.setupMockURLSession(host: host)
        defer { MockProvider.teardownMockURLSession(host: host) }
        MockURLProtocol.requestHandler = { uploads.receive($0) }

        let old = Analytics(configuration: configurations[0])
        old.track(name: "Old Event")
        #expect(await storage.waitForEvents())
        old.flush()
        #expect(await waitUntil { uploads.bodies.count == 1 })
        old.shutdown()

        let replacement = Analytics(configuration: configurations[1])
        replacement.identify(userId: "user-2", traits: ["plan": "pro"])
        uploads.release()
        await old.storeClosed.wait()
        #expect(old.isInvalidWriteKey)
        replacement.shutdown()
        await replacement.storeClosed.wait()

        let restarted = Analytics(configuration: configurations[2])
        #expect(restarted.userId == "user-2")
        #expect(restarted.traits?["plan"] as? String == "pro")
        restarted.shutdown()
    }
#endif

    @Test("given an instance that shut down, when a lifecycle callback reaches its session handler after its replacement starts a manual session, then the replacement keeps its manual session")
    func testShutdownStopsTheOldSessionCallbacks() throws {
        let writeKey = MockConstant.mockWriteKey
        let storage = MockStorage()
        let configurations = (0..<2).map { _ in
            let config = MockProvider.createMockConfiguration(writeKey: writeKey, storage: storage)
            config.trackApplicationLifecycleEvents = false
            config.flushPolicies = []
            return config
        }
        // With no timeout, a session handler that still listens starts a new automatic session on the next foreground.
        configurations[0].sessionConfiguration = SessionConfiguration(sessionTimeoutInMillis: 0)

        let old = Analytics(configuration: configurations[0])
        let oldSessionHandler = try #require(old.sessionHandler)
        old.shutdown()
        let replacement = Analytics(configuration: configurations[1])
        let manualSessionId: UInt64 = 1_234_567_890
        replacement.startSession(sessionId: manualSessionId)
        // A foreground that the old lifecycle observer delivers before the old instance runs its cleanup.
        oldSessionHandler.onForeground()

        let storedSessionId: String? = storage.read(key: Constants.storageKeys.sessionId)
        #expect(storedSessionId == String(manualSessionId))
        replacement.shutdown()
    }

    @Test("given an event tracked just before shutdown and a new instance that shuts down at once, when the new instance closes the store, then the old instance closed it first and stored the event")
    func testShutdownStoresTheLastEvent() async {
        for _ in 0..<20 {
            let writeKey = MockConstant.mockWriteKey
            let storage = MockStorage()
            let configurations = (0..<2).map { _ in
                let config = MockProvider.createMockConfiguration(writeKey: writeKey, storage: storage)
                config.trackApplicationLifecycleEvents = false
                config.sessionConfiguration.automaticSessionTracking = false
                config.flushPolicies = []
                return config
            }

            let old = Analytics(configuration: configurations[0])
            old.track(name: "Last Event")
            old.shutdown()
            let new = Analytics(configuration: configurations[1])
            new.shutdown()

            await new.storeClosed.wait()
            #expect(old.storeClosed.isComplete)
            #expect(storage.currentBatchEventCount == 1)
        }
    }

    @Test("given an instance on the default storage that identified a user and shut down, when a new instance starts for its write key, then the new instance has the identity at once")
    func testNewInstanceReadsTheIdentityFromTheDefaultStorage() async {
        let writeKey = MockConstant.mockWriteKey
        MockProvider.setupMockURLSession()
        let configurations = (0..<2).map { _ in
            let config = Configuration(writeKey: writeKey, dataPlaneUrl: MockConstant.mockDataPlaneUrl)
            config.trackApplicationLifecycleEvents = false
            config.sessionConfiguration.automaticSessionTracking = false
            return config
        }

        let first = Analytics(configuration: configurations[0])
        first.identify(userId: "user-1", traits: ["plan": "pro"])
        let anonymousId = first.anonymousId
        first.shutdown()
        let second = Analytics(configuration: configurations[1])

        #expect(second.userId == "user-1")
        #expect(second.anonymousId == anonymousId)
        #expect(second.traits?["plan"] as? String == "pro")
        second.shutdown()
        await second.storeClosed.wait()
        await configurations[1].storage.removeAll()
    }

    @Test("given instances for different write keys, when they start, then both run")
    func testDifferentWriteKeysBothRun() {
        let logger = MockLogger()
        let first = makeAnalytics(writeKey: MockConstant.mockWriteKey, logger: logger)
        let second = makeAnalytics(writeKey: MockConstant.mockWriteKey, logger: logger)

        #expect(!first.isAnalyticsShutdown)
        #expect(!second.isAnalyticsShutdown)
        #expect(!logger.hasLog(level: "ERROR", containing: refusedMessage))
        first.shutdown()
        second.shutdown()
    }

    @Test("given many threads, when each starts an instance for one write key, then exactly one instance runs")
    func testConcurrentStartsKeepOneInstance() {
        let writeKey = MockConstant.mockWriteKey
        let lock = NSLock()
        var instances: [Analytics] = []
        // The mock setup replaces a shared network session, so it runs before the threads start.
        let configurations = (0..<8).map { _ in makeConfiguration(writeKey: writeKey) }

        DispatchQueue.concurrentPerform(iterations: configurations.count) { index in
            let analytics = Analytics(configuration: configurations[index])
            lock.lock()
            instances.append(analytics)
            lock.unlock()
        }

        let running = instances.filter { !$0.isAnalyticsShutdown }
        #expect(running.count == 1)
        running.forEach { $0.shutdown() }
    }
}

/// Records each upload body, and holds each upload until the test releases them.
private final class HeldUploads {
    private let lock = NSLock()
    private let released = DispatchSemaphore(value: 0)
    private let statusCode: Int
    private var storedBodies: [String] = []

    init(statusCode: Int = 200) {
        self.statusCode = statusCode
    }

    var bodies: [String] {
        lock.lock()
        defer { lock.unlock() }
        return storedBodies
    }

    func receive(_ request: URLRequest) -> (Int, Data?, [String: String]?) {
        lock.lock()
        storedBodies.append(String(decoding: request.mockBody ?? Data(), as: UTF8.self))
        lock.unlock()
        // Each upload passes the signal on to the next one.
        if released.wait(timeout: .now() + 10) == .success {
            released.signal()
        }
        return (statusCode, Data("OK".utf8), nil)
    }

    func release() {
        released.signal()
    }
}

/// Looks up the write key when the start logs its consent line, so a test sees what a wrapper SDK finds during the start.
private final class LookupLogger: Logger {
    private let writeKey: String
    private let lock = NSLock()
    private var found: [Bool] = []

    init(writeKey: String) {
        self.writeKey = writeKey
    }

    var foundDuringStart: [Bool] {
        lock.lock()
        defer { lock.unlock() }
        return found
    }

    func info(log: String) {
        guard log.contains("Consent management is enabled") else { return }
        let isFound = RunningWriteKeys.find(writeKey) != nil
        lock.lock()
        found.append(isFound)
        lock.unlock()
    }

    func verbose(log: String) {}
    func debug(log: String) {}
    func warn(log: String) {}
    func error(log: String, error: Error?) {}
}
