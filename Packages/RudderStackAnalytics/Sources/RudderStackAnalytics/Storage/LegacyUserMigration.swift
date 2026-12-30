//
//  LegacyUserMigration.swift
//  RudderStackAnalytics
//

import Foundation

// MARK: - LegacyUserMigration
/// Copies the user of the legacy SDK (`rudder-sdk-ios`) to the store of the write key that the legacy SDK used, once for each app.
enum LegacyUserMigration {

    static let claimedByKey = "rudder_user_claimed_by"

    private static let lock = NSLock()

    static func run(_ configuration: Configuration, storage: KeyValueStorage, defaults: UserDefaults = .standard) {
        // Two instances with different write keys must not both get the user.
        lock.lock()
        defer { lock.unlock() }

        if let user = LegacyUser.unclaimed(in: defaults), user.writeKey == nil || user.writeKey == configuration.writeKey {
            if anonymousId(in: storage) == nil {
                copy(user, to: storage, configuration: configuration)
            }
            // Written last and outside the new store, so a stop midway runs this again, and a store cleanup does not.
            defaults.set(configuration.writeKey, forKey: claimedByKey)
        }
        // The 2.x line used the device ID as the anonymous ID. The SDK then creates a new anonymous ID.
        if !configuration.collectDeviceId, let anonymousId = anonymousId(in: storage), anonymousId == DeviceInfoPlugin.deviceId {
            storage.remove(key: Constants.storageKeys.anonymousId)
        }
    }

    private static func anonymousId(in storage: KeyValueStorage) -> String? {
        storage.read(key: Constants.storageKeys.anonymousId)
    }

    private static func copy(_ user: LegacyUser, to storage: KeyValueStorage, configuration: Configuration) {
        guard !user.optedOut else {
            configuration.logger.info(log: "LegacyUserMigration: The user of the legacy SDK opted out, so the user does not move.")
            return
        }
        if let userId = user.userId {
            storage.write(value: userId, key: Constants.storageKeys.userId)
        }
        if !user.traits.isEmpty, let traits = user.traits.jsonString {
            storage.write(value: traits, key: Constants.storageKeys.traits)
        }
        if let appVersion = user.appVersion {
            storage.write(value: appVersion, key: Constants.storageKeys.appVersion)
            // This SDK also reads a build that is not a whole number as 0.
            storage.write(value: user.appBuild.flatMap { Int($0) } ?? 0, key: Constants.storageKeys.appBuild)
        }
        // Last, because an anonymous ID marks the store as used.
        if let anonymousId = user.anonymousId, configuration.collectDeviceId || anonymousId != DeviceInfoPlugin.deviceId {
            storage.write(value: anonymousId, key: Constants.storageKeys.anonymousId)
        }
        configuration.logger.info(log: "LegacyUserMigration: The user of the legacy SDK moved to this SDK.")
    }
}

// MARK: - LegacyUser

private struct LegacyUser {
    var anonymousId: String?
    var userId: String?
    var traits: [String: Any]
    var appVersion: String?
    var appBuild: String?
    var optedOut: Bool
    var writeKey: String?
    var savedAt: Int
    var hasUndatedOptOut: Bool

    /// An app can hold the data of both legacy lines, when it moved from one to the other.
    static func unclaimed(in defaults: UserDefaults) -> LegacyUser? {
        guard defaults.object(forKey: LegacyUserMigration.claimedByKey) == nil else { return nil }
        let users = [fromV1(defaults), fromV2(defaults)].compactMap { $0 }
        guard let newest = users.max(by: { $0.savedAt < $1.savedAt }) else { return nil }
        // An opt-out without a time can be newer than the newest user.
        return users.first { $0.hasUndatedOptOut && $0.canShareWriteKey(with: newest) } ?? newest
    }

    private func canShareWriteKey(with other: LegacyUser) -> Bool {
        writeKey == nil || other.writeKey == nil || writeKey == other.writeKey
    }

    /// The 1.x line kept each value in the user defaults and in a plist, and read the plist only for a missing value.
    private static func fromV1(_ defaults: UserDefaults) -> LegacyUser? {
        #if os(tvOS)
        let directory = FileManager.SearchPathDirectory.cachesDirectory
        #else
        let directory = FileManager.SearchPathDirectory.libraryDirectory
        #endif
        let plist = FileManager.default.urls(for: directory, in: .userDomainMask).first
            .flatMap { NSDictionary(contentsOf: $0.appendingPathComponent("rsDefaultsPersistence.plist")) }
        let read = { (key: String) in defaults.object(forKey: key) ?? plist?[key] }

        guard let anonymousId = read("rl_anonymous_id") as? String else { return nil }
        var traits = (read("rl_traits") as? String)?.toDictionary ?? [:]
        traits["anonymousId"] = nil
        let userId = traits.removeValue(forKey: "userId") as? String
        // `alias` stored the user ID as `id` too. Any other `id` is a trait of the app.
        if let userId, traits["id"] as? String == userId {
            traits["id"] = nil
        }
        let optedOut = read("rl_opt_status") as? Bool ?? false
        let source = (read("rl_server_config") as? String)?.toDictionary?["source"] as? [String: Any]

        return LegacyUser(
            anonymousId: anonymousId,
            userId: userId,
            traits: traits,
            // Versions before 1.7 stored the app version in the second key.
            appVersion: (read("rl_application_version_key") ?? read("rl_application_info_key")) as? String,
            appBuild: read("rl_application_build_key") as? String,
            optedOut: optedOut,
            writeKey: source?["writeKey"] as? String,
            // An opt-out can be newer than the last source config, for example when the device is offline.
            savedAt: ["rl_server_last_updated", "rl_opt_in_time", "rl_opt_out_time"].compactMap { read($0) as? Int }.max() ?? 0,
            hasUndatedOptOut: optedOut && read("rl_opt_out_time") == nil
        )
    }

    /// The 2.x line used the device ID as the anonymous ID, and did not store it.
    private static func fromV2(_ defaults: UserDefaults) -> LegacyUser? {
        let markers = ["rs_application_version_key", "rs_server_last_updated", "rs_user_id", "rs_opt_status"]
        guard markers.contains(where: { defaults.object(forKey: $0) != nil }) else { return nil }
        let traits = defaults.data(forKey: "rs_traits").flatMap {
            try? NSKeyedUnarchiver.unarchivedObject(ofClasses: archivedTraitClasses, from: $0) as? [String: Any]
        }
        let optedOut = defaults.bool(forKey: "rs_opt_status")
        let config = defaults.data(forKey: "rs_server_config").flatMap {
            try? PropertyListSerialization.propertyList(from: $0, format: nil) as? [String: Any]
        }

        return LegacyUser(
            anonymousId: DeviceInfoPlugin.deviceId,
            userId: defaults.string(forKey: "rs_user_id"),
            traits: traits ?? [:],
            appVersion: defaults.string(forKey: "rs_application_version_key"),
            appBuild: defaults.string(forKey: "rs_application_build_key"),
            optedOut: optedOut,
            writeKey: (config?["source"] as? [String: Any])?["writeKey"] as? String,
            savedAt: defaults.integer(forKey: "rs_server_last_updated"),
            // The 2.x line never stored the time of an opt-out.
            hasUndatedOptOut: optedOut
        )
    }

    private static let archivedTraitClasses: [AnyClass] = [
        NSDictionary.self, NSArray.self, NSSet.self, NSString.self, NSNumber.self, NSNull.self, NSDate.self, NSURL.self, NSUUID.self
    ]
}
