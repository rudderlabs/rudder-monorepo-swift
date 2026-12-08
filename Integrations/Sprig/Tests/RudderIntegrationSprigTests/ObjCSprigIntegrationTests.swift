//
//  ObjCSprigIntegrationTests.swift
//  RudderIntegrationSprigTests
//

import Testing
import Foundation
import RudderStackAnalytics
@testable import RudderIntegrationSprig

@Suite
struct ObjCSprigIntegrationTests {

    private func makeAnalytics(logger: Logger? = nil, logLevel: LogLevel = .verbose) -> Analytics {
        let config = Configuration(
            writeKey: "test-write-key-\(UUID().uuidString)",
            dataPlaneUrl: "https://data.invalid",
            controlPlaneUrl: "https://config.invalid",
            logger: logger ?? SilentLogger(),
            logLevel: logLevel
        )
        return Analytics(configuration: config)
    }

    @Test("given a new wrapper, when setup is not called, then the wrapped integration has no analytics")
    func testWrappedIntegrationStartsWithoutAnalytics() {
        let wrapper = ObjCSprigIntegration()

        #expect(wrapper.sprigIntegration.analytics == nil)
    }

    @Test("given an analytics client with verbose logging, when setup is called through ObjCPlugin, then create registers Sprig logging and forwards logs")
    func testSetupPropagatesAnalyticsAndLogging() throws {
        let logger = CapturingLogger()
        let analytics = makeAnalytics(logger: logger, logLevel: .verbose)
        defer { analytics.shutdown() }

        let mockAdapter = MockSprigAdapter()
        let wrapper = ObjCSprigIntegration(sprigIntegration: SprigIntegration(sprigAdapter: mockAdapter))
        let plugin: ObjCPlugin = wrapper
        plugin.setup?(ObjCAnalytics(analytics: analytics))

        let propagated = try #require(wrapper.sprigIntegration.analytics)
        #expect(propagated === analytics)

        var error: NSError?
        let created = wrapper.createWithDestinationConfig(["environmentId": "test-env-123"], error: &error)
        #expect(created == true)
        #expect(error == nil)
        #expect(mockAdapter.registerLoggingListenerCalls.count == 1)

        mockAdapter.registerLoggingListenerCalls.first?("sdk message")
        #expect(logger.verboseMessages.contains("SprigIntegration: sdk message"))
    }

    @Test("given a wrapper with Sprig logging registered, when teardown is called through ObjCPlugin, then listener is unregistered and analytics is cleared")
    func testTeardownUnregistersLoggingAndClearsAnalytics() {
        let loggerA = CapturingLogger()
        let analyticsA = makeAnalytics(logger: loggerA, logLevel: .verbose)
        defer { analyticsA.shutdown() }

        let loggerB = CapturingLogger()
        let analyticsB = makeAnalytics(logger: loggerB, logLevel: .verbose)
        defer { analyticsB.shutdown() }

        let mockAdapter = MockSprigAdapter()
        let wrapper = ObjCSprigIntegration(sprigIntegration: SprigIntegration(sprigAdapter: mockAdapter))
        let plugin: ObjCPlugin = wrapper
        plugin.setup?(ObjCAnalytics(analytics: analyticsA))

        var error: NSError?
        #expect(wrapper.createWithDestinationConfig(["environmentId": "test-env-123"], error: &error) == true)
        #expect(mockAdapter.registerLoggingListenerCalls.count == 1)
        let registeredHandler = mockAdapter.registerLoggingListenerCalls.first

        plugin.teardown?()
        #expect(mockAdapter.unregisterLoggingListenerCalled == true)
        #expect(wrapper.sprigIntegration.analytics == nil)

        // Even if an already-captured listener callback fires after teardown, client A must not receive logs
        registeredHandler?("late message")
        #expect(!loggerA.verboseMessages.contains("SprigIntegration: late message"))

        // Reusing the wrapper with client B routes only client B's listener to client B,
        // and client A's invalidated callback stays silent even after client B starts
        plugin.setup?(ObjCAnalytics(analytics: analyticsB))
        #expect(wrapper.createWithDestinationConfig(["environmentId": "test-env-456"], error: &error) == true)
        #expect(mockAdapter.registerLoggingListenerCalls.count == 2)
        registeredHandler?("late message after B")
        mockAdapter.registerLoggingListenerCalls.last?("client B message")
        #expect(!loggerA.verboseMessages.contains("SprigIntegration: late message after B"))
        #expect(!loggerB.verboseMessages.contains("SprigIntegration: late message after B"))
        #expect(!loggerA.verboseMessages.contains("SprigIntegration: client B message"))
        #expect(loggerB.verboseMessages.contains("SprigIntegration: client B message"))
    }

    @Test("given an in-flight Sprig log callback for client A, when teardown and client B setup overlap with it, then client B never receives client A's message")
    func testInFlightCallbackNeverLogsToReusedClientB() throws {
        let entered = DispatchSemaphore(value: 0)
        let proceed = DispatchSemaphore(value: 0)
        let finished = DispatchSemaphore(value: 0)
        let loggerA = BlockingVerboseLogger(onVerbose: { message in
            if message == "SprigIntegration: in-flight A" {
                entered.signal()
                _ = proceed.wait(timeout: .now() + .seconds(5))
            }
        })
        let analyticsA = makeAnalytics(logger: loggerA, logLevel: .verbose)
        defer { analyticsA.shutdown() }

        let loggerB = CapturingLogger()
        let analyticsB = makeAnalytics(logger: loggerB, logLevel: .verbose)
        defer { analyticsB.shutdown() }

        let mockAdapter = MockSprigAdapter()
        let wrapper = ObjCSprigIntegration(sprigIntegration: SprigIntegration(sprigAdapter: mockAdapter))
        let plugin: ObjCPlugin = wrapper
        plugin.setup?(ObjCAnalytics(analytics: analyticsA))

        var error: NSError?
        #expect(wrapper.createWithDestinationConfig(["environmentId": "test-env-123"], error: &error) == true)
        let handlerA = try #require(mockAdapter.registerLoggingListenerCalls.first)

        DispatchQueue.global().async {
            handlerA("in-flight A")
            finished.signal()
        }

        // Wait until callback A is in flight on loggerA, then tear down and reuse for client B
        #expect(entered.wait(timeout: .now() + .seconds(5)) == .success)
        plugin.teardown?()
        plugin.setup?(ObjCAnalytics(analytics: analyticsB))
        #expect(wrapper.createWithDestinationConfig(["environmentId": "test-env-456"], error: &error) == true)
        proceed.signal()
        #expect(finished.wait(timeout: .now() + .seconds(5)) == .success)

        #expect(loggerA.verboseMessages.contains("SprigIntegration: in-flight A"))
        #expect(!loggerB.verboseMessages.contains("SprigIntegration: in-flight A"))
    }
}

private final class BlockingVerboseLogger: Logger, @unchecked Sendable {
    private let lock = NSLock()
    private var _verboseMessages: [String] = []
    private let onVerbose: (String) -> Void

    init(onVerbose: @escaping (String) -> Void) {
        self.onVerbose = onVerbose
    }

    var verboseMessages: [String] {
        lock.lock()
        defer { lock.unlock() }
        return _verboseMessages
    }

    func verbose(log: String) {
        onVerbose(log)
        lock.lock()
        _verboseMessages.append(log)
        lock.unlock()
    }
}
