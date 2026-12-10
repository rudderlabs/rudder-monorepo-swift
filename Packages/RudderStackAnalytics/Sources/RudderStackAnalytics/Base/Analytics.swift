//
//  Analytics.swift
//  Analytics
//
//  Created by Satheesh Kannan on 14/08/24.
//

import Foundation

// MARK: - Analytics
/**
 The `Analytics` class provides functionality for tracking events, managing user information, and processing data through a chain of plugins. It allows developers to track user actions, screen views, and group-specific data while enabling modular and extensible processing using plugins.
 */
public class Analytics {
    
    /**
     The configuration object for the analytics client. It contains settings and storage mechanisms
     required for the analytics system.
     */
    private(set) public var configuration: Configuration
    
    /**
     The chain of plugins used for processing events and managing additional analytics functionality.
     */
    private var pluginChain: PluginChain?
    
    /**
     The property used to manage and observe changes to the user's identity state within the application.
     */
    private var userIdentityState: StateImpl<UserIdentity>
    
    /**
     A private asynchronous channel for queuing and processing events.
     */
    private var processEventChannel: AsyncChannel<Event>
    
    /**
     The observer responsible for monitoring application lifecycle events.
    */
    internal var lifecycleObserver: LifecycleObserver?
    
    /**
     The handler responsible for managing user sessions.
     */
    internal var sessionHandler: SessionHandler?
    
    /**
     The state container for SourceConfig management within the analytics system.
     */
    private(set) var sourceConfigState: StateImpl<SourceConfig>
    
    /**
     The state container for consent management within the analytics system.
     */
    private(set) var consentManagementState: StateImpl<ConsentManagement>
    
    /**
     The manager responsible for SourceConfig operations.
     */
    private(set) var sourceConfigProvider: SourceConfigProvider?
    
    /**
     Tracks the shutdown state of the analytics instance.
     */
    @Synchronized private(set) var isAnalyticsShutdown: Bool = false

    // True from the shutdown() call on, also while that call waits in the queue for the start.
    @Synchronized private(set) var isShutdownRequested: Bool = false

    // The calls made while the instance waits for its write key; nil once the instance starts.
    @Synchronized private var waitingCalls: [WaitingCall]?

    @Synchronized private var startingThread: Thread?

    // False while the instance waits for its write key, so the identity getters return nil, as in the Kotlin SDK.
    @Synchronized private var isIdentityLoaded: Bool = true

    // The time of the replayed call, so its event keeps the time at which the app made the call.
    private var replayedCallTime: String?
    
    /**
     The per-instance logger, built from the configuration at init time.
     */
    private(set) var logger: Logger
    
    /**
     A flag indicating whether the write key provided is invalid.
     */
    var isInvalidWriteKey: Bool = false
    
    /**
     A class which manages/controls all the integration plugins.
     */
    var integrationsController: IntegrationsController?
        
    /**
     Initializes the `Analytics` with the given configuration.
     
     When an earlier instance for the same write key still closes its store, this instance queues every call and starts after the close.

     - Parameter configuration: The configuration object containing settings and storage details.
     */
    public init(configuration: Configuration) {
        self.configuration = configuration
        self.logger = configuration.logger
        self.processEventChannel = AsyncChannel()

        self.userIdentityState = createState(initialState: UserIdentity.initializeState(configuration.storage))
        self.sourceConfigState = createState(initialState: SourceConfig.initialState())

        self.consentManagementState = createState(initialState: ConsentManagement.initialState(configuration.consentManagement))

        switch RunningWriteKeys.claim(self) {
        case .refused:
            self.isAnalyticsShutdown = true
            self.logger.error(log: "Analytics: An instance for this write key already runs in this process. This instance does not start and ignores every call. Reuse the running instance, or call shutdown() on it first.", error: nil)
            return
        case .now:
            self.start()
        case .afterRelease:
            self.waitingCalls = []
            self.isIdentityLoaded = false
            self.logger.info(log: "Analytics: An instance for this write key that shut down still closes its store. This instance queues every call and starts after the close.")
        }
        // A wrapper SDK finds the instance only after its init completes.
        RunningWriteKeys.markStarted(self)
    }

    private func start() {
        if configuration.consentManagement.enabled, !self.consentManagementState.value.active {
            self.logger.info(log: "Analytics: Consent management is enabled but no consent IDs were supplied; consent management is inactive for this session. Supply allowedConsentIds or deniedConsentIds in Configuration.")
        }
        
        self.setup()
    }
}

// MARK: - Wait For The Write Key

extension Analytics {

    /**
     Queues `call` while the instance waits for an earlier instance for its write key to close its store.
     Returns `true` when it queued `call`; the caller then returns at once.
     */
    private func queueUntilStarted(_ call: @escaping () -> Void) -> Bool {
        guard self.isWaitingForWriteKey else { return false }
        var queued = false
        self.$waitingCalls.modify { calls in
            guard calls != nil else { return }
            calls?.append(WaitingCall(run: call, time: .currentTimeStamp))
            queued = true
        }
        return queued
    }

    private var isWaitingForWriteKey: Bool {
        self.waitingCalls != nil && self.startingThread !== Thread.current
    }

    func onWriteKeyReleased() {
        logger.info(log: "Analytics: The earlier instance for this write key closed its store. This instance starts.")
        // The main thread, where an app usually creates the instance.
        DispatchQueue.main.async {
            self.startAfterWait()
        }
    }

    private func startAfterWait() {
        self.startingThread = Thread.current
        defer { self.startingThread = nil }

        // The earlier instance can change the stored identity until it closes the store, so the identity loads now.
        self.userIdentityState = createState(initialState: UserIdentity.initializeState(self.storage))
        self.isIdentityLoaded = true
        self.start()

        while let waitingCall = self.takeNextWaitingCall() {
            self.replayedCallTime = waitingCall.time
            waitingCall.run()
            self.replayedCallTime = nil
        }
    }

    // Returns the next queued call, or ends the wait when the queue is empty.
    private func takeNextWaitingCall() -> WaitingCall? {
        var next: WaitingCall?
        self.$waitingCalls.modify { calls in
            if calls?.isEmpty == false {
                next = calls?.removeFirst()
            } else {
                calls = nil
            }
        }
        return next
    }
}

private struct WaitingCall {
    let run: () -> Void
    let time: String
}

// MARK: - Session

extension Analytics {
    
    /**
     Starts a session with a given `id`, or generates one if not provided.
     
     - Parameter sessionId: An optional `UInt64` session ID. If `nil`, a new session ID is generated.
     */
    public func startSession(sessionId: UInt64? = nil) {
        guard self.isAnalyticsActive else { return }
        if queueUntilStarted({ self.startSession(sessionId: sessionId) }) { return }
        
        if let sessionId, String(sessionId).count < SessionConstants.minSessionIdLength {
            logger.error(log: "Analytics: Session ID should be at least \(SessionConstants.minSessionIdLength) characters long.", error: nil)
            return
        }
        
        let newSessionId = sessionId ?? SessionHandler.generatedSessionId
        self.sessionHandler?.startSession(id: newSessionId, type: .manual)
    }
    
    /**
     Ends the current session.
     */
    public func endSession() {
        guard self.isAnalyticsActive else { return }
        if queueUntilStarted({ self.endSession() }) { return }
        self.sessionHandler?.endSession()
    }
    
    /**
     The session ID that an event sent now would carry.
     
     A manual session always returns its ID. An automatic session returns `nil` while the app is in the background,
     unless `includeBackgroundEventsInSession` is `true` and the session has not timed out.
     
     - Returns: The `UInt64` value if an event sent now would carry a session, else `nil`.
     */
    public var sessionId: UInt64? { self.isAnalyticsActive ? self.sessionHandler?.visibleSessionId : nil }
}

// MARK: - Events

extension Analytics {
    
    /**
     Tracks a custom event with the specified name and optional properties and options.
     
     - Parameters:
        - name: The name of the event to track.
        - properties: An optional object containing event-specific properties. Defaults to `nil`.
        - options: An optional object for providing additional options. Defaults to `nil`.
     */
    public func track(name: String, properties: Properties? = nil, options: RudderOption? = nil) {
        guard self.isAnalyticsActive else { return }
        if queueUntilStarted({ self.track(name: name, properties: properties, options: options) }) { return }
        guard self.isSourceEnabled else { return }
        
        let event = TrackEvent(event: name, properties: properties, options: options, userIdentity: self.userIdentityState.value)
        self.process(event: event)
    }
    
    /**
     Tracks a screen view event with the specified name, category, and optional properties and options.
     
     - Parameters:
        - screenName: The name of the screen.
        - category: An optional category associated with the screen. Defaults to `nil`.
        - properties: An Optional properties associated with the screen view. Defaults to `nil`.
        - options: An Optional options for additional customization. Defaults to `nil`.
     */
    public func screen(screenName: String, category: String? = nil, properties: Properties? = nil, options: RudderOption? = nil) {
        guard self.isAnalyticsActive else { return }
        if queueUntilStarted({ self.screen(screenName: screenName, category: category, properties: properties, options: options) }) { return }
        guard self.isSourceEnabled else { return }
        
        let event = ScreenEvent(screenName: screenName, category: category, properties: properties, options: options, userIdentity: self.userIdentityState.value)
        self.process(event: event)
    }
    
    /**
     Tracks a group event with the specified group ID, traits, and options.
     
     - Parameters:
        - groupId: The unique identifier of the group.
        - traits: An Optional traits associated with the group. Defaults to `nil`.
        - options: An Optional options for additional customization. Defaults to `nil`.
     */
    public func group(groupId: String, traits: Traits? = nil, options: RudderOption? = nil) {
        guard self.isAnalyticsActive else { return }
        if queueUntilStarted({ self.group(groupId: groupId, traits: traits, options: options) }) { return }
        guard self.isSourceEnabled else { return }
        
        let event = GroupEvent(groupId: groupId, traits: traits, options: options, userIdentity: self.userIdentityState.value)
        self.process(event: event)
    }
    
    /**
     Identifies a user and associates traits and other metadata with their profile.
     
     - Parameters:
        - userId: A unique identifier for the user being identified.
        - traits: Custom traits or attributes associated with the user. Defaults to `nil`.
        - options: Custom options for the event, including integrations and context. Defaults to `nil`.
     */
    public func identify(userId: String? = nil, traits: Traits? = nil, options: RudderOption? = nil) {
        guard self.isAnalyticsActive else { return }
        if queueUntilStarted({ self.identify(userId: userId, traits: traits, options: options) }) { return }
        
        if let currentUserId = self.userId, !currentUserId.isEmpty,
           let newUserId = userId, !newUserId.isEmpty,
           currentUserId != newUserId {
            reset()
        }
        
        self.userIdentityState.dispatch(action: SetUserIdAndTraitsAction(userId: userId ?? "", traits: traits ?? Traits(), storage: self.storage))
        self.userIdentityState.value.storeUserIdAndTraits(self.storage)
        
        guard self.isSourceEnabled else { return }
        
        let event = IdentifyEvent(options: options, userIdentity: self.userIdentityState.value)
        self.process(event: event)
    }
    
    /**
     Alias a new user identifier with the existing user identity.
     
     - Parameters:
        - newId: The new user ID that should be associated with the previous ID.
        - previousId: The existing or previous user ID. If `nil`, the method resolves a preferred previous ID. Defaults to `nil`.
        - options: Additional options for customization, such as integrations and context. Defaults to `nil`.
     */
    public func alias(newId: String, previousId: String? = nil, options: RudderOption? = nil) {
        guard self.isAnalyticsActive else { return }
        if queueUntilStarted({ self.alias(newId: newId, previousId: previousId, options: options) }) { return }
        
        let preferedPreviousId = self.userIdentityState.value.resolvePreferredPreviousId(previousId ?? String.empty)
        self.userIdentityState.dispatch(action: SetUserIdAction(userId: newId))
        self.userIdentityState.value.storeUserId(self.storage)
        
        guard self.isSourceEnabled else { return }
        
        let event = AliasEvent(previousId: preferedPreviousId, options: options, userIdentity: self.userIdentityState.value)
        self.process(event: event)
    }
    
    /**
     Flushes all pending events by triggering the flush method on all plugins in the plugin chain.
     */
    @objc
    public func flush() {
        guard self.isAnalyticsActive else { return }
        if queueUntilStarted({ self.flush() }) { return }
        guard self.isSourceEnabled else { return }
        
        self.pluginChain?.apply { plugin in
            if let plugin = plugin as? RudderStackDataPlanePlugin {
                plugin.flush()
            }
        }
        
        self.integrationsController?.flush()
    }
    
    /**
     Resets the user identity information, using the provided options to determine which data to reset.
     
     - Parameter options: An instance of `ResetOptions` specifying which entries to reset. Defaults to resetting all entries.
     */
    public func reset(options: ResetOptions = ResetOptions()) {
        guard self.isAnalyticsActive else { return }
        if queueUntilStarted({ self.reset(options: options) }) { return }
        
        self.userIdentityState.dispatch(action: ResetUserIdentityAction(entries: options.entries))
        self.userIdentityState.value.resetUserIdentity(storage: self.storage, entries: options.entries)
        
        if options.entries.session {
            self.sessionHandler?.refreshSession()
        }

        guard self.isSourceEnabled else { return }

        self.integrationsController?.reset()
    }
}

// MARK: - Plugin Management

extension Analytics {
    
    /**
     Adds a custom plugin to the plugin chain for processing events and extending functionality.
     
     - Parameter plugin: The plugin to be added.
     */
    public func add(plugin: Plugin) {
        guard self.isAnalyticsActive else { return }
        if queueUntilStarted({ self.add(plugin: plugin) }) { return }
        
        if let integrationPlugin = plugin as? IntegrationPlugin {
            integrationsController?.add(integration: integrationPlugin)
        } else {
            pluginChain?.add(plugin: plugin)
        }
    }
    
    /**
     Removes an already added plugin from the plugin chain of processing events.
     
     - Parameter plugin: The plugin to be removed.
     */
    public func remove(plugin: Plugin) {
        guard self.isAnalyticsActive else { return }
        if queueUntilStarted({ self.remove(plugin: plugin) }) { return }
        
        if let integrationPlugin = plugin as? IntegrationPlugin {
            integrationsController?.remove(integration: integrationPlugin)
        } else {
            self.pluginChain?.remove(plugin: plugin)
        }
    }
}

// MARK: - Shutdown

extension Analytics {
    /**
     Shuts down the analytics instance, ending all operations, removing plugins, and freeing resources.
     All events recorded before shutdown are saved to disk but are processed only after the next startup.
     
     - Note: This action is irreversible, but no saved data is lost.
     */
    public func shutdown() {
        guard self.isAnalyticsActive else { return }
        self.isShutdownRequested = true
        if queueUntilStarted({ self.shutdown() }) { return }
        logger.debug(log: "Analytics: Shutting down analytics")
        self.isAnalyticsShutdown = true
        self.processEventChannel.close()
    }
    
    /**
     Cleans up resources when the event processing task completes.
     
     This method is to be called when the event processing task finishes, ensuring that all resources are properly released.
     It removes all plugins from the plugin chain and clears strong references to various components.
     If the write key is invalid, it also clears the storage.
     */
    private func shutdownHook() async {
        await self.pluginChain?.find(type: RudderStackDataPlanePlugin.self)?.stop()
        self.pluginChain?.removeAll()
        self.pluginChain = nil
        
        await self.referenceCleanup()
    
        if self.isInvalidWriteKey {
            await self.storage.removeAll()
            logger.error(log: "Analytics: Invalid write key. Storage cleared", error: nil)
        }
        
        logger.debug(log: "Analytics: Shutdown complete")
        // The write key stays held until the store is no longer in use, so a new instance for it never shares the store.
        RunningWriteKeys.release(self)
    }

    /**
     Cleans up strong references to various components to prevent memory leaks.
     */
    private func referenceCleanup() async {
        self.sessionHandler = nil
        self.lifecycleObserver = nil
        self.sourceConfigProvider?.stopPeriodicRefresh()
        self.sourceConfigProvider = nil
        self.integrationsController = nil
    }
    
    /**
     Handles the scenario when an invalid write key is detected.
     
     This method sets the `isInvalidWriteKey` flag to true and initiates the shutdown process.
     */
    func handleInvalidWriteKey() {
        self.isInvalidWriteKey = true
        self.shutdown()
    }
    
    /**
     Indicates whether the analytics instance is active.
     */
    var isAnalyticsActive: Bool {
        get {
            if isAnalyticsShutdown {
                logger.error(log: Constants.log.shutdownMessage, error: nil)
            }
            return !isAnalyticsShutdown
        }
        set {
            isAnalyticsShutdown = !newValue
        }
    }
}

// MARK: - Private Functions

extension Analytics {
    
    /**
     Sets up the analytics client by collecting configuration data and initializing the plugin chain.
     */
    private func setup() {
        self.storeAnonymousId()
        self.setupSourceConfig()
        self.startProcessingEvents()
        
        self.lifecycleObserver = LifecycleObserver() // Should be initialized before SessionHandler
        self.sourceConfigProvider.map { self.lifecycleObserver?.addObserver($0) }
        self.pluginChain = PluginChain(analytics: self)
        self.sessionHandler = SessionHandler(analytics: self)
        self.integrationsController = IntegrationsController(analytics: self)
        
        // Add default plugins
        let contextSnapshotPlugin = ContextSnapshotPlugin()
        // Registered first so its re-stamped event feeds both terminal consumers below.
        self.pluginChain?.add(plugin: SchemaGuardPlugin(snapshotPlugin: contextSnapshotPlugin))
        self.pluginChain?.add(plugin: IntegrationsManagementPlugin())
        self.pluginChain?.add(plugin: RudderStackDataPlanePlugin())
        
        // Add standard plugins
        self.pluginChain?.add(plugin: DeviceInfoPlugin())
        self.pluginChain?.add(plugin: LocaleInfoPlugin())
        self.pluginChain?.add(plugin: OSInfoPlugin())
        self.pluginChain?.add(plugin: ScreenInfoPlugin())
        self.pluginChain?.add(plugin: TimeZoneInfoPlugin())
        self.pluginChain?.add(plugin: AppInfoPlugin())
        self.pluginChain?.add(plugin: LibraryInfoPlugin())
        self.pluginChain?.add(plugin: NetworkInfoPlugin())
        self.pluginChain?.add(plugin: ConsentManagementPlugin())
        self.pluginChain?.add(plugin: SessionTrackingPlugin())
        self.pluginChain?.add(plugin: contextSnapshotPlugin)
        self.pluginChain?.add(plugin: LifecycleTrackingPlugin())
    }
    
    /**
     Starts the event processing task that handles events from the channel.
     
     This method creates a concurrent task that continuously processes events through the plugin chain.
     The task includes automatic cleanup via defer block to ensure proper resource management.
     */
    private func startProcessingEvents() {
        Task { [weak self] in
            guard let self else { return }
            
            do {
                for await event in self.processEventChannel.receive() {
                    let updatedEvent = event.updateEventData()
                    self.pluginChain?.process(event: updatedEvent)
                }
            }
            
            await self.shutdownHook()
        }
    }
    
    /**
     Sends an event to the processing channel.
     
     - Parameter event: The event to be processed.
     */
    private func process(event: Event) {
        // Captured here rather than in the plugin chain: this runs synchronously on the caller's thread, so it records the state in force when the event was created, not when it was later dequeued.
        var event = event
        if var carrier = event as? CreationStateCapturing {
            carrier.capturedReservedContext = self.capturedReservedContext()
            carrier.createdInForeground = self.lifecycleObserver?.foregroundState
            event = carrier
        }
        if let replayedCallTime, self.startingThread === Thread.current {
            event.originalTimestamp = replayedCallTime
        }

        do {
            try self.processEventChannel.send(event)
        } catch {
            logger.error(log: "Analytics: Failed to process event: \(error)", error: error)
        }
    }
    
    /**
     Persists the current `anonymousId` to the storage.
     
     This method retrieves the current value of `anonymousId` from the `userIdentityState` and stores it in the configured storage.
     */
    private func storeAnonymousId() {
        self.userIdentityState.value.storeAnonymousId(self.storage)
    }
}

// MARK: - Reserved Context

extension Analytics {

    /**
     The value the SDK currently asserts for a reserved context key, with the advice shown when a
     customer overrides it.

     The single resolution point: `process` reads it to record what the event was created under,
     and `SchemaGuardPlugin` reads it for the warning text.
     */
    func reservedContextValue(for key: SDKManagedContextKey) -> (value: Any, advice: String)? {
        switch key {
        case .consentManagement:
            let state = self.consentManagementState.value
            guard state.active else { return nil }
            return (state.contextStamp, "the SDK owns this key while consent management is enabled. Migrate to setConsent(_:).")
        default:
            return nil
        }
    }

    /**
     Every reserved value the SDK asserts at this instant, keyed for the event to carry.
     */
    func capturedReservedContext() -> [String: Any]? {
        var captured = [String: Any]()
        for key in SDKManagedContextKey.reservedKeys {
            guard let reserved = self.reservedContextValue(for: key) else { continue }
            captured[key.rawValue] = reserved.value
        }
        return captured.isEmpty ? nil : captured
    }
}

// MARK: - Source Configuration

extension Analytics {
    
    /**
     Sets up the source configuration provider and fetches the initial configuration.
     */
    private func setupSourceConfig() {
        self.sourceConfigProvider = SourceConfigProvider(analytics: self)
        
        sourceConfigProvider?.fetchCachedConfigAndNotifyObservers()
        sourceConfigProvider?.fetchConfigAtLaunchAndNotifyObservers()
    }
    
    /**
     Checks if the source is enabled.
     */
    var isSourceEnabled: Bool {
        if !self.sourceConfigState.value.source.isSourceEnabled {
            logger.error(log: "Analytics: Source is disabled. This operation is not allowed", error: nil)
            return false
        }
        return true
    }
}

// MARK: - Testing

extension Analytics {

    /**
     Sets a shorter source config refresh interval, for the E2E rig only. The minimum is one minute.

     It is not part of the public API: a caller needs `@_spi(Testing) import RudderStackAnalytics`.
     */
    @_spi(Testing)
    public func setSourceConfigRefreshIntervalForTesting(milliseconds: UInt64) {
        self.sourceConfigProvider?.setRefreshIntervalForTesting(milliseconds: milliseconds)
    }
}

// MARK: - Consent

extension Analytics {
    
    /**
     Updates the current consent state with the supplied values.
     
     The supplied lists fully replace the existing consent state — callers always
     pass the complete current state, not a delta. An empty
     `ConsentManagementOptions()` is rejected: a warning is logged and the current
     consent state is left unchanged. To record that the user refused everything,
     pass the refused categories in `deniedConsentIds`.
     
     This method has no effect while consent management is disabled in
     `Configuration`; enabling consent management is a load-time decision.
     
     - Parameter options: The consent values to apply.
     */
    
    public func setConsent(_ options: ConsentManagementOptions) {
        guard self.isAnalyticsActive else { return }
        if queueUntilStarted({ self.setConsent(options) }) { return }
        
        guard self.consentManagementState.value.active else {
            self.logger.warn(log: "Analytics: Consent management is not active; setConsent has no effect. Enable it in Configuration's consentManagement and provide at least one consent ID.")
            return
        }
        
        let allowed = ConsentManagement.normalized(options.allowedConsentIds)
        let denied = ConsentManagement.normalized(options.deniedConsentIds)
        guard !(allowed.isEmpty && denied.isEmpty) else {
            self.logger.warn(log: "Analytics: setConsent requires at least one consent ID; the call has no effect. To deny every category, pass them in deniedConsentIds.")
            return
        }
        
        // The consent already in force changes no state, so no destination would be re-evaluated to end a
        // hold opened below; it would stay open for the rest of the session.
        let current = self.consentManagementState.value
        guard allowed != current.allowedConsentIds || denied != current.deniedConsentIds else { return }
        
        // Ahead of the state change, and only once the call is accepted: re-initialization is
        // scheduled asynchronously, so a destination about to be re-evaluated has to start holding
        // before any event can arrive against the new consent, or that event would be dropped.
        self.integrationsController?.applyConsentDecisionToDestinations()
        self.consentManagementState.dispatch(action: SetConsentAction(options: options))
    }
}

// MARK: - Common Variables

extension Analytics {
    
    /**
     A computed property for accessing the `anonymousId` in the user identity state.
     
     - **Getter:**
     Retrieves the current `anonymousId` value from the `userIdentityState`.
     */
    public var anonymousId: String? {
        return self.isAnalyticsActive && self.isIdentityLoaded ? self.userIdentityState.value.anonymousId : nil
    }
    
    /**
     A computed property for accessing the `userId` in the current user identity state.
     */
    public var userId: String? {
        return self.isAnalyticsActive && self.isIdentityLoaded ? self.userIdentityState.value.userId : nil
    }
    
    /**
     A computed property for accessing the `traits` in the current user identity state.
     */
    public var traits: Traits? {
        return self.isAnalyticsActive && self.isIdentityLoaded ? self.userIdentityState.value.traits : nil
    }
    
    /**
     A computed property that provides access to the storage instance from the configuration.
     
     This property retrieves the `Storage` instance associated with the current configuration.
     
     - Returns: The `Storage` instance from `self.configuration`.
     */
    var storage: Storage { self.configuration.storage }
}

// MARK: - DeepLink Tracking

extension Analytics {
    
    /**
     Handles a deep link URL by extracting its query parameters and tracking the event.

     This method checks if analytics tracking is active. If it is, it extracts query parameters
     from the provided URL, merges them with any additional options, and sends a tracking event.

     - Parameters:
        - url: The deep link `URL` to process and track.
        - options: An optional dictionary of additional metadata to include in the tracking event.
     */
    public func open(url: URL, options: [String: Any]? = nil) {
        guard self.isAnalyticsActive else { return }

        var properties: [String: Any] = url.queryParameters
        properties["url"] = url.absoluteString

        // Add additional options
        if let options = options {
            for (key, value) in options {
                properties[key] = value
            }
        }
        
        logger.debug(log: "Analytics: Deep Link Opened: \(url.absoluteString)")
        
        // Track the event
        self.track(name: "Deep Link Opened", properties: properties)
    }
}

// MARK: - Typealiases (Public)
/**
 A dictionary representing event properties with string keys and any values
 */
public typealias Properties = [String: Any]

/**
 // A dictionary representing user traits with string keys and any values
 */
public typealias Traits = [String: Any]
