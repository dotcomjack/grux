import CryptoKit
import Foundation
import Network

// Browser sign in for MCP servers reached by web address, following the MCP
// authorization spec: find the authorization server, register Grux with it,
// send the user's browser there with PKCE, take the answer on a one-time port
// on this Mac, and trade the code for a token.
//
// The redirect is http://127.0.0.1 because the spec allows localhost or https
// only. Tokens live in the Keychain (service com.gruxai.grux, account
// mcp.oauth.<serverID>), never in mcp-servers.json and never in a URL.

/// What a sign in leaves behind. Bound to one server address.
struct MCPTokenSet: Codable, Equatable, Sendable {
    var accessToken: String
    var refreshToken: String?
    var expiresAt: Date?
    var tokenEndpoint: URL
    var clientID: String
    var clientSecret: String?
    var secretInHeader: Bool
    var resource: String
    var scope: String?

    var isExpiring: Bool {
        guard let expiresAt else { return false }
        return expiresAt.timeIntervalSinceNow < 60
    }
}

struct MCPAuthServer: Equatable {
    let issuer: String
    let authorizationEndpoint: URL
    let tokenEndpoint: URL
    let registrationEndpoint: URL?
    let sendsIssuer: Bool
    let secretInHeader: Bool
}

enum MCPOAuth {
    static let callbackPath = "/callback"

    // MARK: - Keychain

    static func tokenAccount(serverID: UUID) -> String {
        "mcp.oauth.\(serverID.uuidString)"
    }

    // MARK: - Sign in

    static func signIn(server: URL, challenge: String?, previousScope: String? = nil,
                       session: URLSession = MCPWebSession.shared,
                       timeout: TimeInterval = 300,
                       openBrowser: @escaping @Sendable (URL) -> Void) async throws -> MCPTokenSet {
        let (resource, authIssuer, scopes) = try await protectedResource(server: server, challenge: challenge, session: session)
        let auth = try await authorizationServer(issuer: authIssuer, server: server, session: session)

        var scopeList = challengeValue("scope", in: challenge)?.split(separator: " ").map(String.init) ?? scopes
        for old in previousScope?.split(separator: " ").map(String.init) ?? [] where !scopeList.contains(old) {
            scopeList.append(old)
        }
        let scope = scopeList.isEmpty ? nil : scopeList.joined(separator: " ")

        let state = randomToken()
        let verifier = randomToken()
        let listener = LoopbackCallback(state: state)
        let port = try await listener.start()
        defer { listener.stop() }
        let redirect = "http://127.0.0.1:\(port)\(callbackPath)"

        let client = try await register(with: auth, redirect: redirect, session: session)

        var parts = URLComponents(url: auth.authorizationEndpoint, resolvingAgainstBaseURL: false)
        var items = parts?.queryItems ?? []
        items += [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: client.id),
            URLQueryItem(name: "redirect_uri", value: redirect),
            URLQueryItem(name: "state", value: state),
            URLQueryItem(name: "code_challenge", value: pkceChallenge(verifier)),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "resource", value: resource)
        ]
        if let scope { items.append(URLQueryItem(name: "scope", value: scope)) }
        parts?.queryItems = items
        guard let authorizationURL = parts?.url else { throw MCPWebError("the server's sign in address is broken") }

        openBrowser(authorizationURL)
        let answer = try await listener.wait(timeout: timeout)

        // Check who answered before reading anything else they said.
        if let iss = answer["iss"] {
            guard iss == auth.issuer else { throw MCPWebError("the sign in answer came from the wrong server") }
        } else if auth.sendsIssuer {
            throw MCPWebError("the sign in answer did not say which server sent it")
        }
        guard answer["error"] == nil, let code = answer["code"] else {
            throw MCPWebError("sign in was not completed")
        }

        var form = [
            "grant_type": "authorization_code",
            "code": code,
            "redirect_uri": redirect,
            "code_verifier": verifier,
            "resource": resource
        ]
        let blank = MCPTokenSet(accessToken: "", tokenEndpoint: auth.tokenEndpoint, clientID: client.id,
                                clientSecret: client.secret, secretInHeader: auth.secretInHeader,
                                resource: resource, scope: scope)
        return try await requestToken(&form, into: blank, session: session)
    }

    static func refresh(_ tokens: MCPTokenSet, session: URLSession = MCPWebSession.shared) async throws -> MCPTokenSet {
        guard let refreshToken = tokens.refreshToken else { throw MCPSignInRequired(challenge: nil) }
        var form = ["grant_type": "refresh_token", "refresh_token": refreshToken, "resource": tokens.resource]
        return try await requestToken(&form, into: tokens, session: session)
    }

    private static func requestToken(_ form: inout [String: String], into base: MCPTokenSet,
                                     session: URLSession) async throws -> MCPTokenSet {
        var req = URLRequest(url: base.tokenEndpoint, timeoutInterval: 30)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        if let secret = base.clientSecret, base.secretInHeader {
            let pair = "\(formEncode(base.clientID)):\(formEncode(secret))"
            req.setValue("Basic \(Data(pair.utf8).base64EncodedString())", forHTTPHeaderField: "Authorization")
        } else {
            form["client_id"] = base.clientID
            if let secret = base.clientSecret { form["client_secret"] = secret }
        }
        req.httpBody = Data(form.sorted { $0.key < $1.key }
            .map { "\(formEncode($0.key))=\(formEncode($0.value))" }
            .joined(separator: "&").utf8)
        let (data, response) = try await session.data(for: req)
        guard let status = (response as? HTTPURLResponse)?.statusCode, (200..<300).contains(status),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let access = json["access_token"] as? String, !access.isEmpty
        else { throw MCPWebError("the sign in server gave no token") }
        var out = base
        out.accessToken = access
        out.refreshToken = (json["refresh_token"] as? String) ?? base.refreshToken
        out.expiresAt = (json["expires_in"] as? NSNumber).map { Date().addingTimeInterval($0.doubleValue) }
        return out
    }

    // MARK: - Discovery

    static func protectedResource(server: URL, challenge: String?, session: URLSession)
        async throws -> (resource: String, issuer: String, scopes: [String]) {
        var candidates: [URL] = []
        if let named = challengeValue("resource_metadata", in: challenge), let url = URL(string: named) {
            candidates = [url]
        } else {
            let path = trimmedPath(server)
            if !path.isEmpty, let url = wellKnown(server, "/.well-known/oauth-protected-resource" + path) {
                candidates.append(url)
            }
            if let url = wellKnown(server, "/.well-known/oauth-protected-resource") { candidates.append(url) }
        }
        for url in candidates {
            guard let json = try await metadata(url, server: server, session: session),
                  let issuer = (json["authorization_servers"] as? [String])?.first
            else { continue }
            let resource = (json["resource"] as? String) ?? server.absoluteString
            guard covers(resource: resource, server: server) else {
                throw MCPWebError("the server describes a different address than the one you added")
            }
            return (resource, issuer, (json["scopes_supported"] as? [String]) ?? [])
        }
        throw MCPWebError("this server does not say how to sign in. Use a token.")
    }

    static func authorizationServer(issuer: String, server: URL, session: URLSession) async throws -> MCPAuthServer {
        guard let base = URL(string: issuer), reachable(base, from: server) else {
            throw MCPWebError("the sign in server's address is not safe")
        }
        let path = trimmedPath(base)
        let paths = path.isEmpty
            ? ["/.well-known/oauth-authorization-server", "/.well-known/openid-configuration"]
            : ["/.well-known/oauth-authorization-server" + path,
               "/.well-known/openid-configuration" + path,
               path + "/.well-known/openid-configuration"]
        for candidate in paths {
            guard let url = wellKnown(base, candidate),
                  let json = try await metadata(url, server: server, session: session) else { continue }
            guard json["issuer"] as? String == issuer else {
                throw MCPWebError("the sign in server does not match its own name")
            }
            guard (json["code_challenge_methods_supported"] as? [String])?.contains("S256") == true else {
                throw MCPWebError("the sign in server does not support PKCE, so Grux will not use it. Use a token.")
            }
            func endpoint(_ key: String) -> URL? {
                guard let text = json[key] as? String, let url = URL(string: text), reachable(url, from: server) else { return nil }
                return url
            }
            guard let authorize = endpoint("authorization_endpoint"), let token = endpoint("token_endpoint") else {
                throw MCPWebError("the sign in server's addresses are missing or not safe")
            }
            let methods = json["token_endpoint_auth_methods_supported"] as? [String] ?? []
            return MCPAuthServer(issuer: issuer, authorizationEndpoint: authorize, tokenEndpoint: token,
                                 registrationEndpoint: endpoint("registration_endpoint"),
                                 sendsIssuer: json["authorization_response_iss_parameter_supported"] as? Bool ?? false,
                                 secretInHeader: !methods.contains("client_secret_post") && !methods.contains("none"))
        }
        throw MCPWebError("the sign in server could not be read. Use a token.")
    }

    private static func register(with auth: MCPAuthServer, redirect: String, session: URLSession)
        async throws -> (id: String, secret: String?) {
        guard let endpoint = auth.registrationEndpoint else {
            throw MCPWebError("this server does not let apps register themselves. Use a token.")
        }
        var req = URLRequest(url: endpoint, timeoutInterval: 30)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: [
            "client_name": "Grux",
            "redirect_uris": [redirect],
            "grant_types": ["authorization_code", "refresh_token"],
            "response_types": ["code"],
            "token_endpoint_auth_method": "none",
            "application_type": "native"
        ] as [String: Any])
        let (data, response) = try await session.data(for: req)
        guard let status = (response as? HTTPURLResponse)?.statusCode, (200..<300).contains(status),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let id = json["client_id"] as? String, !id.isEmpty
        else { throw MCPWebError("the sign in server refused to register Grux. Use a token.") }
        return (id, json["client_secret"] as? String)
    }

    // Addresses that come from a server must be https. Loopback http is
    // accepted only when the server the user added is itself on this Mac.
    private static func reachable(_ url: URL, from server: URL) -> Bool {
        guard MCPWebAddress.isSafe(url) else { return false }
        return !MCPWebAddress.isLoopback(url.host) || MCPWebAddress.isLoopback(server.host)
    }

    private static func metadata(_ url: URL, server: URL, session: URLSession) async throws -> [String: Any]? {
        guard reachable(url, from: server) else { return nil }
        var req = URLRequest(url: url, timeoutInterval: 20)
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: req)
        guard (response as? HTTPURLResponse)?.statusCode == 200 else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    // MARK: - Small parts

    /// The described resource must be the added address or a parent of it.
    static func covers(resource: String, server: URL) -> Bool {
        guard let url = URL(string: resource), MCPRedirectGuard.sameOrigin(url, server) else { return false }
        let parent = trimmedPath(url)
        let child = trimmedPath(server)
        return parent.isEmpty || child == parent || child.hasPrefix(parent + "/")
    }

    private static func trimmedPath(_ url: URL) -> String {
        var path = URLComponents(url: url, resolvingAgainstBaseURL: false)?.percentEncodedPath ?? ""
        while path.hasSuffix("/") { path.removeLast() }
        return path
    }

    private static func wellKnown(_ base: URL, _ path: String) -> URL? {
        var parts = URLComponents(url: base, resolvingAgainstBaseURL: false)
        parts?.percentEncodedPath = path
        parts?.query = nil
        parts?.fragment = nil
        return parts?.url
    }

    /// Reads name="value" or name=value out of a WWW-Authenticate header.
    static func challengeValue(_ name: String, in header: String?) -> String? {
        guard let header else { return nil }
        let pattern = "(?:^|[\\s,])" + NSRegularExpression.escapedPattern(for: name) + "=(?:\"([^\"]*)\"|([^\\s,]+))"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = regex.firstMatch(in: header, range: NSRange(header.startIndex..., in: header))
        else { return nil }
        for group in 1...2 {
            if let range = Range(match.range(at: group), in: header) { return String(header[range]) }
        }
        return nil
    }

    static func randomToken() -> String {
        var generator = SystemRandomNumberGenerator()
        return base64URL(Data((0..<32).map { _ in UInt8.random(in: .min ... .max, using: &generator) }))
    }

    static func pkceChallenge(_ verifier: String) -> String {
        base64URL(Data(SHA256.hash(data: Data(verifier.utf8))))
    }

    private static func base64URL(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    static func formEncode(_ text: String) -> String {
        let allowed = CharacterSet(charactersIn: "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789-._~")
        return text.addingPercentEncoding(withAllowedCharacters: allowed) ?? ""
    }
}

// MARK: - Loopback callback

/// Listens on 127.0.0.1 for the one request the browser makes after sign in.
/// A request without the right state is answered 404 and ignored, so nothing
/// else on this Mac can end or hijack the flow.
final class LoopbackCallback: @unchecked Sendable {
    private let state: String
    private let queue = DispatchQueue(label: "grux.mcp.oauth-callback")
    // Everything below is touched on `queue` only.
    private var listener: NWListener?
    private var result: Result<[String: String], Error>?
    private var waiter: CheckedContinuation<[String: String], Error>?

    init(state: String) { self.state = state }

    func start() async throws -> UInt16 {
        let parameters = NWParameters.tcp
        parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: .any)
        let listener = try NWListener(using: parameters)
        listener.newConnectionHandler = { [weak self] connection in self?.serve(connection) }
        return try await withCheckedThrowingContinuation { cont in
            var resumed = false
            listener.stateUpdateHandler = { newState in
                guard !resumed else { return }
                switch newState {
                case .ready:
                    resumed = true
                    cont.resume(returning: listener.port?.rawValue ?? 0)
                case .failed(let error):
                    resumed = true
                    cont.resume(throwing: error)
                case .cancelled:
                    resumed = true
                    cont.resume(throwing: CancellationError())
                default:
                    break
                }
            }
            queue.async { self.listener = listener }
            listener.start(queue: queue)
        }
    }

    func wait(timeout: TimeInterval) async throws -> [String: String] {
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                queue.async {
                    if let result = self.result {
                        cont.resume(with: result)
                        return
                    }
                    self.waiter = cont
                    self.queue.asyncAfter(deadline: .now() + timeout) { [weak self] in
                        self?.finish(.failure(MCPWebError("sign in timed out")))
                    }
                }
            }
        } onCancel: {
            queue.async { self.finish(.failure(CancellationError())) }
        }
    }

    func stop() {
        queue.async {
            self.listener?.cancel()
            self.listener = nil
        }
    }

    private func finish(_ outcome: Result<[String: String], Error>) {
        guard result == nil else { return }
        result = outcome
        waiter?.resume(with: outcome)
        waiter = nil
    }

    private func serve(_ connection: NWConnection) {
        connection.start(queue: queue)
        read(connection, buffer: Data())
    }

    private func read(_ connection: NWConnection, buffer: Data) {
        connection.receive(minimumIncompleteLength: 1, maximumLength: 16 * 1024) { [weak self] data, _, done, error in
            guard let self else { return }
            var buffer = buffer
            if let data { buffer.append(data) }
            guard let end = buffer.firstIndex(of: 0x0A) else {
                if done || error != nil || buffer.count > 32 * 1024 {
                    connection.cancel()
                } else {
                    self.read(connection, buffer: buffer)
                }
                return
            }
            self.answer(connection, requestLine: String(decoding: buffer[..<end], as: UTF8.self))
        }
    }

    private func answer(_ connection: NWConnection, requestLine: String) {
        let fields = requestLine.split(separator: " ")
        var values: [String: String] = [:]
        var accepted = false
        if fields.count >= 2, fields[0] == "GET",
           let parts = URLComponents(string: "http://127.0.0.1" + String(fields[1])),
           parts.path == MCPOAuth.callbackPath {
            for item in parts.queryItems ?? [] { values[item.name] = item.value }
            accepted = values["state"] == state
        }
        let body = accepted ? "Done. You can close this tab and go back to Grux." : "Not found."
        let response = "HTTP/1.1 \(accepted ? "200 OK" : "404 Not Found")\r\n"
            + "Content-Type: text/plain; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\n"
            + "Cache-Control: no-store\r\nReferrer-Policy: no-referrer\r\nConnection: close\r\n\r\n\(body)"
        connection.send(content: Data(response.utf8), completion: .contentProcessed { _ in connection.cancel() })
        if accepted { finish(.success(values)) }
    }
}
