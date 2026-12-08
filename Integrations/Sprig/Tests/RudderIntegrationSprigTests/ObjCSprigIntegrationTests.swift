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
}
