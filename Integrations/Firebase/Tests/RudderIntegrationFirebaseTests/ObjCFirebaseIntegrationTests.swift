//
//  ObjCFirebaseIntegrationTests.swift
//  RudderIntegrationFirebaseTests
//

import Testing
import Foundation
import RudderStackAnalytics
@testable import RudderIntegrationFirebase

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
struct ObjCFirebaseIntegrationTests {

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
        let wrapper = ObjCFirebaseIntegration()

        #expect(wrapper.firebaseIntegration.analytics == nil)
    }

    @Test("given an analytics client, when setup is called through ObjCPlugin, then the wrapped integration receives it and logs through its logger")
    func testSetupPropagatesAnalytics() throws {
        let logger = DebugCapturingLogger()
        let analytics = makeAnalytics(logger: logger, logLevel: .debug)
        defer { analytics.shutdown() }

        let integration = FirebaseIntegration(
            analyticsAdapter: MockFirebaseAnalyticsAdapter(),
            appAdapter: MockFirebaseAppAdapter()
        )
        let wrapper = ObjCFirebaseIntegration(firebaseIntegration: integration)
        let plugin: ObjCPlugin = wrapper
        plugin.setup?(ObjCAnalytics(analytics: analytics))

        let propagated = try #require(wrapper.firebaseIntegration.analytics)
        #expect(propagated === analytics)

        var error: NSError?
        let created = wrapper.createWithDestinationConfig([:], error: &error)
        #expect(created == true)
        #expect(error == nil)
        #expect(logger.debugMessages.contains { $0.contains("Firebase is initialized") })
    }

    @Test("given a wrapper torn down from client A, when reused with client B, then client A receives no further logs")
    func testTeardownClearsAnalyticsOnReuse() {
        let loggerA = DebugCapturingLogger()
        let analyticsA = makeAnalytics(logger: loggerA, logLevel: .debug)
        defer { analyticsA.shutdown() }

        let loggerB = DebugCapturingLogger()
        let analyticsB = makeAnalytics(logger: loggerB, logLevel: .debug)
        defer { analyticsB.shutdown() }

        let integration = FirebaseIntegration(
            analyticsAdapter: MockFirebaseAnalyticsAdapter(),
            appAdapter: MockFirebaseAppAdapter()
        )
        let wrapper = ObjCFirebaseIntegration(firebaseIntegration: integration)
        let plugin: ObjCPlugin = wrapper
        plugin.setup?(ObjCAnalytics(analytics: analyticsA))

        var error: NSError?
        #expect(wrapper.createWithDestinationConfig([:], error: &error) == true)

        plugin.teardown?()
        #expect(wrapper.firebaseIntegration.analytics == nil)

        #expect(wrapper.createWithDestinationConfig([:], error: &error) == true)
        #expect(!loggerA.debugMessages.contains { $0.contains("Firebase core already initialized") })

        plugin.setup?(ObjCAnalytics(analytics: analyticsB))
        #expect(wrapper.createWithDestinationConfig([:], error: &error) == true)
        #expect(!loggerA.debugMessages.contains { $0.contains("Firebase core already initialized") })
        #expect(loggerB.debugMessages.contains { $0.contains("Firebase core already initialized") })
    }
}
