import FleetViewClient
import Foundation

/// The client end of the /stream doorbell: decoding the server's text frames into the shared wire
/// types, and the URL the socket goes to. The socket itself needs a server, so these tests pin the
/// codec; the round trip against a live hub is the app's job.
final class StreamClientTests: XCTestCase {

    private static func sorted() -> JSONEncoder {
        let e = JSONEncoder()
        e.outputFormatting = [.sortedKeys]
        return e
    }

    func testTheSocketGoesToWsOrWssOnStream() {
        let http = StreamClient(base: URL(string: "http://192.168.1.9:8080/")!, token: "t")
        XCTAssertEqual(http.url, URL(string: "ws://192.168.1.9:8080/stream"))
        let https = StreamClient(base: URL(string: "https://studio.tailnet.ts.net:8080/base")!, token: "t")
        XCTAssertEqual(https.url, URL(string: "wss://studio.tailnet.ts.net:8080/stream"))
    }

    func testDecodeEventReadsEveryKindTheHubSends() {
        XCTAssertEqual(StreamClient.decodeEvent(#"{"t":"hello","api":2,"machine":{"id":"m","name":"Studio","port":8080}}"#),
                       StreamEvent(t: .hello, api: 2,
                                   machine: WebSnapshot.Machine(id: "m", name: "Studio",
                                                                 host: nil, lan: nil, tailscale: nil, port: 8080)))
        XCTAssertEqual(StreamClient.decodeEvent(##"{"t":"state","etag":"\"abc\""}"##),
                       StreamEvent(t: .state, etag: "\"abc\""))
        XCTAssertEqual(StreamClient.decodeEvent(#"{"t":"conv","id":"t1"}"#), StreamEvent(t: .conv, id: "t1"))
        XCTAssertEqual(StreamClient.decodeEvent(#"{"t":"attn","attn":"needsYou","id":"t1","name":"one","pm":true,"prompt":"fix it"}"#),
                       StreamEvent(t: .attn, id: "t1", attn: .needsYou, name: "one", prompt: "fix it", pm: true))
        // The two new events: bare, exactly what StreamHub broadcasts when they change.
        XCTAssertEqual(StreamClient.decodeEvent(#"{"t":"files"}"#), StreamEvent(t: .files))
        XCTAssertEqual(StreamClient.decodeEvent(#"{"t":"pm"}"#), StreamEvent(t: .pm))
    }

    func testDecodeEventIgnoresWhatIsNotAnEvent() {
        XCTAssertNil(StreamClient.decodeEvent(#"{"t":"ping"}"#))   // unknown kind
        XCTAssertNil(StreamClient.decodeEvent(#"{"t":"conv"}"# + "x"))  // not JSON — ignored, not fatal
        XCTAssertNil(StreamClient.decodeEvent(""))
    }

    func testTheNewEventsEncodeToExactlyTheseBytes() throws {
        // StreamHub broadcasts StreamEvent(t: .files) with nothing else set; the frame on the wire.
        XCTAssertEqual(String(decoding: try Self.sorted().encode(StreamEvent(t: .files)), as: UTF8.self),
                       #"{"t":"files"}"#)
        XCTAssertEqual(String(decoding: try Self.sorted().encode(StreamEvent(t: .pm)), as: UTF8.self),
                       #"{"t":"pm"}"#)
    }

    func testSubscribeCommandEncodes() throws {
        let data = try Self.sorted().encode(StreamCommand.subscribe(["a", "b"]))
        XCTAssertEqual(String(decoding: data, as: UTF8.self), #"{"ids":["a","b"],"t":"sub"}"#)
        XCTAssertEqual(try JSONDecoder().decode(StreamCommand.self, from: data), .subscribe(["a", "b"]))
    }

    func testTermControlFrames() throws {
        let enc = Self.sorted()
        XCTAssertEqual(String(decoding: try enc.encode(TermControl.resize(cols: 80, rows: 24)), as: UTF8.self),
                       #"{"cols":80,"rows":24,"t":"resize"}"#)
        let back = try JSONDecoder().decode(TermControl.self, from: Data(#"{"t":"resize","cols":60,"rows":20}"#.utf8))
        XCTAssertEqual(back, TermControl(t: .resize, cols: 60, rows: 20))
    }
}

// MARK: - Over a real socket

import Network

/// A one-shot WebSocket server on loopback: answers the upgrade with the server's own handshake
/// (`WebSocketCodec`, what `/stream` and `/term` send) and then the given text frames at once — the
/// way `StreamHub` sends `hello` the moment the 101 is out.
final class OneShotWebSocket: @unchecked Sendable {
    private let listener: NWListener
    private let queue = DispatchQueue(label: "test.ws")

    init(frames: [String]) throws {
        listener = try NWListener(using: .tcp, on: .any)
        listener.newConnectionHandler = { [queue] conn in
            conn.start(queue: queue)
            conn.receive(minimumIncompleteLength: 1, maximumLength: 65536) { data, _, _, _ in
                let head = String(decoding: data ?? Data(), as: UTF8.self)
                let key = head.components(separatedBy: "\r\n")
                    .first { $0.lowercased().hasPrefix("sec-websocket-key:") }
                    .map { String($0.drop { $0 != ":" }.dropFirst()).trimmingCharacters(in: .whitespaces) } ?? ""
                var out = WebSocketCodec.handshakeResponse(key: key)
                for f in frames { out += WebSocketCodec.encode(.text, Data(f.utf8)) }
                conn.send(content: out, completion: .idempotent)
            }
        }
        let ready = DispatchSemaphore(value: 0)
        listener.stateUpdateHandler = { if case .ready = $0 { ready.signal() } }
        listener.start(queue: queue)
        _ = ready.wait(timeout: .now() + 5)
    }

    var base: URL { URL(string: "http://127.0.0.1:\(listener.port!.rawValue)/")! }

    func stop() { listener.cancel() }
}

extension StreamClientTests {
    /// The first frame after the 101 is `hello`, the one event that carries `api` and the Mac's
    /// addresses. `connect()` reads it to know the upgrade went through — and used to drop it, so
    /// the app never learned either from the socket. It must come out of `events` like the rest.
    func testHelloIsDeliveredNotSwallowed() throws {
        let server = try OneShotWebSocket(frames: [
            #"{"t":"hello","api":2,"machine":{"id":"m1","name":"Studio","port":8080}}"#,
            #"{"t":"state","etag":"\"e1\""}"#,
        ])
        defer { server.stop() }
        let got = try blocking { () -> [StreamEvent] in
            let client = StreamClient(base: server.base, token: nil, session: URLSession(configuration: .ephemeral))
            try await client.connect()
            // Closed after a deadline, so a missing event fails the test instead of hanging it.
            let deadline = Task { try await Task.sleep(for: .seconds(5)); await client.close() }
            var out: [StreamEvent] = []
            for await e in client.events {
                if case .stream(let ev) = e { out.append(ev) }
                if out.count == 2 { break }
            }
            deadline.cancel()
            await client.close()
            return out
        }
        XCTAssertEqual(got.map(\.t), [.hello, .state])
        XCTAssertEqual(got.first?.api, 2)
        XCTAssertEqual(got.first?.machine?.id, "m1")
    }
}
