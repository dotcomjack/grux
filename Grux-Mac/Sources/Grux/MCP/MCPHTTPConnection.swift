import Foundation

// One MCP server reached by web address (Streamable HTTP).
//
// Two protocol eras are live at once. Revision 2026-07-28 is stateless: no
// handshake, no session, every request carries its version. Revisions up to
// 2025-11-25 run `initialize` and may hand out an Mcp-Session-Id. start() asks
// the modern question first and falls back to the handshake.
//
// The deprecated 2024-11-05 HTTP+SSE transport is not spoken.

/// What MCPManager needs from a connection, whatever carries it.
protocol MCPClientConnection: Actor {
    var isReady: Bool { get }
    func start() async throws
    func shutdown() async
    func listTools() async throws -> [MCPToolDescriptor]
    func callTool(name: String, arguments: JSONValue, timeoutSeconds: TimeInterval) async throws -> MCPCallToolResult
}

extension MCPClientConnection {
    func callTool(name: String, arguments: JSONValue) async throws -> MCPCallToolResult {
        try await callTool(name: name, arguments: arguments, timeoutSeconds: MCPConnection.defaultCallTimeout)
    }
}

extension MCPConnection: MCPClientConnection {}

/// The server answered 401, or 403 for a scope Grux does not hold.
struct MCPSignInRequired: LocalizedError {
    /// The WWW-Authenticate header, which tells the sign in where to start.
    let challenge: String?
    var errorDescription: String? { "sign in needed" }
}

struct MCPWebError: LocalizedError {
    let message: String
    init(_ message: String) { self.message = message }
    var errorDescription: String? { message }
}

// MARK: - Address

enum MCPWebAddress {
    static func isLoopback(_ host: String?) -> Bool {
        guard let host = host?.lowercased() else { return false }
        return host == "localhost" || host == "127.0.0.1" || host == "::1" || host == "[::1]"
    }

    /// https anywhere, http only to this Mac: a token must never cross a
    /// network in the clear.
    static func isSafe(_ url: URL) -> Bool {
        let scheme = url.scheme?.lowercased()
        guard let host = url.host, !host.isEmpty else { return false }
        return scheme == "https" || (scheme == "http" && isLoopback(host))
    }

    /// Tidies what was pasted, then refuses what would leak a secret.
    static func normalize(_ raw: String) throws -> URL {
        var text = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if !text.isEmpty && !text.contains("://") {
            // A server on this Mac almost never has a certificate.
            let local = isLoopback(URLComponents(string: "https://" + text)?.host)
            text = (local ? "http://" : "https://") + text
        }
        guard var parts = URLComponents(string: text), let host = parts.host, !host.isEmpty else {
            throw MCPWebError("That is not a web address.")
        }
        parts.scheme = parts.scheme?.lowercased()
        parts.host = host.lowercased()
        parts.fragment = nil
        guard parts.user == nil, parts.password == nil else {
            throw MCPWebError("Leave the password out of the address. Use a token instead.")
        }
        let secretNames = ["token", "access_token", "key", "apikey", "api_key", "secret", "password"]
        if (parts.queryItems ?? []).contains(where: { secretNames.contains($0.name.lowercased()) }) {
            throw MCPWebError("Leave the key out of the address. Use a token instead.")
        }
        guard let url = parts.url, isSafe(url) else {
            throw MCPWebError("The address must start with https.")
        }
        return url
    }
}

// MARK: - HTTP session

/// Refuses any redirect that leaves the origin, so an Authorization header or
/// a token request can never be carried to a host the user did not name.
final class MCPRedirectGuard: NSObject, URLSessionTaskDelegate, Sendable {
    static func sameOrigin(_ a: URL?, _ b: URL?) -> Bool {
        guard let a, let b else { return false }
        return a.scheme?.lowercased() == b.scheme?.lowercased()
            && a.host?.lowercased() == b.host?.lowercased()
            && a.port == b.port
    }

    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(Self.sameOrigin(task.originalRequest?.url, request.url) ? request : nil)
    }
}

enum MCPWebSession {
    static let shared: URLSession = make()

    static func make(_ configuration: URLSessionConfiguration = .ephemeral) -> URLSession {
        configuration.httpCookieStorage = nil
        configuration.urlCache = nil
        return URLSession(configuration: configuration, delegate: MCPRedirectGuard(), delegateQueue: nil)
    }
}

// MARK: - Connection

actor MCPHTTPConnection: MCPClientConnection {
    static let modernVersion = "2026-07-28"
    static let legacyVersion = "2025-06-18"
    private static let maxResponseBytes = 16 * 1024 * 1024

    private enum Era { case modern, legacy }

    private let url: URL
    private let session: URLSession
    // Returns the bearer token to send, or nil. `true` asks for a fresh one.
    private let bearer: @Sendable (Bool) async -> String?

    private var era: Era = .modern
    private var sessionID: String?
    private var negotiatedVersion: String?
    private var nextID = 1
    private var ready = false
    // Tool name to (header suffix, argument path), from x-mcp-header schemas.
    private var headerParams: [String: [(header: String, path: [String])]] = [:]

    var isReady: Bool { ready }

    init(url: URL, session: URLSession = MCPWebSession.shared,
         bearer: @escaping @Sendable (Bool) async -> String? = { _ in nil }) {
        self.url = url
        self.session = session
        self.bearer = bearer
    }

    // MARK: Lifecycle

    func start() async throws {
        ready = false
        sessionID = nil
        negotiatedVersion = nil
        era = .modern
        do {
            let result = try await request("server/discover", params: [:], timeout: MCPConnection.handshakeTimeout)
            let versions = result["supportedVersions"]?.arrayValue?.compactMap(\.strictStringValue) ?? []
            guard versions.contains(Self.modernVersion) else { throw MCPWebError("older server") }
        } catch let signIn as MCPSignInRequired {
            throw signIn
        } catch let network as URLError {
            throw network
        } catch MCPConnectionError.rpcError(let code, let message) where code == -32020 || code == -32021 {
            // These two only a current server sends, so the handshake is not the answer.
            throw MCPConnectionError.rpcError(code: code, message: message)
        } catch {
            try await handshake()
        }
        ready = true
    }

    private func handshake() async throws {
        era = .legacy
        sessionID = nil
        negotiatedVersion = nil
        let params: [String: JSONValue] = [
            "protocolVersion": .string(Self.legacyVersion),
            "capabilities": .object([:]),
            "clientInfo": .object(["name": .string("Grux"), "version": .string("1.0")])
        ]
        let result = try await request("initialize", params: params, timeout: MCPConnection.handshakeTimeout)
        guard let version = result["protocolVersion"]?.strictStringValue else {
            throw MCPWebError("that address did not answer like an MCP server")
        }
        negotiatedVersion = version
        _ = try await post(MCPRequest(id: nil, method: "notifications/initialized"), toolName: nil,
                           arguments: nil, timeout: MCPConnection.handshakeTimeout)
    }

    func shutdown() async {
        ready = false
        guard let sessionID else { return }
        self.sessionID = nil
        var req = URLRequest(url: url, timeoutInterval: 5)
        req.httpMethod = "DELETE"
        req.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id")
        if let token = await bearer(false), !token.isEmpty {
            req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        }
        _ = try? await session.data(for: req)
    }

    // MARK: Tools

    func listTools() async throws -> [MCPToolDescriptor] {
        var all: [MCPToolDescriptor] = []
        var params: [String: JSONValue] = [:]
        for _ in 0..<16 {
            let result = try await resumingSession {
                try await self.request("tools/list", params: params, timeout: MCPConnection.handshakeTimeout)
            }
            let page = MCPToolDescriptor.parseList(result)
            all.append(contentsOf: page.tools)
            guard let cursor = page.nextCursor else { break }
            params = ["cursor": .string(cursor)]
        }
        guard era == .modern else { return all }
        headerParams = [:]
        return all.filter { tool in
            guard let found = Self.headerAnnotations(tool.inputSchema) else {
                NSLog("[MCP] dropped tool %@: invalid x-mcp-header", tool.name)
                return false
            }
            headerParams[tool.name] = found
            return true
        }
    }

    func callTool(name: String, arguments: JSONValue, timeoutSeconds: TimeInterval) async throws -> MCPCallToolResult {
        let result = try await resumingSession {
            try await self.request("tools/call", params: ["name": .string(name), "arguments": arguments],
                                   timeout: timeoutSeconds, toolName: name, arguments: arguments)
        }
        if result["resultType"]?.strictStringValue == "input_required" {
            throw MCPWebError("the server asked for more input, which Grux cannot give yet")
        }
        return MCPCallToolResult.parse(result)
    }

    // A legacy server that forgot the session answers 404. Start a new one once.
    private func resumingSession(_ work: () async throws -> JSONValue) async throws -> JSONValue {
        do {
            return try await work()
        } catch is SessionExpired {
            try await handshake()
            return try await work()
        }
    }

    private struct SessionExpired: LocalizedError {
        var errorDescription: String? { "the server ended the session" }
    }

    // MARK: Wire

    private func request(_ method: String, params: [String: JSONValue], timeout: TimeInterval,
                         toolName: String? = nil, arguments: JSONValue? = nil) async throws -> JSONValue {
        let id = nextID
        nextID += 1
        var params = params
        if era == .modern {
            params["_meta"] = .object([
                "io.modelcontextprotocol/protocolVersion": .string(Self.modernVersion),
                "io.modelcontextprotocol/clientCapabilities": .object([:]),
                "io.modelcontextprotocol/clientInfo": .object(["name": .string("Grux"), "version": .string("1.0")])
            ])
        }
        let reply = try await post(MCPRequest(id: id, method: method, params: .object(params)),
                                   toolName: toolName, arguments: arguments, timeout: timeout)
        guard let reply else { throw MCPWebError("the server sent no answer to \(method)") }
        if let error = reply.error { throw MCPConnectionError.rpcError(code: error.code, message: error.message) }
        guard let result = reply.result else { throw MCPConnectionError.malformedResult("\(method) returned no result") }
        return result
    }

    /// POSTs one message. Returns the matching response, or nil for a
    /// notification. Retries once with a fresh token after a 401.
    private func post(_ message: MCPRequest, toolName: String?, arguments: JSONValue?,
                      timeout: TimeInterval) async throws -> MCPIncoming? {
        let body = try JSONEncoder().encode(message)
        var forceRefresh = false
        while true {
            var req = URLRequest(url: url, timeoutInterval: timeout)
            req.httpMethod = "POST"
            req.httpBody = body
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("application/json, text/event-stream", forHTTPHeaderField: "Accept")
            switch era {
            case .modern:
                req.setValue(Self.modernVersion, forHTTPHeaderField: "MCP-Protocol-Version")
                req.setValue(message.method, forHTTPHeaderField: "Mcp-Method")
                if let toolName {
                    req.setValue(Self.headerValue(toolName), forHTTPHeaderField: "Mcp-Name")
                    for param in headerParams[toolName] ?? [] {
                        var value = arguments
                        for key in param.path { value = value?[key] }
                        guard let text = Self.scalarText(value) else { continue }
                        req.setValue(Self.headerValue(text), forHTTPHeaderField: "Mcp-Param-\(param.header)")
                    }
                }
            case .legacy:
                if let negotiatedVersion { req.setValue(negotiatedVersion, forHTTPHeaderField: "MCP-Protocol-Version") }
                if let sessionID { req.setValue(sessionID, forHTTPHeaderField: "Mcp-Session-Id") }
            }
            let token = await bearer(forceRefresh)
            if let token, !token.isEmpty { req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization") }

            let request = req
            let (status, headers, reply) = try await Self.within(timeout, method: message.method) {
                try await Self.exchange(request, id: message.id, session: self.session)
            }

            if status == 401 || status == 403 {
                let challenge = headers["www-authenticate"]
                if status == 401 && !forceRefresh && token != nil {
                    forceRefresh = true
                    continue
                }
                if status == 401 || challenge?.contains("insufficient_scope") == true {
                    ready = false
                    throw MCPSignInRequired(challenge: challenge)
                }
                throw MCPWebError("the server refused this account (403)")
            }
            if status == 404 && sessionID != nil {
                sessionID = nil
                throw SessionExpired()
            }
            guard (200..<300).contains(status) else {
                if let error = reply?.error { throw MCPConnectionError.rpcError(code: error.code, message: error.message) }
                throw MCPWebError("the server answered \(status)")
            }
            if era == .legacy, let id = headers["mcp-session-id"] { sessionID = id }
            return reply
        }
    }

    private static func exchange(_ request: URLRequest, id: Int?, session: URLSession)
        async throws -> (Int, [String: String], MCPIncoming?) {
        let (bytes, response) = try await session.bytes(for: request)
        defer { bytes.task.cancel() }
        guard let http = response as? HTTPURLResponse else { throw MCPWebError("not an HTTP answer") }
        var headers: [String: String] = [:]
        for (key, value) in http.allHeaderFields {
            headers[String(describing: key).lowercased()] = String(describing: value)
        }
        let streaming = headers["content-type"]?.lowercased().contains("text/event-stream") == true

        func matching(_ data: Data) -> MCPIncoming? {
            guard let incoming = MCPFrameCodec.decodeIncoming(data), incoming.isResponse else { return nil }
            // An error for a request the server could not parse carries no id.
            return incoming.intID == id || (incoming.intID == nil && incoming.error != nil) ? incoming : nil
        }

        var buffer = Data()
        var event = Data()
        var total = 0
        for try await byte in bytes {
            total += 1
            guard total <= maxResponseBytes else { throw MCPWebError("the server's answer was too large") }
            guard streaming else {
                buffer.append(byte)
                continue
            }
            guard byte == 0x0A else {
                buffer.append(byte)
                continue
            }
            if buffer.last == 0x0D { buffer.removeLast() }
            if buffer.isEmpty {
                // A blank line ends the event.
                if let found = matching(event) { return (http.statusCode, headers, found) }
                event.removeAll(keepingCapacity: true)
            } else if buffer.starts(with: Data("data:".utf8)) {
                var line = buffer.dropFirst(5)
                if line.first == 0x20 { line = line.dropFirst() }
                if !event.isEmpty { event.append(0x0A) }
                event.append(contentsOf: line)
            }
            buffer.removeAll(keepingCapacity: true)
        }
        return (http.statusCode, headers, matching(streaming ? event : buffer))
    }

    // URLRequest's timeout is an idle timer, so a server trickling events could
    // hold a call open for ever. This one is a wall clock.
    private static func within<T: Sendable>(_ seconds: TimeInterval, method: String,
                                            _ work: @escaping @Sendable () async throws -> T) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask { try await work() }
            group.addTask {
                try await Task.sleep(nanoseconds: UInt64(seconds * 1_000_000_000))
                throw MCPConnectionError.timeout(method: method, seconds: seconds)
            }
            defer { group.cancelAll() }
            guard let first = try await group.next() else { throw CancellationError() }
            return first
        }
    }

    // MARK: Parameter headers

    static func headerValue(_ text: String) -> String {
        let plain = text.unicodeScalars.allSatisfy { $0.value >= 0x20 && $0.value < 0x7F }
            && text == text.trimmingCharacters(in: .whitespaces)
            && !text.hasPrefix("=?base64?")
        return plain ? text : "=?base64?\(Data(text.utf8).base64EncodedString())?="
    }

    static func scalarText(_ value: JSONValue?) -> String? {
        switch value {
        case .string(let s): return s
        case .int(let i): return String(i)
        case .bool(let b): return b ? "true" : "false"
        default: return nil
        }
    }

    /// The x-mcp-header annotations of a tool schema, or nil when one is
    /// invalid, in which case the tool must not be offered.
    static func headerAnnotations(_ schema: JSONValue) -> [(header: String, path: [String])]? {
        var found: [(header: String, path: [String])] = []
        var seen: Set<String> = []
        let tokenExtras = "!#$%&'*+-.^_`|~"
        func walk(_ node: JSONValue, _ path: [String]) -> Bool {
            for (name, child) in node["properties"]?.objectValue ?? [:] {
                if let raw = child["x-mcp-header"] {
                    guard let header = raw.strictStringValue, !header.isEmpty,
                          header.allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || tokenExtras.contains($0)) }),
                          ["string", "integer", "boolean"].contains(child["type"]?.strictStringValue ?? ""),
                          seen.insert(header.lowercased()).inserted
                    else { return false }
                    found.append((header, path + [name]))
                }
                if !walk(child, path + [name]) { return false }
            }
            return true
        }
        // One anywhere else (items, anyOf) has no argument path, so it is invalid too.
        func count(_ node: JSONValue) -> Int {
            if let object = node.objectValue {
                return (object["x-mcp-header"] == nil ? 0 : 1) + object.values.reduce(0) { $0 + count($1) }
            }
            return (node.arrayValue ?? []).reduce(0) { $0 + count($1) }
        }
        return walk(schema, []) && count(schema) == found.count ? found : nil
    }
}
