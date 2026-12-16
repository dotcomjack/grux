import XCTest
@testable import Grux

// Servers by web address. The server and the sign in server are stubs in
// front of URLSession; the sign in callback is a real socket on 127.0.0.1.

private final class Stub: URLProtocol {
    struct Seen {
        let method: String
        let url: URL
        let headers: [String: String]
        let body: String
        var json: [String: Any] { (try? JSONSerialization.jsonObject(with: Data(body.utf8))) as? [String: Any] ?? [:] }
        var rpc: String { json["method"] as? String ?? "" }
    }
    typealias Reply = (status: Int, headers: [String: String], body: String)

    nonisolated(unsafe) static var handler: (Seen) -> Reply = { _ in (404, [:], "") }
    nonisolated(unsafe) static var seen: [Seen] = []
    static let lock = NSLock()

    static func session() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [Stub.self]
        return MCPWebSession.make(config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}

    override func startLoading() {
        var body = request.httpBody ?? Data()
        if body.isEmpty, let stream = request.httpBodyStream {
            stream.open()
            var chunk = [UInt8](repeating: 0, count: 4096)
            while stream.hasBytesAvailable {
                let n = stream.read(&chunk, maxLength: chunk.count)
                if n <= 0 { break }
                body.append(chunk, count: n)
            }
            stream.close()
        }
        var headers: [String: String] = [:]
        for (k, v) in request.allHTTPHeaderFields ?? [:] { headers[k.lowercased()] = v }
        let seen = Seen(method: request.httpMethod ?? "GET", url: request.url!, headers: headers,
                        body: String(decoding: body, as: UTF8.self))
        Stub.lock.lock()
        Stub.seen.append(seen)
        let reply = Stub.handler(seen)
        Stub.lock.unlock()
        let response = HTTPURLResponse(url: request.url!, statusCode: reply.status,
                                       httpVersion: "HTTP/1.1", headerFields: reply.headers)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data(reply.body.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }
}

private func rpc(_ seen: Stub.Seen, _ result: String) -> Stub.Reply {
    let id = seen.json["id"] as? Int ?? 0
    return (200, ["Content-Type": "application/json"], "{\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":\(result)}")
}

private func json(_ body: String) -> Stub.Reply { (200, ["Content-Type": "application/json"], body) }

final class MCPWebTests: XCTestCase {
    private let server = URL(string: "https://mcp.example.com/mcp")!

    override func setUp() {
        Stub.seen = []
        Stub.handler = { _ in (404, [:], "") }
    }

    // MARK: Address

    func testAddressIsTidiedAndUnsafeOnesAreRefused() throws {
        XCTAssertEqual(try MCPWebAddress.normalize("  MCP.Example.com/mcp ").absoluteString, "https://mcp.example.com/mcp")
        XCTAssertEqual(try MCPWebAddress.normalize("http://127.0.0.1:9000/mcp").port, 9000)
        XCTAssertEqual(try MCPWebAddress.normalize("localhost:3000/mcp").scheme, "http")
        XCTAssertEqual(MCPRegistryStore.bareToken(" Authorization: Bearer abc "), "abc")
        for bad in ["http://mcp.example.com/mcp", "https://me:pw@example.com", "https://example.com/mcp?api_key=abc", "file:///etc/hosts", ""] {
            XCTAssertThrowsError(try MCPWebAddress.normalize(bad), bad)
        }
    }

    func testRedirectsMayNotLeaveTheOrigin() {
        XCTAssertTrue(MCPRedirectGuard.sameOrigin(server, URL(string: "https://mcp.example.com/other")))
        XCTAssertFalse(MCPRedirectGuard.sameOrigin(server, URL(string: "https://evil.example.com/mcp")))
        XCTAssertFalse(MCPRedirectGuard.sameOrigin(server, URL(string: "http://mcp.example.com/mcp")))
    }

    // MARK: Transport

    func testCurrentServerIsListedAndCalled() async throws {
        Stub.handler = { seen in
            switch seen.rpc {
            case "server/discover":
                return rpc(seen, "{\"supportedVersions\":[\"2026-07-28\"],\"capabilities\":{}}")
            case "tools/list":
                let id = seen.json["id"] as! Int
                let tools = """
                [{"name":"find","inputSchema":{"type":"object","properties":{"region":{"type":"string","x-mcp-header":"Region"}}}},
                 {"name":"broken","inputSchema":{"type":"object","properties":{"n":{"type":"object","x-mcp-header":"N"}}}}]
                """.replacingOccurrences(of: "\n", with: "")
                return (200, ["Content-Type": "text/event-stream"],
                        "event: message\r\ndata: {\"jsonrpc\":\"2.0\",\"method\":\"notifications/progress\"}\r\n\r\n"
                        + "data: {\"jsonrpc\":\"2.0\",\"id\":\(id),\"result\":{\"tools\":\(tools)}}\r\n\r\n")
            default:
                return rpc(seen, "{\"content\":[{\"type\":\"text\",\"text\":\"found\"}]}")
            }
        }
        let connection = MCPHTTPConnection(url: server, session: Stub.session(), bearer: { _ in "tok" })
        try await connection.start()
        let tools = try await connection.listTools()
        XCTAssertEqual(tools.map(\.name), ["find"], "a tool with an invalid header annotation is left out")
        let result = try await connection.callTool(name: "find", arguments: .object(["region": .string("us")]))
        XCTAssertEqual(result.flattenedText, "found")
        let call = try XCTUnwrap(Stub.seen.last)
        XCTAssertEqual(call.headers["mcp-protocol-version"], "2026-07-28")
        XCTAssertEqual(call.headers["mcp-method"], "tools/call")
        XCTAssertEqual(call.headers["mcp-name"], "find")
        XCTAssertEqual(call.headers["mcp-param-region"], "us")
        XCTAssertEqual(call.headers["authorization"], "Bearer tok")
        XCTAssertNil(call.url.query)
    }

    func testOlderServerGetsTheHandshakeAndALostSessionIsRenewed() async throws {
        var sessions = 0
        var expired = false
        Stub.handler = { seen in
            switch seen.rpc {
            case "initialize":
                sessions += 1
                var reply = rpc(seen, "{\"protocolVersion\":\"2025-06-18\",\"capabilities\":{}}")
                reply.headers["Mcp-Session-Id"] = "s\(sessions)"
                return reply
            case "notifications/initialized":
                return (202, [:], "")
            case "tools/list":
                if !expired { expired = true; return (404, [:], "") }
                return rpc(seen, "{\"tools\":[{\"name\":\"a\"}]}")
            default:
                return (400, [:], "Bad Request: no session")
            }
        }
        let connection = MCPHTTPConnection(url: server, session: Stub.session())
        try await connection.start()
        let tools = try await connection.listTools()
        XCTAssertEqual(tools.map(\.name), ["a"])
        XCTAssertEqual(sessions, 2)
        let last = try XCTUnwrap(Stub.seen.last)
        XCTAssertEqual(last.headers["mcp-session-id"], "s2")
        XCTAssertEqual(last.headers["mcp-protocol-version"], "2025-06-18")
        XCTAssertNil(last.headers["mcp-method"])
    }

    func testUnauthorizedAsksForASignIn() async {
        Stub.handler = { _ in (401, ["WWW-Authenticate": "Bearer resource_metadata=\"https://mcp.example.com/prm\""], "") }
        let connection = MCPHTTPConnection(url: server, session: Stub.session())
        do {
            try await connection.start()
            XCTFail("should have asked for a sign in")
        } catch let signIn as MCPSignInRequired {
            XCTAssertEqual(MCPOAuth.challengeValue("resource_metadata", in: signIn.challenge), "https://mcp.example.com/prm")
        } catch {
            XCTFail("\(error)")
        }
        XCTAssertEqual(Stub.seen.count, 1, "no fallback handshake after a 401")
    }

    func testAStaleTokenIsRefreshedOnce() async throws {
        Stub.handler = { seen in
            guard seen.headers["authorization"] == "Bearer new" else { return (401, [:], "") }
            return rpc(seen, "{\"supportedVersions\":[\"2026-07-28\"]}")
        }
        let connection = MCPHTTPConnection(url: server, session: Stub.session(), bearer: { force in force ? "new" : "old" })
        try await connection.start()
        XCTAssertEqual(Stub.seen.count, 2)
    }

    func testAHeaderAnnotationOutsidePropertiesDropsTheTool() {
        let schema = JSONValue.bridged(fromAny: ["type": "object", "properties": ["list": [
            "type": "array", "items": ["type": "string", "x-mcp-header": "Item"]]]])
        XCTAssertNil(MCPHTTPConnection.headerAnnotations(schema))
    }

    // MARK: Sign in

    private func signInServers(pkce: String = "[\"S256\"]", sendsIssuer: Bool = true) {
        Stub.handler = { seen in
            switch seen.url.absoluteString {
            case "https://mcp.example.com/.well-known/oauth-protected-resource/mcp":
                return json("{\"resource\":\"https://mcp.example.com/mcp\",\"authorization_servers\":[\"https://auth.example.com\"],\"scopes_supported\":[\"read\"]}")
            case "https://auth.example.com/.well-known/oauth-authorization-server":
                return json("""
                {"issuer":"https://auth.example.com","authorization_endpoint":"https://auth.example.com/authorize",
                 "token_endpoint":"https://auth.example.com/token","registration_endpoint":"https://auth.example.com/register",
                 "code_challenge_methods_supported":\(pkce),"authorization_response_iss_parameter_supported":\(sendsIssuer)}
                """)
            case "https://auth.example.com/register":
                return json("{\"client_id\":\"grux-1\"}")
            case "https://auth.example.com/token":
                return json("{\"access_token\":\"at\",\"refresh_token\":\"rt\",\"expires_in\":3600}")
            default:
                return (404, [:], "")
            }
        }
    }

    // Plays the browser: reads the sign in page address, then calls back.
    private func browser(issuer: String, strayFirst: Bool = false,
                         opened: @escaping @Sendable (URL) -> Void = { _ in },
                         strayStatus: @escaping @Sendable (Int) -> Void = { _ in }) -> @Sendable (URL) -> Void {
        { page in
            opened(page)
            let items = URLComponents(url: page, resolvingAgainstBaseURL: false)!.queryItems!
            func value(_ name: String) -> String { items.first { $0.name == name }!.value! }
            let redirect = value("redirect_uri")
            let state = value("state")
            Task.detached {
                let session = URLSession(configuration: .ephemeral)
                if strayFirst {
                    let (_, response) = try await session.data(from: URL(string: "\(redirect)?code=evil&state=wrong")!)
                    strayStatus((response as! HTTPURLResponse).statusCode)
                }
                _ = try await session.data(from: URL(string: "\(redirect)?code=good&state=\(state)&iss=\(issuer)")!)
            }
        }
    }

    func testSignInUsesPKCEAndTheResourceAndIgnoresAStrayCallback() async throws {
        signInServers()
        let page = Box<URL>()
        let stray = Box<Int>()
        let tokens = try await MCPOAuth.signIn(
            server: server, challenge: "Bearer", session: Stub.session(), timeout: 20,
            openBrowser: browser(issuer: "https://auth.example.com", strayFirst: true,
                                 opened: { page.value = $0 }, strayStatus: { stray.value = $0 }))
        XCTAssertEqual(stray.value, 404)
        XCTAssertEqual(tokens.accessToken, "at")
        XCTAssertEqual(tokens.refreshToken, "rt")
        XCTAssertEqual(tokens.resource, "https://mcp.example.com/mcp")
        XCTAssertFalse(tokens.isExpiring)

        let asked = Dictionary(uniqueKeysWithValues: URLComponents(url: try XCTUnwrap(page.value), resolvingAgainstBaseURL: false)!
            .queryItems!.map { ($0.name, $0.value ?? "") })
        XCTAssertEqual(asked["code_challenge_method"], "S256")
        XCTAssertEqual(asked["resource"], "https://mcp.example.com/mcp")
        XCTAssertEqual(asked["scope"], "read")
        XCTAssertTrue(asked["redirect_uri"]!.hasPrefix("http://127.0.0.1:"))

        let exchange = try XCTUnwrap(Stub.seen.last)
        XCTAssertTrue(exchange.body.contains("code=good"))
        XCTAssertTrue(exchange.body.contains("resource=https%3A%2F%2Fmcp.example.com%2Fmcp"))
        let verifier = try XCTUnwrap(exchange.body.split(separator: "&").first { $0.hasPrefix("code_verifier=") })
            .dropFirst("code_verifier=".count)
        XCTAssertEqual(MCPOAuth.pkceChallenge(String(verifier)), asked["code_challenge"])
    }

    func testAnAnswerFromAnotherSignInServerIsRefused() async {
        signInServers()
        do {
            _ = try await MCPOAuth.signIn(server: server, challenge: nil, session: Stub.session(), timeout: 20,
                                          openBrowser: browser(issuer: "https://evil.example.com"))
            XCTFail("wrong issuer accepted")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("wrong server"), error.localizedDescription)
        }
        XCTAssertFalse(Stub.seen.contains { $0.url.path == "/token" }, "no code is ever sent on")
    }

    func testASignInServerWithoutPKCEIsRefusedBeforeTheBrowserOpens() async {
        signInServers(pkce: "[\"plain\"]")
        do {
            _ = try await MCPOAuth.signIn(server: server, challenge: nil, session: Stub.session(),
                                          openBrowser: { _ in XCTFail("browser opened") })
            XCTFail("accepted")
        } catch {
            XCTAssertTrue(error.localizedDescription.contains("PKCE"), error.localizedDescription)
        }
    }

    func testAResourceForAnotherAddressIsRefused() {
        XCTAssertTrue(MCPOAuth.covers(resource: "https://mcp.example.com", server: server))
        XCTAssertTrue(MCPOAuth.covers(resource: "https://mcp.example.com/mcp/", server: server))
        XCTAssertFalse(MCPOAuth.covers(resource: "https://other.example.com/mcp", server: server))
        XCTAssertFalse(MCPOAuth.covers(resource: "https://mcp.example.com/mc", server: server))
    }

    func testRefreshKeepsTheOldRefreshTokenWhenNoneIsSent() async throws {
        Stub.handler = { _ in json("{\"access_token\":\"at2\"}") }
        let old = MCPTokenSet(accessToken: "at", refreshToken: "rt", tokenEndpoint: URL(string: "https://auth.example.com/token")!,
                              clientID: "grux-1", secretInHeader: false, resource: server.absoluteString)
        let fresh = try await MCPOAuth.refresh(old, session: Stub.session())
        XCTAssertEqual(fresh.accessToken, "at2")
        XCTAssertEqual(fresh.refreshToken, "rt")
        XCTAssertTrue(Stub.seen[0].body.contains("grant_type=refresh_token"))
    }

    func testPKCEMatchesThePublishedExample() {
        XCTAssertEqual(MCPOAuth.pkceChallenge("dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk"),
                       "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")
    }

    // MARK: Registry

    @MainActor
    func testARestartNeverStartsASwitchedOffServer() {
        let added = MCPRegistryStore.shared.addWeb(name: "off-\(UUID().uuidString)", url: server)
        defer { MCPRegistryStore.shared.remove(id: added.id) }
        MCPManager.shared.restartServer(id: added.id)
        XCTAssertNil(MCPManager.shared.statuses[added.id])
    }

    @MainActor
    func testAWebServerIsSavedSwitchedOffAndOlderFilesStillLoad() throws {
        let file = FileManager.default.temporaryDirectory.appendingPathComponent("mcp-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: file) }
        try Data("[{\"name\":\"Old\",\"command\":\"npx\",\"enabled\":true}]".utf8).write(to: file)
        let store = MCPRegistryStore(fileURL: file)
        XCTAssertNil(store.servers.first?.url)
        let added = store.addWeb(name: "", url: server)
        XCTAssertFalse(added.enabled)
        XCTAssertEqual(added.name, "mcp.example.com")
        store.saveNow()
        XCTAssertEqual(MCPRegistryStore(fileURL: file).servers.last?.url, server.absoluteString)
    }
}

private final class Box<T>: @unchecked Sendable { var value: T? }
