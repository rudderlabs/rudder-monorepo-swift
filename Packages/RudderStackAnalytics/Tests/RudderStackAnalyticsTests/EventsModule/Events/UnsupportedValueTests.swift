//
//  UnsupportedValueTests.swift
//  RudderStackAnalyticsTests
//

import Foundation
import Testing
@testable import RudderStackAnalytics

@Suite("Unsupported Value Tests")
final class UnsupportedValueTests {

    enum API: CaseIterable { case swift, objC }
    enum Call: CaseIterable { case identify, track, screen, group, customContext, integrations }

    private final class CustomObject {}

    private static let removed: [String: Any] = [
        "nan": Double.nan, "infinity": Double.infinity, "negativeInfinity": -Double.infinity,
        "floatNaN": Float.nan, "decimalNaN": NSDecimalNumber.notANumber,
        "data": Data("secret".utf8), "object": CustomObject()
    ]
    private static let converted: [String: Any] = [
        "set": Set(["a"]), "numberKeys": [1: "one"], "uuid": UUID(uuidString: "3BA8B4C9-F779-4A4A-BD09-F4987081614A")!,
        "decimal": Decimal(string: "1.25")!, "float": Float(1.5), "int8": Int8(1), "int32": Int32(3), "int64": Int64(3),
        "uint": UInt(3), "uint64Max": UInt64.max, "numberTrue": NSNumber(value: true), "numberOne": NSNumber(value: 1),
        "date": Date(timeIntervalSince1970: 0), "url": URL(string: "https://example.com")!, "null": NSNull(), "bool": false
    ]
    private static let convertedJSON = """
    {"set": ["a"], "numberKeys": {"1": "one"}, "uuid": "3BA8B4C9-F779-4A4A-BD09-F4987081614A",
     "decimal": 1.25, "float": 1.5, "int8": 1, "int32": 3, "int64": 3,
     "uint": 3, "uint64Max": 18446744073709551615, "numberTrue": true, "numberOne": 1,
     "date": "1970-01-01T00:00:00.000Z", "url": "https://example.com", "null": null, "bool": false}
    """
    private static let flat = removed.merging(converted) { value, _ in value }
    private static let input = flat.merging(["map": flat, "list": [flat, Double.nan, "last"] as [Any]]) { value, _ in value }

    private static let expectedPaths = removed.keys.flatMap { [$0, "map.\($0)", "list[0].\($0)"] } + ["list[1]"]

    private func expectedValues() throws -> [String: Any] {
        let flat = try #require(Self.convertedJSON.toDictionary)
        return flat.merging(["map": flat, "list": [flat, "last"] as [Any]]) { value, _ in value }
    }

    @Test("when a call holds values that JSON cannot hold, then only those values are removed, and the next event is kept", arguments: API.allCases, Call.allCases)
    func removesOnlyUnsupportedValues(api: API, call: Call) async throws {
        let logger = MockLogger()
        let config = MockProvider.createMockConfiguration()
        config.logger = logger
        config.trackApplicationLifecycleEvents = false
        config.sessionConfiguration.automaticSessionTracking = false
        let analytics = Analytics(configuration: config)
        let plugin = MockEventCapturePlugin()
        analytics.add(plugin: plugin)

        send(call, with: api, to: analytics)
        analytics.track(name: "next")
        let events = await plugin.waitForEvents(count: 2)
        try #require(events.count == 2)

        let payloads = try events.map { try #require($0.jsonString?.toDictionary) }
        let context = try #require(payloads[0]["context"] as? [String: Any])
        let (sent, source): (Any?, String) = switch call {
        case .identify: (context["traits"], "traits")
        case .track, .screen: (payloads[0]["properties"], "properties")
        case .group: (payloads[0]["traits"], "traits")
        case .customContext: (context["data"], "custom context")
        case .integrations: ((payloads[0]["integrations"] as? [String: Any])?["data"], "integrations")
        }
        var values = try #require(sent as? [String: Any])
        if call == .screen { values["name"] = nil }
        #expect(NSDictionary(dictionary: values) == NSDictionary(dictionary: try expectedValues()))
        #expect(values["numberTrue"] as? NSNumber === kCFBooleanTrue)
        #expect(values["numberOne"] as? NSNumber !== kCFBooleanTrue)
        #expect(payloads[1]["event"] as? String == "next")

        let prefix = [.customContext, .integrations].contains(call) ? "data." : ""
        let paths = Self.expectedPaths.map { prefix + $0 }.sorted().joined(separator: ", ")
        let warnings = logger.logs.filter { $0.message.contains("JSON cannot hold") }.map(\.message)
        #expect(warnings == ["Analytics: Removed values that JSON cannot hold from the \(source): \(paths)"])

        if call == .identify {
            #expect(NSDictionary(dictionary: try #require(analytics.traits)) == NSDictionary(dictionary: try expectedValues()))
            let stored: String? = analytics.storage.read(key: Constants.storageKeys.traits)
            #expect(NSDictionary(dictionary: try #require(stored?.toDictionary)) == NSDictionary(dictionary: try expectedValues()))
        }
        analytics.shutdown()
    }

    @Test("when a value is a finite number of any Swift type, then the event and the restored traits hold the exact number", arguments: exactNumbers)
    func keepsExactNumbers(value: Any, json: String) throws {
        let encoder = JSONEncoder()
        #expect(String(data: try encoder.encode(["v": value].codableWrapped), encoding: .utf8) == "{\"v\":\(json)}")
        let restored = try #require(["v": value].jsonString?.toDictionary)
        #expect(String(data: try encoder.encode(restored.codableWrapped), encoding: .utf8) == "{\"v\":\(json)}")
    }

    private static var exactNumbers: [(Any, String)] {
        var numbers: [(Any, String)] = [
            (Decimal(string: "19.99")!, "19.99"), (NSDecimalNumber(string: "19.99"), "19.99"),
            (Decimal(string: "9007199254740993")!, "9007199254740993"), (Decimal(string: "0.12345678901234567891")!, "0.12345678901234567891"),
            (Decimal(1), "1"), (Float(0.1), "0.1"), (Int64.min, "-9223372036854775808"), (UInt64.max, "18446744073709551615")
        ]
        #if !((os(macOS) || targetEnvironment(macCatalyst)) && arch(x86_64))
        numbers += [(Float16(2.5), "2.5"), (Float16(0.1), "0.1")]
        #endif
        #if os(macOS) && arch(x86_64)
        numbers += [(Float80(9007199254740993), "9007199254740993"), (Float80(0.5), "0.5"), (Float80(Double.greatestFiniteMagnitude), "1.7976931348623157e+308")]
        #endif
        if #available(iOS 18, macOS 15, tvOS 18, watchOS 11, *) {
            numbers += [(Int128(3), "3"), (Int128.min, "-170141183460469231731687303715884105728"), (UInt128.max, "340282366920938463463374607431768211455")]
        }
        return numbers
    }

    #if os(macOS) && arch(x86_64)
    @Test("when no JSON number type holds the exact Float80, then only that value is removed", arguments: [
        Float80.greatestFiniteMagnitude, -.greatestFiniteMagnitude, .leastNonzeroMagnitude, Float80(Double.greatestFiniteMagnitude).nextDown, .nan, .infinity
    ])
    func removesFloat80ThatJSONCannotHold(value: Float80) {
        let properties: [String: Any] = ["bad": value, "good": 1]
        #expect(properties.pathsRemovedBySanitization == ["bad"])
        #expect(TrackEvent(event: "track", properties: properties).properties?.dictionary == ["good": AnyCodable(1)])
    }
    #endif

    @Test("when the app changes a collection after the Objective-C option is built, then the event keeps the original values")
    func objCOptionKeepsOriginalValues() async throws {
        let list = NSMutableArray(array: ["original", Double.nan])
        let settings = NSMutableDictionary(dictionary: ["mode": "original"])
        let option = ObjCOptionBuilder().setCustomContext(["list": list]).setIntegrations(["Custom": settings]).build()
        let analytics = MockProvider.createMockAnalytics(trackApplicationLifecycleEvents: false)
        let plugin = MockEventCapturePlugin()
        analytics.add(plugin: plugin)

        list.add("changed")
        settings["mode"] = "changed"
        ObjCAnalytics(analytics: analytics).track("first", options: option)

        let event = try #require(await plugin.waitForEvents(TrackEvent.self).first)
        #expect(event.context?.rawDictionary["list"] as? [String] == ["original"])
        #expect(event.integrations?.rawDictionary["Custom"] as? [String: String] == ["mode": "original"])
        analytics.shutdown()
    }

    private func send(_ call: Call, with api: API, to analytics: Analytics) {
        let input = Self.input
        let objC = ObjCAnalytics(analytics: analytics)
        switch (call, api) {
        case (.identify, .swift): analytics.identify(userId: "user", traits: input)
        case (.identify, .objC): objC.identify("user", traits: input)
        case (.track, .swift): analytics.track(name: "first", properties: input)
        case (.track, .objC): objC.track("first", properties: input)
        case (.screen, .swift): analytics.screen(screenName: "first", properties: input)
        case (.screen, .objC): objC.screen("first", properties: input)
        case (.group, .swift): analytics.group(groupId: "first", traits: input)
        case (.group, .objC): objC.group("first", traits: input)
        case (.customContext, .swift): analytics.track(name: "first", options: RudderOption(customContext: ["data": input]))
        case (.customContext, .objC): objC.alias("first", options: ObjCOptionBuilder().setCustomContext(["data": input]).build())
        case (.integrations, .swift): analytics.track(name: "first", options: RudderOption(integrations: ["data": input]))
        case (.integrations, .objC): objC.track("first", options: ObjCOptionBuilder().setIntegrations(["data": input]).build())
        }
    }
}
