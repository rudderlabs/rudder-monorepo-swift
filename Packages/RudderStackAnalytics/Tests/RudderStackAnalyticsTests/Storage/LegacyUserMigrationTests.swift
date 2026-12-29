//
//  LegacyUserMigrationTests.swift
//  RudderStackAnalyticsTests
//

import Foundation
import Testing
import UIKit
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
        let vendorId = try #require(UIDevice.current.identifierForVendor?.uuidString.lowercased())
        #expect(storage.read(key: keys.anonymousId) == (collectDeviceId ? vendorId : nil))
    }

    @Test("given data of both legacy lines, when the migration runs, then the line that ran last wins", arguments: [(1, 2, "user-2"), (2, 1, "user-1")])
    func bothLines(v1SavedAt: Int, v2SavedAt: Int, expected: String) throws {
        saveV1User(savedAt: v1SavedAt)
        try saveV2User(savedAt: v2SavedAt)

        #expect(migrate().userId == expected)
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
        storage.write(value: "anon-new", key: keys.anonymousId)
        #expect(migrate() == UserIdentity(anonymousId: "anon-new"))
    }
}
