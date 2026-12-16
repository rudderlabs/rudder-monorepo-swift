//
//  HttpNetworkCancelTests.swift
//  RudderStackAnalyticsTests
//

import Foundation
import Network
import Testing
@testable import RudderStackAnalytics

#if !os(watchOS) // A local TCP listener needs the Network framework's listener support.
@Suite("HttpNetwork Cancel Tests")
struct HttpNetworkCancelTests {

    @Test("given a request that a task cancel ends, when the server already sent a 2xx status, then the result is a success, and with no response it is a failure",
          arguments: [(sendsStatus: true, succeeds: true), (sendsStatus: false, succeeds: false)])
    func testCancelKeepsAStatusThatArrived(sendsStatus: Bool, succeeds: Bool) async throws {
        // A status and one byte of a two-byte body, as when the cancel arrives during the body read.
        let server = try LocalHTTPServer(response: sendsStatus ? "HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nO" : nil)
        defer { server.stop() }
        var request = URLRequest(url: server.url)
        request.httpMethod = "POST"
        request.httpBody = Data("{}".utf8)

        let upload = Task {
            await HttpNetwork.perform(request: request, logger: MockConstant.noOpLogger, session: URLSession(configuration: .ephemeral))
        }
        #expect(await waitUntil(timeout: 5) { server.hasReceivedRequest })
        try await Task.sleep(nanoseconds: 1_000_000_000)
        upload.cancel()
        let result = await upload.value

        #expect(((try? result.get()) != nil) == succeeds)
    }
}

/// Answers each request with a fixed response, or with nothing, and keeps the connection open.
private final class LocalHTTPServer {
    private let listener: NWListener
    private let state: State
    let url: URL

    var hasReceivedRequest: Bool {
        state.hasReceivedRequest
    }

    init(response: String?) throws {
        let listener = try NWListener(using: .tcp, on: .any)
        let state = State()
        let queue = DispatchQueue(label: "LocalHTTPServer")
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.newConnectionHandler = { connection in
            state.keep(connection)
            connection.start(queue: queue)
            connection.receive(minimumIncompleteLength: 1, maximumLength: 65_536) { _, _, _, _ in
                if let response {
                    connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in })
                }
                state.markReceived()
            }
        }
        listener.start(queue: queue)
        _ = ready.wait(timeout: .now() + 5)
        guard let port = listener.port?.rawValue, let url = URL(string: "http://127.0.0.1:\(port)/v1/batch") else {
            listener.cancel()
            throw URLError(.cannotConnectToHost)
        }
        self.listener = listener
        self.state = state
        self.url = url
    }

    func stop() {
        listener.cancel()
        state.cancelConnections()
    }

    private final class State {
        private let lock = NSLock()
        private var connections: [NWConnection] = []
        private var receivedRequest = false

        var hasReceivedRequest: Bool {
            lock.withLock { receivedRequest }
        }

        func keep(_ connection: NWConnection) {
            lock.withLock { connections.append(connection) }
        }

        func markReceived() {
            lock.withLock { receivedRequest = true }
        }

        func cancelConnections() {
            lock.withLock { connections }.forEach { $0.cancel() }
        }
    }
}
#endif
