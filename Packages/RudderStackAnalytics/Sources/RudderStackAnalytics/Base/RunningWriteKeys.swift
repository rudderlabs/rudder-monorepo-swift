//
//  RunningWriteKeys.swift
//  RudderStackAnalytics
//

import Foundation

// MARK: - RunningWriteKeys
/**
 The write keys that a running instance in this process holds.

 Two instances for one write key share one store, and break each other's uploads.
 So one write key has at most one running instance, and at most one instance uses the store.
 The map holds weak references, so it does not keep an instance in memory.
 */
@_spi(RudderStackWrapper)
public enum RunningWriteKeys {

    // For each write key: the instance that uses the store, then the instances that wait for it, in order.
    @Synchronized private static var instances: [String: [Holder]] = [:]

    /**
     Returns the instance for `writeKey` after its init completes, or `nil`. A wrapper SDK uses it to share a native instance.
     */
    public static func find(_ writeKey: String) -> Analytics? {
        guard let holder = instances[writeKey]?.last, holder.started, let analytics = holder.analytics, !analytics.isShutdownRequested else { return nil }
        return analytics
    }

    /**
     Lets `find` return `analytics`, and lets `analytics` start after a wait. The instance calls it at the end of its init.
     */
    static func markStarted(_ analytics: Analytics) {
        let writeKey = analytics.configuration.writeKey
        var next: Analytics?
        $instances.modify { instances in
            guard var holders = instances[writeKey] else { return }
            if let index = holders.firstIndex(where: { $0.analytics === analytics }) {
                holders[index].started = true
            }
            next = takeNextToStart(&holders)
            instances[writeKey] = holders
        }
        next?.onWriteKeyReleased()
    }

    /**
     Records `analytics` for its write key, and returns when `analytics` may use the store.
     */
    static func claim(_ analytics: Analytics) -> Claim {
        let writeKey = analytics.configuration.writeKey
        var next: Analytics?
        var claim = Claim.refused
        $instances.modify { instances in
            var holders = instances[writeKey] ?? []
            next = takeNextToStart(&holders)
            if let last = holders.last?.analytics, !last.isShutdownRequested {
                claim = .refused
            } else if holders.isEmpty {
                claim = .now
                holders.append(Holder(analytics: analytics, usesStore: true))
            } else {
                claim = .afterRelease
                holders.append(Holder(analytics: analytics, usesStore: false))
            }
            instances[writeKey] = holders.isEmpty ? nil : holders
        }
        next?.onWriteKeyReleased()
        return claim
    }

    /**
     Frees the write key of `analytics` after `analytics` stops using its store, and lets the next waiting instance start.
     */
    static func release(_ analytics: Analytics) {
        let writeKey = analytics.configuration.writeKey
        var next: Analytics?
        $instances.modify { instances in
            guard var holders = instances[writeKey] else { return }
            holders.removeAll { $0.analytics === analytics }
            next = takeNextToStart(&holders)
            instances[writeKey] = holders.isEmpty ? nil : holders
        }
        next?.onWriteKeyReleased()
    }

    // Returns the first instance when it waited for the store and its init completed; the caller starts it outside the lock.
    private static func takeNextToStart(_ holders: inout [Holder]) -> Analytics? {
        holders.removeAll { $0.analytics == nil }
        guard let first = holders.first, !first.usesStore, first.started else { return nil }
        holders[0].usesStore = true
        return first.analytics
    }

    /**
     When a new instance may use the store of its write key.
     */
    enum Claim {
        /** No other instance uses the store. */
        case now

        /** An instance that shut down still uses the store. */
        case afterRelease

        /** A running instance holds the write key. */
        case refused
    }
}

private struct Holder {
    weak var analytics: Analytics?
    var usesStore: Bool
    var started = false
}
