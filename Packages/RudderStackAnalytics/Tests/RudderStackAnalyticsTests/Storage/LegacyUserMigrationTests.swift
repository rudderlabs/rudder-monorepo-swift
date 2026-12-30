//
//  LegacyUserMigrationTests.swift
//  RudderStackAnalyticsTests
//

import Foundation
import Testing
@testable import RudderStackAnalytics

@Suite("LegacyUserMigration Tests")
class LegacyUserMigrationTests {

    private let suiteName = "legacy-\(UUID().uuidString)"
    private let legacy: UserDefaults
    private let storage = MockKeyValueStorage()
    private let keys = Constants.storageKeys

    init() throws {
        legacy = try #require(UserDefaults(suiteName: suiteName))
    }

    deinit {
        legacy.removePersistentDomain(forName: suiteName)
    }

    private func saveV1User(anonymousId: String = "anon-1", build: String = "7", savedAt: Int = 100) {
        legacy.set(anonymousId, forKey: "rl_anonymous_id")
        legacy.set(#"{"anonymousId":"anon-1","userId":"user-1","id":"crm-1","plan":"pro"}"#, forKey: "rl_traits")
        legacy.set(#"{"source":{"writeKey":"key-1"}}"#, forKey: "rl_server_config")
        legacy.set("1.0", forKey: "rl_application_version_key")
        legacy.set(build, forKey: "rl_application_build_key")
        legacy.set(savedAt, forKey: "rl_server_last_updated")
    }

    private func saveV2User(savedAt: Int = 100) throws {
        let traits: [String: Any] = ["plan": "pro", "since": Date(timeIntervalSince1970: 0), "site": try #require(URL(string: "https://a.b/c"))]
        legacy.set("user-2", forKey: "rs_user_id")
        legacy.set(try NSKeyedArchiver.archivedData(withRootObject: traits, requiringSecureCoding: false), forKey: "rs_traits")
        legacy.set(try PropertyListEncoder().encode(["source": ["writeKey": "key-1"]]), forKey: "rs_server_config")
        legacy.set("2.0", forKey: "rs_application_version_key")
        legacy.set("8", forKey: "rs_application_build_key")
        legacy.set(savedAt, forKey: "rs_server_last_updated")
    }

    private func migrate(writeKey: String = "key-1", collectDeviceId: Bool = true) -> UserIdentity {
        let configuration = Configuration(writeKey: writeKey, dataPlaneUrl: "https://example.com", collectDeviceId: collectDeviceId)
        LegacyUserMigration.run(configuration, storage: storage, defaults: legacy)
        return UserIdentity.initializeState(storage)
    }

    @Test("given a 1.x user, when the migration runs, then the user moves without the internal trait keys")
    func v1User() {
        saveV1User()

        #expect(migrate() == UserIdentity(anonymousId: "anon-1", userId: "user-1", traits: ["id": "crm-1", "plan": "pro"]))
        #expect(storage.read(key: keys.appVersion) == "1.0")
        #expect(storage.read(key: keys.appBuild) == 7)
    }

    @Test("given a 1.x user after an alias call, when the migration runs, then the copy of the user ID leaves the traits")
    func v1UserAfterAlias() {
        saveV1User()
        legacy.set(#"{"anonymousId":"anon-1","userId":"user-1","id":"user-1","plan":"pro"}"#, forKey: "rl_traits")

        #expect(migrate() == UserIdentity(anonymousId: "anon-1", userId: "user-1", traits: ["plan": "pro"]))
    }

    @Test("given a 2.x user, when the migration runs, then dates and URLs in the traits move too")
    func v2User() throws {
        try saveV2User()

        let user = migrate()
        #expect(user.userId == "user-2")
        #expect(user.traits as? [String: String] == ["plan": "pro", "since": "1970-01-01T00:00:00.000Z", "site": "https://a.b/c"])
        #expect(storage.read(key: keys.appBuild) == 8)
    }

    @Test("given a 2.x user, when the migration runs, then the device ID moves as the anonymous ID only with device ID collection", arguments: [true, false])
    func v2AnonymousId(collectDeviceId: Bool) throws {
        try saveV2User()

        #expect(migrate(collectDeviceId: collectDeviceId).userId == "user-2")
        let deviceId = try #require(DeviceInfoPlugin.deviceId)
        #expect(storage.read(key: keys.anonymousId) == (collectDeviceId ? deviceId : nil))
        #expect(storage.writtenKeys.contains(keys.anonymousId) == collectDeviceId)
    }

    @Test("given data of both legacy lines, when the migration runs, then the line that ran last wins", arguments: [(1, 2, "user-2"), (2, 1, "user-1")])
    func bothLines(v1SavedAt: Int, v2SavedAt: Int, expected: String) throws {
        saveV1User(savedAt: v1SavedAt)
        try saveV2User(savedAt: v2SavedAt)

        #expect(migrate().userId == expected)
    }

    @Test("given a user of both legacy lines who opted out last in 1.x, when the migration runs, then no user moves", arguments: [(300, false), (150, true)])
    func optOutAfterBothConfigs(optOutTime: Int, moves: Bool) throws {
        saveV1User(savedAt: 100)
        try saveV2User(savedAt: 200)
        legacy.set(true, forKey: "rl_opt_status")
        legacy.set(optOutTime, forKey: "rl_opt_out_time")

        #expect(migrate().userId == (moves ? "user-2" : ""))
    }

    @Test("given an opt-out without a time, when the other line has a newer config, then only a user of another write key moves", arguments: [("key-1", ""), ("key-2", "user-1")])
    func undatedOptOut(optedOutWriteKey: String, expected: String) throws {
        saveV1User(savedAt: 200)
        try saveV2User(savedAt: 100)
        legacy.set(try PropertyListEncoder().encode(["source": ["writeKey": optedOutWriteKey]]), forKey: "rs_server_config")
        legacy.set(true, forKey: "rs_opt_status")

        #expect(migrate().userId == expected)
    }

    @Test("given a 2.x opt-out without any other 2.x data, when the migration runs, then the 1.x user does not move")
    func optOutBeforeFirstConfig() {
        saveV1User()
        legacy.set(true, forKey: "rs_opt_status")

        #expect(migrate().userId.isEmpty)
    }

    @Test("given a running instance with the device ID, when a second one without device ID collection is refused, then the saved ID stays")
    func refusedInstance() async throws {
        let deviceId = try #require(DeviceInfoPlugin.deviceId)
        let store = MockStorage()
        store.write(value: deviceId, key: keys.anonymousId)
        func start(collectDeviceId: Bool) -> Analytics {
            let configuration = MockProvider.createMockConfiguration(writeKey: "legacy-refused-key", storage: store)
            configuration.trackApplicationLifecycleEvents = false
            configuration.collectDeviceId = collectDeviceId
            return Analytics(configuration: configuration)
        }

        let running = start(collectDeviceId: true)
        #expect(start(collectDeviceId: false).isAnalyticsShutdown)
        #expect(store.read(key: keys.anonymousId) == deviceId)

        running.shutdown()
        let restarted = start(collectDeviceId: false)
        #expect(restarted.anonymousId != nil)
        #expect(restarted.anonymousId != deviceId)
        #expect(store.read(key: keys.anonymousId) == restarted.anonymousId)
        restarted.shutdown()
        await restarted.storeClosed.wait()
    }

    @Test("given a version before 1.7, when the migration runs, then the app version moves from its old key")
    func appVersionBeforeV17() {
        saveV1User()
        legacy.removeObject(forKey: "rl_application_version_key")
        legacy.removeObject(forKey: "rl_application_build_key")
        legacy.set("1.0", forKey: "rl_application_info_key")

        _ = migrate()
        #expect(storage.read(key: keys.appVersion) == "1.0")
    }

    @Test("given a moved user, when the store is cleared later, then the user does not come back for any write key", arguments: [true, false])
    func clearedStore(hasLegacyWriteKey: Bool) {
        saveV1User()
        if !hasLegacyWriteKey { legacy.removeObject(forKey: "rl_server_config") }
        #expect(migrate().userId == "user-1")

        storage.removeAll()
        #expect(migrate().userId.isEmpty)
        #expect(migrate(writeKey: "key-2").userId.isEmpty)
    }

    @Test("given a moved device ID, when a later launch turns device ID collection off, then only the anonymous ID goes")
    func deviceIdOnLaterLaunch() throws {
        try saveV2User()
        #expect(migrate().anonymousId == DeviceInfoPlugin.deviceId)

        let user = migrate(collectDeviceId: false)
        #expect(user.anonymousId != DeviceInfoPlugin.deviceId)
        #expect(user.userId == "user-2")
        #expect(user.traits["plan"] as? String == "pro")
    }

    @Test("given a moved user who logged out, when a restart follows an invalid write key, then the user does not come back")
    func restartAfterInvalidWriteKey() async {
        let writeKey = "legacy-restart-key"
        let store = MockStorage()
        UserDefaults.standard.set("anon-1", forKey: "rl_anonymous_id")
        UserDefaults.standard.set(#"{"userId":"user-1","plan":"pro"}"#, forKey: "rl_traits")
        // The write key keeps this user away from the instances of other tests.
        UserDefaults.standard.set(#"{"source":{"writeKey":"\#(writeKey)"}}"#, forKey: "rl_server_config")
        defer {
            ["rl_anonymous_id", "rl_traits", "rl_server_config", LegacyUserMigration.claimedByKey].forEach(UserDefaults.standard.removeObject)
        }
        func start() -> Analytics {
            let configuration = MockProvider.createMockConfiguration(writeKey: writeKey, storage: store)
            configuration.trackApplicationLifecycleEvents = false
            return Analytics(configuration: configuration)
        }

        let first = start()
        #expect(first.userId == "user-1")
        first.reset()
        first.handleInvalidWriteKey()
        await first.storeClosed.wait()

        let restarted = start()
        #expect(restarted.userId?.isEmpty != false)
        #expect(restarted.traits?.isEmpty != false)
        #expect(restarted.anonymousId != "anon-1")
        restarted.shutdown()
        await restarted.storeClosed.wait()
    }

    @Test("given a build that is not a whole number, when the migration runs, then the build is 0", arguments: ["1.2.3", "", "99999999999999999999"])
    func otherBuild(build: String) {
        saveV1User(build: build)

        _ = migrate()
        #expect(storage.read(key: keys.appBuild) == 0)
    }

    @Test("given an opt-out, another write key or an existing user, when the migration runs, then the legacy user does not move")
    func noMove() {
        saveV1User()
        #expect(migrate(writeKey: "key-2").userId.isEmpty)

        legacy.set(true, forKey: "rl_opt_status")
        #expect(migrate().userId.isEmpty)

        legacy.removeObject(forKey: "rl_opt_status")
        legacy.removeObject(forKey: LegacyUserMigration.claimedByKey)
        storage.write(value: "anon-new", key: keys.anonymousId)
        #expect(migrate() == UserIdentity(anonymousId: "anon-new"))
    }
}
