//
//  ObjCAppsFlyerIntegrationTests.swift
//  RudderIntegrationAppsFlyerTests
//

import Testing
import Foundation
import RudderStackAnalytics
@testable import RudderIntegrationAppsFlyer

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
struct ObjCAppsFlyerIntegrationTests {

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
        let wrapper = ObjCAppsFlyerIntegration()

        #expect(wrapper.appsFlyerIntegration.analytics == nil)
    }

    @Test("given an analytics client, when setup is called through ObjCPlugin, then the wrapped integration receives it and logs through its logger")
    func testSetupPropagatesAnalytics() throws {
        let logger = DebugCapturingLogger()
        let analytics = makeAnalytics(logger: logger, logLevel: .debug)
        defer { analytics.shutdown() }

        let mockAdapter = MockAppsFlyerAdapter()
        let wrapper = ObjCAppsFlyerIntegration(appsFlyerIntegration: AppsFlyerIntegration(appsFlyerAdapter: mockAdapter))
        let plugin: ObjCPlugin = wrapper
        plugin.setup?(ObjCAnalytics(analytics: analytics))

        let propagated = try #require(wrapper.appsFlyerIntegration.analytics)
        #expect(propagated === analytics)

        var error: NSError?
        let created = wrapper.createWithDestinationConfig(["useRichEventName": false], error: &error)
        #expect(created == true)
        #expect(error == nil)
        #expect(logger.debugMessages.contains { $0.contains("AppsFlyer integration initialized") })
    }

    @Test("given a wrapper torn down from client A, when reused before client B calls setup, then client A receives no logs")
    func testTeardownClearsAnalyticsOnReuse() {
        let loggerA = DebugCapturingLogger()
        let analyticsA = makeAnalytics(logger: loggerA, logLevel: .debug)
        defer { analyticsA.shutdown() }

        let loggerB = DebugCapturingLogger()
        let analyticsB = makeAnalytics(logger: loggerB, logLevel: .debug)
        defer { analyticsB.shutdown() }

        let wrapper = ObjCAppsFlyerIntegration(appsFlyerIntegration: AppsFlyerIntegration(appsFlyerAdapter: MockAppsFlyerAdapter()))
        let plugin: ObjCPlugin = wrapper
        plugin.setup?(ObjCAnalytics(analytics: analyticsA))

        var error: NSError?
        #expect(wrapper.createWithDestinationConfig(["useRichEventName": false], error: &error) == true)

        plugin.teardown?()
        #expect(wrapper.appsFlyerIntegration.analytics == nil)

        // Simulates client B delivering an update before create/setup runs
        #expect(wrapper.updateWithDestinationConfig([:], error: &error) == true)
        #expect(!loggerA.debugMessages.contains { $0.contains("AppsFlyer integration configuration updated") })

        plugin.setup?(ObjCAnalytics(analytics: analyticsB))
        #expect(wrapper.updateWithDestinationConfig(["useRichEventName": true], error: &error) == true)
        #expect(!loggerA.debugMessages.contains { $0.contains("AppsFlyer integration configuration updated") })
        #expect(loggerB.debugMessages.contains { $0.contains("AppsFlyer integration configuration updated") })
    }
}
