import Foundation
import Testing
@testable import bromure_ac

/// Which `Upgrade` requests reach the raw pump. Any upgrade did: an h2c
/// upgrade turned the connection into HTTP/2 the proxy pumped opaquely, so
/// every later request on it passed unseen by the per-request policy.
@Suite("MITM upgrade gate")
struct MitmUpgradeTests {
    private func head(_ lines: String...) -> String {
        (["GET /x HTTP/1.1", "Host: example.com"] + lines).joined(separator: "\r\n")
    }

    @Test("websocket and SPDY/3.1 are pumped")
    func pumped() {
        #expect(HTTPMitmConnection.pumpedUpgrade(headerBlock: head("Connection: Upgrade", "Upgrade: websocket")))
        #expect(HTTPMitmConnection.pumpedUpgrade(headerBlock: head("Connection: Upgrade", "Upgrade: WebSocket")))
        #expect(HTTPMitmConnection.pumpedUpgrade(headerBlock: head("Connection: Upgrade", "Upgrade: SPDY/3.1")))
        // A 101's own header block.
        #expect(HTTPMitmConnection.pumpedUpgrade(
            headerBlock: "HTTP/1.1 101 Switching Protocols\r\nUpgrade: websocket\r\nConnection: Upgrade"))
    }

    @Test("h2c, an unknown protocol, or Connection: Upgrade alone go on as HTTP/1.1")
    func notPumped() {
        #expect(!HTTPMitmConnection.pumpedUpgrade(headerBlock: head("Connection: Upgrade, HTTP2-Settings",
                                                                    "Upgrade: h2c", "HTTP2-Settings: AAMAAABkAAQAAP__")))
        #expect(!HTTPMitmConnection.pumpedUpgrade(headerBlock: head("Connection: Upgrade", "Upgrade: foo/1.0")))
        #expect(!HTTPMitmConnection.pumpedUpgrade(headerBlock: head("Connection: Upgrade")))
        #expect(!HTTPMitmConnection.pumpedUpgrade(headerBlock: head("X-Note: Upgrade: websocket")))
        #expect(!HTTPMitmConnection.pumpedUpgrade(headerBlock: head()))
        #expect(!HTTPMitmConnection.pumpedUpgrade(
            headerBlock: "HTTP/1.1 101 Switching Protocols\r\nUpgrade: h2c\r\nConnection: Upgrade"))
    }

    private func pumped(_ head: String, body: String = "", host: String = "api.example.com") -> Bool {
        let block = head.components(separatedBy: "\r\n\r\n")[0]
        return HTTPMitmConnection.pumpedUpgrade(headerBlock: block)
            && ProxyPolicy.isUpgradeHandshake(Data((head + "\r\n\r\n" + body).utf8), host: host)
    }

    /// The pump passes the reply on unscanned: with `Upgrade: websocket` on
    /// any request, a cloud's credential reply reached the guest as it was.
    @Test("Only a real handshake is pumped, never a credential request")
    func handshakesOnly() {
        let ws = ["Connection: Upgrade", "Upgrade: websocket"]
        func req(_ line: String, _ h: [String]) -> String { ([line, "Host: x"] + h).joined(separator: "\r\n") }
        let key = "Sec-WebSocket-Key: dGhlIHNhbXBsZSBub25jZQ=="
        #expect(pumped(req("GET /v1/realtime HTTP/1.1", ws + [key])))
        #expect(pumped(req("POST /api/v1/namespaces/d/pods/p/exec?command=sh HTTP/1.1",
                           ["Connection: Upgrade", "Upgrade: SPDY/3.1", "Content-Length: 0"])))
        #expect(!pumped(req("GET /x HTTP/1.1", ws)))
        #expect(!pumped(req("POST /x HTTP/1.1", ws + [key])))
        #expect(!pumped(req("GET /x HTTP/1.1", ws + [key, "Content-Length: 2"]), body: "hi"))
        #expect(!pumped(req("GET /x HTTP/1.1", ws + [key, "Transfer-Encoding: chunked"])))
        #expect(!pumped(req("GET /v2/registry/docker-credentials HTTP/1.1", ws + [key]), host: "api.digitalocean.com"))
        #expect(!pumped(req("GET /?Action=GetSessionToken HTTP/1.1", ["Connection: Upgrade", "Upgrade: SPDY/3.1"]),
                        host: "sts.amazonaws.com"))
        #expect(!pumped(req("GET /v2/registry/docker-credentials HTTP/1.1", ws + [key, "X-Note: caf\u{e9}"]),
                        host: "api.digitalocean.com"))
    }

    @Test("A refused upgrade's body is relayed to its length")
    func refusedBody() {
        func left(_ h: String, _ body: String) -> Int? {
            HTTPMitmConnection.bodyBytesStillToCome(after: Data("HTTP/1.1 403 Forbidden\r\n\(h)\r\n\r\n\(body)".utf8))
        }
        #expect(left("Content-Length: 500000", "abc") == 499_997)
        #expect(left("Content-Length: 3", "abc") == 0)
        #expect(left("Connection: close", "abc") == nil)
        #expect(left("Content-Length: -4", "abc") == nil)
    }

    /// The request goes upstream as it is: any h2c in it is still an offer.
    @Test("websocket offered beside h2c, twice, or with a folded line isn't pumped")
    func smuggledOffers() {
        #expect(!HTTPMitmConnection.pumpedUpgrade(headerBlock: head("Connection: Upgrade", "Upgrade: websocket, h2c")))
        #expect(!HTTPMitmConnection.pumpedUpgrade(headerBlock: head("Upgrade: foo, websocket")))
        #expect(!HTTPMitmConnection.pumpedUpgrade(headerBlock: head("Upgrade: websocket, SPDY/3.1")))
        #expect(!HTTPMitmConnection.pumpedUpgrade(headerBlock: head("Connection: Upgrade",
                                                                    "Upgrade: websocket", "Upgrade: h2c")))
        #expect(!HTTPMitmConnection.pumpedUpgrade(headerBlock: head("Connection: Upgrade",
                                                                    "Upgrade: websocket", " , h2c")))
        #expect(!HTTPMitmConnection.pumpedUpgrade(headerBlock: head("Connection: Upgrade",
                                                                    "Upgrade: websocket", "\th2c")))
        #expect(!HTTPMitmConnection.pumpedUpgrade(headerBlock: head("Upgrade: websocket", "X-A: b\nUpgrade: h2c")))
        #expect(!HTTPMitmConnection.pumpedUpgrade(headerBlock: head("Upgrade: websocket", "Upgrade\0: h2c")))
    }
}
