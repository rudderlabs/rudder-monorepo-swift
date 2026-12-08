//
//  BrazeIntegration.swift
//  RudderIntegrationBraze
//
//  Swift integration for Braze destination
//

import Foundation
import BrazeKit
import RudderStackAnalytics

private let aliasLabel = "rudder_id"

private let installAttributed = "Install Attributed"
private let orderCompleted = "Order Completed"

/**
 * Rudder Braze Integration for RudderStack Swift SDK
 */
public class BrazeIntegration: IntegrationPlugin, StandardIntegration {

    // MARK: - Required Protocol Properties

    /**
     Plugin type for Braze integration - always terminal
     */
    public var pluginType: PluginType = .terminal

    /**
     Reference to the analytics instance
     */
    public var analytics: Analytics?

    /**
     Integration key identifier
     */
    public var key: String = "Braze"

    // MARK: - Private Properties

    private let brazeAdapter: BrazeAdapter
    private var previousIdentifyTraits: IdentifyTraits?
    private var brazeConfig: RudderBrazeConfig?

    // MARK: - Initialization

    public init() {
        self.brazeAdapter = DefaultBrazeAdapter()
    }

    /**
     Creates the integration in lite mode, with a Braze instance that the app has already initialised.

     The integration does not create Braze or set the Braze log level. The dashboard settings still need valid values.

     - Parameter braze: The Braze instance that the app initialised.
     */
    public init(braze: Braze) {
        self.brazeAdapter = DefaultBrazeAdapter(braze: braze)
    }

    /**
     * Internal initializer for unit testing.
     * Allows dependency injection of a mock BrazeAdapter.
     */
    internal init(brazeAdapter: BrazeAdapter) {
        self.brazeAdapter = brazeAdapter
    }

    // MARK: - Required Protocol Methods

    /**
     * Creates and initializes the Braze integration
     */
    public func create(destinationConfig: [String: Any]) throws {
        brazeAdapter.logger = logger
        guard let config: RudderBrazeConfig = parse(destinationConfig, logger: logger) else {
            throw BrazeIntegrationError.invalidConfig
        }
        self.brazeConfig = config
        let success = brazeAdapter.initSDK(
            appIdentifierKey: config.resolvedAppIdentifierKey(logger: logger),
            endpoint: config.customEndpoint,
            logLevel: analytics?.configuration.logLevel ?? LogLevel.none
        )

        guard success else {
            throw BrazeIntegrationError.initializationFailed
        }
        setUserAlias()
    }

    /**
     * Sets the alias Id.
     * This is mainly needed for the hybrid mode in order to link the anonymous user activity.
     */
    private func setUserAlias() {
        if let anonymousId = analytics?.anonymousId {
            brazeAdapter.addUserAlias(anonymousId, label: aliasLabel)
        }
    }

    /**
     * Updates destination configuration dynamically
     */
    public func update(destinationConfig: [String: Any]) throws {
        if let updatedConfig: RudderBrazeConfig = parse(destinationConfig, logger: logger) {
            self.brazeConfig = updatedConfig
            logger.debug(log: "Braze configuration updated")
        }
    }

    /**
     * Returns the destination instance
     * Required by IntegrationPlugin protocol
     */
    public func getDestinationInstance() -> Any? {
        return brazeAdapter.getDestinationInstance()
    }

    /**
     * Handles track events
     */
    public func track(payload: TrackEvent) {
        if brazeConfig?.isHybridMode(logger: logger) == true { return }

        // Recommended ecommerce events take precedence over the legacy path when opted in.
        // For mapped events (incl. Order Completed → ecommerce.order_placed) this returns
        // before the legacy switch; unmapped events fall through unchanged.
        if brazeConfig?.useEcommerceRecommendedEvents == true,
           let mapping = getEcommerceMapping(payload.event) {
            handleRecommendedEcommerceEvent(payload: payload, mapping: mapping)
            return
        }

        switch payload.event {
        case installAttributed:
            handleInstallAttributedEvent(payload: payload)

        case orderCompleted:
            handleOrderCompletedEvent(payload: payload)

        default:
            handleCustomEvent(payload: payload)
        }
    }

    /**
     * Handles a RudderStack ecommerce event mapped to a Braze recommended `ecommerce.*` event.
     * Builds the mapped properties (send-anyway: never throws or drops) and logs it as a
     * custom event under the Braze recommended event name.
     */
    private func handleRecommendedEcommerceEvent(payload: TrackEvent, mapping: EcommerceEventMapping) {
        let properties = payload.properties?.dictionary?.rawDictionary ?? [:]
        let eventProperties = buildEcommerceEventProperties(
            properties: properties,
            brazeEvent: mapping.brazeEvent,
            action: mapping.action,
            logger: logger
        )
        brazeAdapter.logCustomEvent(name: mapping.brazeEvent, properties: eventProperties)
    }

    /**
     * Handles Install Attributed event with attribution data
     */
    private func handleInstallAttributedEvent(payload: TrackEvent) {
        let properties = payload.properties?.dictionary?.rawDictionary ?? [:]

        if let installAttributed: InstallAttributed = parse(properties, logger: logger),
           let campaign = installAttributed.campaign {
            brazeAdapter.setUserAttribute(.attributionData(Braze.User.AttributionData(
                network: campaign.source,
                campaign: campaign.name,
                adGroup: campaign.adGroup,
                creative: campaign.adCreative
            )))
        } else {
            handleCustomEvent(payload: payload)
        }
    }

    /**
     * Handles Order Completed event with purchase tracking
     */
    private func handleOrderCompletedEvent(payload: TrackEvent) {
        let properties = payload.properties?.dictionary?.rawDictionary ?? [:]

        // Get custom (or non-standard) properties present at the root and product level
        let customProperties = filter(
            properties: properties,
            rootKeys: StandardProperties.getKeysAsList(),
            productKeys: Product.getKeysAsList()
        )

        let standardProperties = getStandardProperties(properties, logger: logger)
        let currency = standardProperties.currency

        for product in standardProperties.products where product.isNotEmpty() {
            brazeAdapter.logPurchase(
                productId: product.productId ?? "",
                currency: currency,
                price: product.price,
                quantity: product.quantity,
                properties: customProperties
            )
        }
    }

    /**
     * Handles custom event
     */
    private func handleCustomEvent(payload: TrackEvent) {
        let properties = payload.properties?.dictionary?.rawDictionary ?? [:]
        brazeAdapter.logCustomEvent(name: payload.event, properties: properties)
    }

    /**
     * Handles identify events
     */
    public func identify(payload: IdentifyEvent) {
        if brazeConfig?.isHybridMode(logger: logger) == true { return }

        let currentIdentifyTraits = toIdentifyTraits(from: payload, logger: logger)

        let deDupedTraits: IdentifyTraits
        if brazeConfig?.supportDedup == true {
            deDupedTraits = deDupe(currentTraits: currentIdentifyTraits, previousTraits: previousIdentifyTraits)
        } else {
            deDupedTraits = currentIdentifyTraits
        }

        if let userId = getExternalIdOrUserId(from: deDupedTraits) {
            brazeAdapter.changeUser(userId: userId)
        }

        brazeAdapter.setTraits(deDupedTraits: deDupedTraits)

        previousIdentifyTraits = currentIdentifyTraits
    }

    /**
     * Flushes pending events
     */
    public func flush() {
        brazeAdapter.requestImmediateDataFlush()
    }

    /**
     * Releases the adapter logger reference on plugin teardown
     */
    public func teardown() {
        brazeAdapter.logger = nil
    }
}

// MARK: - BrazeIntegrationError
enum BrazeIntegrationError: LocalizedError {
    case invalidConfig
    case initializationFailed

    var errorDescription: String? {
        switch self {
        case .invalidConfig:
            "The destination config is empty or invalid"
        case .initializationFailed:
            "The Braze SDK did not initialise"
        }
    }
}
