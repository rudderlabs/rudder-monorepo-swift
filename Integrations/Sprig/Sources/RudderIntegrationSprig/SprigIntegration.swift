import Foundation
import UIKit
import UserLeapKit
import RudderStackAnalytics

public class SprigIntegration: IntegrationPlugin, StandardIntegration {

    public var pluginType: PluginType = .terminal
    public var analytics: Analytics?
    public var key: String = "Sprig"

    final var sprigAdapter: SprigAdapter
    private let appSprigInstance: Any?
    // The SDK calls `track` off the main thread, and the app sets the view controller on the main thread.
    private let viewControllerLock = NSLock()
    private weak var _viewController: UIViewController?
    private var viewController: UIViewController? {
        get { viewControllerLock.lock(); defer { viewControllerLock.unlock() }; return _viewController }
        set { viewControllerLock.lock(); defer { viewControllerLock.unlock() }; _viewController = newValue }
    }
    private struct LoggingSubscription {
        let token: UUID
        let logger: Logger
    }
    private let lifecycleLock = NSLock()
    private var lifecycleToken = UUID()
    private var loggingSubscription: LoggingSubscription?
    private var loggingListenerRegistered = false

    init(sprigAdapter: SprigAdapter, appSprigInstance: Any? = nil) {
        self.sprigAdapter = sprigAdapter
        self.appSprigInstance = appSprigInstance
    }

    public convenience init() {
        self.init(sprigAdapter: DefaultSprigAdapter())
    }

    /// Creates the integration with your app's own Sprig instance; the integration never configures Sprig.
    /// - Parameter sprig: The Sprig instance that the app configured, usually `Sprig.shared`.
    public convenience init(sprig: UserLeap) {
        self.init(sprigAdapter: DefaultSprigAdapter(), appSprigInstance: sprig)
    }

    // MARK: - Public API

    /// Sets the view controller Sprig will present in-app surveys from.
    ///
    /// ## When to call
    /// Set the view controller when it becomes the active presentation context — typically from
    /// `viewDidAppear(_:)` of the topmost view controller in your app. You can clear it explicitly
    /// from `viewWillDisappear(_:)` by passing `nil`, but this is optional (see "Lifetime" below).
    ///
    /// ## Lifetime
    /// The reference is held **weakly**, so the integration will never keep your view controller
    /// alive past its natural lifetime. When the host releases its own reference, the stored
    /// reference auto-clears and subsequent `track` calls fall back to plain `Sprig.track(...)`
    /// (i.e. no survey is presented).
    ///
    /// ## Presentation safety
    /// On a `track` event:
    /// - If no view controller is set, the integration calls plain `Sprig.track(...)` on the
    ///   caller's thread.
    /// - If a view controller is set, the integration hops to the main thread (so it is safe to
    ///   call `track` from any thread), reads the view controller again, and verifies it is still
    ///   presentable — loaded, attached to a window that is not hidden, in a scene in the
    ///   foreground, and not being dismissed. It then either calls `Sprig.trackAndPresent(...)` or
    ///   falls back to plain `Sprig.track(...)`. No exception is thrown; the event is still delivered.
    ///   A window with no scene skips the foreground check, so clear the reference for it in the background.
    ///
    /// - Parameter viewController: The view controller to present surveys from, or `nil` to clear.
    public func setViewController(_ viewController: UIViewController?) {
        self.viewController = viewController
    }

    // MARK: - IntegrationPlugin

    public func getDestinationInstance() -> Any? {
        return sprigAdapter.sprigInstance
    }

    public func create(destinationConfig: [String: Any]) throws {
        guard sprigAdapter.sprigInstance == nil else { return }
        guard let environmentId = destinationConfig["environmentId"] as? String, !environmentId.isEmpty else {
            logger.error(log: "SprigIntegration: Invalid or missing environmentId. Aborting Sprig initialization.", error: nil)
            throw SprigIntegrationError.invalidEnvironmentId
        }
        if let appSprigInstance {
            sprigAdapter.sprigInstance = appSprigInstance
        } else {
            sprigAdapter.sprigInstance = sprigAdapter.provideSprigInstance()
            sprigAdapter.configure(withEnvironment: environmentId)
            logger.debug(log: "SprigIntegration: Sprig SDK initialized successfully.")
        }
        registerSprigLogging()
    }

    public func reset() {
        sprigAdapter.logout()
        logger.debug(log: "SprigIntegration: Sprig logout called.")
    }

    public func teardown() {
        lifecycleLock.lock()
        lifecycleToken = UUID()
        loggingSubscription = nil
        lifecycleLock.unlock()
        if loggingListenerRegistered {
            sprigAdapter.unregisterLoggingListener()
            loggingListenerRegistered = false
        }
        viewController = nil
        sprigAdapter.sprigInstance = nil
        logger.debug(log: "SprigIntegration: teardown completed.")
    }

    // MARK: - EventPlugin

    public func identify(payload: IdentifyEvent) {
        guard let userId = payload.userId, !userId.isEmpty else {
            logger.error(log: "SprigIntegration: UserId is not set. Dropping identify event.", error: nil)
            return
        }
        sprigAdapter.setUserIdentifier(userId)

        if let traits = payload.context?["traits"] as? AnyCodable,
           let traitsDictionary = traits.value as? [String: Any] {
            SprigUtils.setSprigAttributes(traitsDictionary, adapter: sprigAdapter, logger: logger)
        }

        logger.debug(log: "SprigIntegration: Identify event processed for userId: \(userId)")
    }

    public func track(payload: TrackEvent) {
        let eventName = payload.event
        let properties = payload.properties?.dictionary?.rawDictionary

        guard let pendingViewController = self.viewController else {
            sprigAdapter.track(eventName: eventName, properties: properties)
            logger.debug(log: "SprigIntegration: track called for event '\(eventName)'")
            return
        }

        let expectedLifecycleToken = currentLifecycleToken()
        let trackLogger = logger
        SprigUtils.runOnMain { [weak self] in
            // The block holds the view controller, so its last release happens here, on the main thread, as UIKit needs.
            _ = pendingViewController
            guard let self = self, self.currentLifecycleToken() == expectedLifecycleToken else { return }
            // The app can clear the view controller, or leave the foreground, before this block runs.
            if let viewController = self.viewController, SprigUtils.isPresentable(viewController) {
                self.sprigAdapter.trackAndPresent(eventName: eventName, properties: properties, from: viewController)
                trackLogger.debug(log: "SprigIntegration: trackAndPresent called for event '\(eventName)'")
            } else {
                self.sprigAdapter.track(eventName: eventName, properties: properties)
                trackLogger.debug(log: "SprigIntegration: track called for event '\(eventName)'")
            }
        }
    }

    // MARK: - Helpers

    private func currentLifecycleToken() -> UUID {
        lifecycleLock.lock()
        defer { lifecycleLock.unlock() }
        return lifecycleToken
    }

    /// Forwards Sprig SDK log messages to the Rudder logger.
    ///
    /// Sprig iOS emits log output via `.loggingEvent` lifecycle callbacks but — unlike Sprig
    /// Android — does not expose a severity with each message, so every message is forwarded
    /// at `verbose`. Sprig output therefore only surfaces when the Rudder log level is set to
    /// `.verbose`. Registration is skipped entirely when the Rudder log level is `.none`.
    private func registerSprigLogging() {
        guard (analytics?.configuration.logLevel ?? LogLevel.none) != .none else { return }

        let token = UUID()
        let subscription = LoggingSubscription(token: token, logger: logger)
        lifecycleLock.lock()
        loggingSubscription = subscription
        lifecycleLock.unlock()

        sprigAdapter.registerLoggingListener { [weak self] message in
            guard let self else { return }
            self.lifecycleLock.lock()
            let activeLogger = self.loggingSubscription?.token == token ? self.loggingSubscription?.logger : nil
            self.lifecycleLock.unlock()
            activeLogger?.verbose(log: "SprigIntegration: \(message)")
        }
        loggingListenerRegistered = true
    }

}

// MARK: - SprigIntegrationError

enum SprigIntegrationError: LocalizedError {
    case invalidEnvironmentId

    var errorDescription: String? {
        switch self {
        case .invalidEnvironmentId:
            "The destination config has no environmentId"
        }
    }
}
