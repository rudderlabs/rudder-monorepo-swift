//
//  AnalyticsLoopbackIntegrationTests.swift
//  RudderStackAnalyticsTests
//

#if !os(watchOS)
import CFNetwork
import Foundation
import Network
import Testing
@testable import RudderStackAnalytics

@Suite("Analytics loopback HTTP integration")
struct AnalyticsLoopbackIntegrationTests {
    @Test("Flush uploads the persisted events in one gzip batch")
    func flush() async throws {
        try await withAnalytics(firstStatus: 200, gzip: true) { analytics, server in
            analytics.track(name: "Opened", properties: ["screen": "Home"])
            analytics.track(name: "Closed")
            try await flushAndWait(analytics, server, lastEvent: "Closed", expectedUploads: 1)

            let request = try #require(server.uploads.first)
            #expect(request.header("Content-Encoding") == "gzip")
            #expect(request.body.starts(with: [0x1f, 0x8b]))
            let batch = try decode(request.body.gunzipped())
            #expect(batch.map(\.event) == ["Opened", "Closed"])
            #expect(batch.first?.properties?["screen"] == "Home")
            #expect(batch.allSatisfy { $0.type == "track" && $0.anonymousId == analytics.anonymousId })
            #expect(request.header("AnonymousId") == analytics.anonymousId)
            #expect(Set(batch.map(\.messageId)).count == 2)
        }
    }

    @Test("A transient response retries the same batch after backoff", arguments: [503, 429])
    func retry(status: Int) async throws {
        try await withAnalytics(firstStatus: status) { analytics, server in
            analytics.track(name: "Retried")
            try await flushAndWait(analytics, server, lastEvent: "Retried", expectedUploads: 2)

            let first = server.uploads[0]
            let retry = server.uploads[1]
            let minimumDelay = Double(ExponentialBackoffConstants.minDelayInMillis) / 1_000
            #expect(retry.receivedAt - first.receivedAt >= minimumDelay)
            #expect(first.header("Rsa-Retry-Attempt") == nil)
            #expect(retry.header("Rsa-Retry-Attempt") == "1")
            #expect(retry.header("Rsa-Retry-Reason") == "server-\(status)")
            let elapsed = try #require(retry.header("Rsa-Since-Last-Attempt").flatMap(Int.init))
            #expect(elapsed >= ExponentialBackoffConstants.minDelayInMillis)
            let original = try decode(first.body)
            #expect(original.map(\.event) == ["Retried"])
            #expect(try decode(retry.body) == original)
            #expect(analytics.storage.read(key: Constants.storageKeys.retryMetadata) as String? == nil)
        }
    }

    @Test("A 400 drops the rejected batch and the next flush sends only the new event")
    func reject() async throws {
        try await withAnalytics(firstStatus: 400) { analytics, server in
            analytics.track(name: "Rejected")
            try await flushAndWait(analytics, server, lastEvent: "Rejected", expectedUploads: 1)
            analytics.track(name: "Accepted")
            try await flushAndWait(analytics, server, lastEvent: "Accepted", expectedUploads: 2)

            #expect(try decode(server.uploads[0].body).map(\.event) == ["Rejected"])
            #expect(try decode(server.uploads[1].body).map(\.event) == ["Accepted"])
            #expect(server.uploads[1].header("Rsa-Retry-Attempt") == nil)
        }
    }

    private func withAnalytics(
        firstStatus: Int, gzip: Bool = false,
        run: (Analytics, LoopbackServer) async throws -> Void
    ) async throws {
        let server = try LoopbackServer(firstStatus: firstStatus)
        defer { server.stop() }
        let url = try await server.start()
        let key = UUID().uuidString
        let config = Configuration(
            writeKey: key, dataPlaneUrl: url, controlPlaneUrl: url, gzipEnabled: gzip,
            flushPolicies: [], trackApplicationLifecycleEvents: false,
            sessionConfiguration: SessionConfiguration(automaticSessionTracking: false)
        )
        let analytics = Analytics(configuration: config)
        do {
            try #require(await waitUntil(timeout: 5) {
                analytics.sourceConfigState.value.source.sourceId == MockProvider.mockSourceConfig.source.sourceId
            })
            try await run(analytics, server)
            let requests = server.requests
            let get = try #require(requests.first)
            #expect(get.method == "GET")
            #expect(get.url.path == "/sourceConfig")
            let query = URLComponents(url: get.url, resolvingAgainstBaseURL: false)?.queryItems
            #expect(query?.first { $0.name == "writeKey" }?.value == key)
            for request in requests {
                #expect(request.header("Authorization") == "Basic " + Data("\(key):".utf8).base64EncodedString())
                #expect(request.header("Content-Type") == "application/json")
            }
            #expect(requests.dropFirst().allSatisfy { $0.method == "POST" && $0.url.path == "/v1/batch" })
        } catch {
            await cleanUp(analytics)
            throw error
        }
        await cleanUp(analytics)
    }

    private func cleanUp(_ analytics: Analytics) async {
        analytics.shutdown()
        guard await waitUntil(timeout: 5, condition: { analytics.storeClosed.isComplete }) else {
            Issue.record("Analytics did not close its store after shutdown")
            return
        }
        await analytics.storage.removeAll()
    }

    private func flushAndWait(_ analytics: Analytics, _ server: LoopbackServer, lastEvent: String, expectedUploads: Int) async throws {
        // Storage.read() only returns closed batches. Wait for the writer to persist the last event before flushing.
        let directory = FileManager.eventStorageURL.appendingPathComponent(analytics.configuration.writeKey)
        func files() -> [URL]? {
            try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        }
        let before = server.uploads.count
        try #require(await waitUntil(timeout: 5) {
            guard let file = files()?.first, let contents = try? String(contentsOf: file, encoding: .utf8) else { return false }
            return contents.contains(lastEvent)
        })
        #expect(server.uploads.count == before)
        analytics.flush()
        // The first backoff includes up to three seconds of jitter on top of the three-second minimum.
        try #require(await waitUntil(timeout: 10) {
            server.uploads.count > before && files()?.isEmpty == true
        })
        try #require(server.uploads.count == expectedUploads)
    }

    private struct Track: Decodable, Equatable {
        let type: String
        let event: String
        let messageId: String
        let anonymousId: String
        let properties: [String: String]?
    }

    private func decode(_ data: Data) throws -> [Track] {
        struct Payload: Decodable {
            let sentAt: String
            let batch: [Track]
        }
        let payload = try JSONDecoder().decode(Payload.self, from: data)
        #expect(Date.date(from: payload.sentAt) != nil)
        #expect(payload.batch.allSatisfy { !$0.messageId.isEmpty })
        return payload.batch
    }
}

/// One Content-Length request per connection. CFNetwork handles headers split across TCP reads.
private final class LoopbackServer {
    struct Request {
        let receivedAt = ProcessInfo.processInfo.systemUptime
        let message: CFHTTPMessage
        let method: String
        let url: URL

        var body: Data {
            CFHTTPMessageCopyBody(message)?.takeRetainedValue() as Data? ?? Data()
        }

        func header(_ name: String) -> String? {
            CFHTTPMessageCopyHeaderFieldValue(message, name as CFString)?.takeRetainedValue() as String?
        }
    }

    private let listener: NWListener
    private let queue = DispatchQueue(label: "AnalyticsLoopback")
    private let sourceConfig: Data
    private let firstStatus: Int
    private var connections: [NWConnection] = []
    private var received: [Request] = []

    var requests: [Request] { queue.sync { received } }
    var uploads: [Request] { requests.filter { $0.method == "POST" } }

    init(firstStatus: Int) throws {
        self.firstStatus = firstStatus
        sourceConfig = try JSONEncoder().encode(MockProvider.mockSourceConfig)
        let parameters = NWParameters.tcp
        parameters.requiredInterfaceType = .loopback
        listener = try NWListener(using: parameters, on: .any)
    }

    func start() async throws -> String {
        listener.newConnectionHandler = { [weak self] connection in
            guard let self else { return connection.cancel() }
            connections.append(connection)
            connection.start(queue: queue)
            receive(connection, message: CFHTTPMessageCreateEmpty(nil, true).takeRetainedValue())
        }
        listener.start(queue: queue)
        try #require(await waitUntil(timeout: 5) { listener.state == .ready })
        let port = try #require(listener.port)
        return "http://127.0.0.1:\(port.rawValue)"
    }

    func stop() {
        queue.sync {
            listener.cancel()
            connections.forEach { $0.cancel() }
        }
    }

    private func receive(_ connection: NWConnection, message: CFHTTPMessage) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { [weak self] data, _, _, error in
            guard let self, error == nil, let data, !data.isEmpty,
                  CFHTTPMessageAppendBytes(message, Array(data), data.count) else {
                return connection.cancel()
            }
            guard CFHTTPMessageIsHeaderComplete(message),
                  let method = CFHTTPMessageCopyRequestMethod(message)?.takeRetainedValue() as String?,
                  let url = CFHTTPMessageCopyRequestURL(message)?.takeRetainedValue() as URL? else {
                return receive(connection, message: message)
            }
            let request = Request(message: message, method: method, url: url)
            let length = request.header("Content-Length").flatMap(Int.init) ?? 0
            guard request.body.count >= length else { return receive(connection, message: message) }
            respond(to: request, on: connection)
        }
    }

    private func respond(to request: Request, on connection: NWConnection) {
        let isFirstUpload = request.method == "POST" && !received.contains { $0.method == "POST" }
        received.append(request)
        let status = isFirstUpload ? firstStatus : 200
        let body = request.method == "GET" ? sourceConfig : Data("{}".utf8)
        let headers = "HTTP/1.1 \(status) \r\n" +
            "Content-Type: application/json\r\nContent-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        connection.send(content: Data(headers.utf8) + body, completion: .contentProcessed { _ in connection.cancel() })
    }
}
#endif
