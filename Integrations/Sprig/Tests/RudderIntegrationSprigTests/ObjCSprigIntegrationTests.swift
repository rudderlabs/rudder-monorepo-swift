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
}
