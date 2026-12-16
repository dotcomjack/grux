import Foundation

// Hands a web server's connection the token to send. A pasted token wins; a
// signed in one is refreshed when it is about to run out. Refreshes are
// shared, because a rotating refresh token can only be spent once.
@MainActor
enum MCPTokens {
    private static var refreshing: [UUID: Task<MCPTokenSet?, Never>] = [:]

    static func save(_ tokens: MCPTokenSet, serverID: UUID) {
        guard let data = try? JSONEncoder().encode(tokens) else { return }
        _ = CustomEndpointStore.keychainSet(account: MCPOAuth.tokenAccount(serverID: serverID),
                                            value: String(decoding: data, as: UTF8.self))
    }

    static func signedIn(serverID: UUID) -> MCPTokenSet? {
        let text = CustomEndpointStore.keychainGet(account: MCPOAuth.tokenAccount(serverID: serverID))
        return try? JSONDecoder().decode(MCPTokenSet.self, from: Data(text.utf8))
    }

    static func bearer(for config: MCPServerConfig, forceRefresh: Bool) async -> String? {
        let pasted = CustomEndpointStore.keychainGet(account: config.tokenAccount)
        if !pasted.isEmpty { return pasted }
        guard let tokens = signedIn(serverID: config.id) else { return nil }
        guard forceRefresh || tokens.isExpiring, tokens.refreshToken != nil else { return tokens.accessToken }
        let task = refreshing[config.id] ?? Task { try? await MCPOAuth.refresh(tokens) }
        refreshing[config.id] = task
        let fresh = await task.value
        refreshing[config.id] = nil
        // The server may have been removed while the request was out.
        guard MCPRegistryStore.shared.server(id: config.id) != nil else { return nil }
        if let fresh { save(fresh, serverID: config.id) }
        return fresh?.accessToken ?? tokens.accessToken
    }
}
