//
//  ObjCFacebookIntegrationTests.swift
//  RudderIntegrationFacebookTests
//

import Testing
import Foundation
import RudderStackAnalytics
@testable import RudderIntegrationFacebook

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
struct ObjCFacebookIntegrationTests {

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

    private func makeWrapper() -> (ObjCFacebookIntegration, MockFacebookSettingsAdapter) {
        let settings = MockFacebookSettingsAdapter()
        let integration = FacebookIntegration(appEventsAdapter: MockFacebookAppEventsAdapter(), settingsAdapter: settings)
        return (ObjCFacebookIntegration(facebookIntegration: integration), settings)
    }

    @Test("given a new wrapper, when setup is not called, then the wrapped integration has no analytics")
    func testWrappedIntegrationStartsWithoutAnalytics() {
        let wrapper = ObjCFacebookIntegration()

        #expect(wrapper.facebookIntegration.analytics == nil)
    }

    @Test("given an analytics client, when setup is called through ObjCPlugin, then the wrapped integration receives it and logs through its logger")
    func testSetupPropagatesAnalytics() throws {
        let logger = DebugCapturingLogger()
        let analytics = makeAnalytics(logger: logger, logLevel: .debug)
        defer { analytics.shutdown() }

        let (wrapper, _) = makeWrapper()
        let plugin: ObjCPlugin = wrapper
        plugin.setup?(ObjCAnalytics(analytics: analytics))

        let propagated = try #require(wrapper.facebookIntegration.analytics)
        #expect(propagated === analytics)

        wrapper.reset()
        #expect(logger.debugMessages.contains { $0.contains("FacebookIntegration: User data and ID reset successfully") })
    }

    @Test("given a wrapper torn down from client A, when reused before client B calls setup, then client A receives no logs")
    func testTeardownClearsAnalyticsOnReuse() {
        let loggerA = DebugCapturingLogger()
        let analyticsA = makeAnalytics(logger: loggerA, logLevel: .debug)
        defer { analyticsA.shutdown() }

        let loggerB = DebugCapturingLogger()
        let analyticsB = makeAnalytics(logger: loggerB, logLevel: .debug)
        defer { analyticsB.shutdown() }

        let (wrapper, _) = makeWrapper()
        let plugin: ObjCPlugin = wrapper
        plugin.setup?(ObjCAnalytics(analytics: analyticsA))

        var error: NSError?
        #expect(wrapper.createWithDestinationConfig(["limitedDataUse": true], error: &error) == true)

        plugin.teardown?()
        #expect(wrapper.facebookIntegration.analytics == nil)

        #expect(wrapper.updateWithDestinationConfig([:], error: &error) == true)
        #expect(!loggerA.debugMessages.contains { $0.contains("FacebookIntegration: Empty destination config") })

        plugin.setup?(ObjCAnalytics(analytics: analyticsB))
        #expect(wrapper.updateWithDestinationConfig([:], error: &error) == true)
        #expect(!loggerA.debugMessages.contains { $0.contains("FacebookIntegration: Empty destination config") })
        #expect(loggerB.debugMessages.contains { $0.contains("FacebookIntegration: Empty destination config") })
    }

    @Test("given limited data use is on through the Obj-C wrapper, when the destination is disabled or missing and update gets an empty config, then the data processing options stay")
    func testEmptyUpdateKeepsDataProcessingOptions() {
        let (wrapper, settings) = makeWrapper()
        var error: NSError?
        #expect(wrapper.createWithDestinationConfig(["limitedDataUse": true, "dpoState": "1000", "dpoCountry": "1"], error: &error))

        #expect(wrapper.updateWithDestinationConfig([:], error: &error))

        #expect(error == nil)
        #expect(settings.setDataProcessingOptionsCalls.count == 1)
        #expect(settings.setDataProcessingOptionsCalls[0].options == ["LDU"])
    }

    @Test("given the Obj-C wrapper, when an update sets limited data use explicitly, then it applies", arguments: [true, false])
    func testExplicitUpdateApplies(limitedDataUse: Bool) {
        let (wrapper, settings) = makeWrapper()
        var error: NSError?
        #expect(wrapper.createWithDestinationConfig(["limitedDataUse": !limitedDataUse], error: &error))

        #expect(wrapper.updateWithDestinationConfig(["limitedDataUse": limitedDataUse, "dpoState": "1000", "dpoCountry": "1"], error: &error))

        #expect(error == nil)
        #expect(settings.setDataProcessingOptionsCalls.count == 2)
        #expect(settings.setDataProcessingOptionsCalls[1].options == (limitedDataUse ? ["LDU"] : []))
    }
}
