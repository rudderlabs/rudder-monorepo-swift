//
//  ObjCBrazeIntegrationTests.swift
//  RudderIntegrationBrazeTests
//

import Testing
import Foundation
import RudderStackAnalytics
@testable import RudderIntegrationBraze

private final class DebugCapturingLogger: Logger, @unchecked Sendable {
    private let lock = NSLock()
    private var _debugMessages: [String] = []

    var debugMessages: [String] {
        lock.lock()
        defer { lock.unlock() }
        return _debugMessages
    }

    func debug(log: String) {
        lock.lock()
        defer { lock.unlock() }
        _debugMessages.append(log)
    }
}

@Suite
struct ObjCBrazeIntegrationTests {

    private func makeAnalytics(logger: Logger? = nil, logLevel: LogLevel = .debug) -> Analytics {
        let config = Configuration(
            writeKey: "test-write-key-\(UUID().uuidString)",
            dataPlaneUrl: "https://data.invalid",
            controlPlaneUrl: "https://config.invalid",
            logger: logger,
            logLevel: logLevel
        )
        return Analytics(configuration: config)
    }

    @Test("given a new wrapper, when setup is not called, then the wrapped integration has no analytics")
    func testWrappedIntegrationStartsWithoutAnalytics() {
        let wrapper = ObjCBrazeIntegration()

        #expect(wrapper.brazeIntegration.analytics == nil)
    }

    @Test("given an analytics client, when setup is called through ObjCPlugin, then create sets user alias, log level, and logger")
    func testSetupPropagatesAnalyticsToCreate() throws {
        let logger = DebugCapturingLogger()
        let analytics = makeAnalytics(logger: logger, logLevel: .debug)
        defer { analytics.shutdown() }

        let mockAdapter = MockBrazeAdapter()
        let wrapper = ObjCBrazeIntegration(brazeIntegration: BrazeIntegration(brazeAdapter: mockAdapter))
        let plugin: ObjCPlugin = wrapper
        plugin.setup?(ObjCAnalytics(analytics: analytics))

        let propagated = try #require(wrapper.brazeIntegration.analytics)
        #expect(propagated === analytics)

        var error: NSError?
        let created = wrapper.createWithDestinationConfig(BrazeTestData.validConfig, error: &error)
        #expect(created == true)
        #expect(error == nil)
        #expect(mockAdapter.initSDKCalls.first?.logLevel == .debug)
        #expect(mockAdapter.addUserAliasCalls.count == 1)
        #expect(mockAdapter.addUserAliasCalls.first?.alias == analytics.anonymousId)
        #expect(mockAdapter.addUserAliasCalls.first?.label == "rudder_id")
        #expect(mockAdapter.logger != nil)

        let updated = wrapper.updateWithDestinationConfig(BrazeTestData.configWithDedupDisabled, error: &error)
        #expect(updated == true)
        #expect(error == nil)
        #expect(logger.debugMessages.contains { $0.contains("Braze configuration updated") })
    }

    @Test("given a wrapper torn down from client A, when reused before client B calls setup, then analytics and adapter logger are cleared")
    func testTeardownClearsAnalyticsAndAdapterLogger() {
        let loggerA = DebugCapturingLogger()
        let analyticsA = makeAnalytics(logger: loggerA, logLevel: .debug)
        defer { analyticsA.shutdown() }

        let loggerB = DebugCapturingLogger()
        let analyticsB = makeAnalytics(logger: loggerB, logLevel: .debug)
        defer { analyticsB.shutdown() }

        let mockAdapter = MockBrazeAdapter()
        let wrapper = ObjCBrazeIntegration(brazeIntegration: BrazeIntegration(brazeAdapter: mockAdapter))
        let plugin: ObjCPlugin = wrapper
        plugin.setup?(ObjCAnalytics(analytics: analyticsA))

        var error: NSError?
        #expect(wrapper.createWithDestinationConfig(BrazeTestData.validConfig, error: &error) == true)
        #expect(mockAdapter.logger != nil)
        let messagesAfterClientA = loggerA.debugMessages.count

        plugin.teardown?()
        #expect(wrapper.brazeIntegration.analytics == nil)
        #expect(mockAdapter.logger == nil)

        #expect(wrapper.updateWithDestinationConfig(BrazeTestData.configWithDedupDisabled, error: &error) == true)
        #expect(loggerA.debugMessages.count == messagesAfterClientA)

        plugin.setup?(ObjCAnalytics(analytics: analyticsB))
        #expect(wrapper.updateWithDestinationConfig(BrazeTestData.validConfig, error: &error) == true)
        #expect(loggerA.debugMessages.count == messagesAfterClientA)
        #expect(loggerB.debugMessages.contains { $0.contains("Braze configuration updated") })
    }
}
