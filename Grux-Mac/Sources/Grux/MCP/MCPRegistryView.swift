import AppKit
import SwiftUI

// Settings section for MCP servers. Designed to be dropped INSIDE
// SettingsView's existing Form (one line, after ModelConfigSection()):
//
//     MCPServersSection()
//
// Renders the registered server list (status dot, tool count, enable toggle,
// restart, delete) plus an add form: web address, or name, launch command, args, and env
// entries written KEY=value one per line. Env VALUES go to the Keychain via
// MCPRegistryStore; only the names persist to JSON. Servers whose upstream
// is reached by web address is added by pasting it: MCPOAuth signs in through
// the browser, or the user pastes a token.
struct MCPServersSection: View {
    @ObservedObject private var store = MCPRegistryStore.shared
    @ObservedObject private var manager = MCPManager.shared

    // Add form state.
    @State private var adding = false
    @State private var newName = ""
    @State private var newCommand = ""
    @State private var newArgs = ""
    @State private var newEnv = ""
    @State private var addError: String? = nil

    // Web address half of the form.
    private enum Kind { case web, command }
    @State private var kind = Kind.web
    @State private var newAddress = ""
    @State private var newToken = ""
    @State private var usingToken = false
    // Non nil once the server has asked for a sign in.
    @State private var challenge: String? = nil
    @State private var work: Task<Void, Never>? = nil
    @State private var rowWork: [UUID: Task<Void, Never>] = [:]
    // Why a saved server's sign in failed, and the token typed in its place.
    @State private var rowError: [UUID: String] = [:]
    @State private var rowToken: [UUID: String] = [:]

    var body: some View {
        Section("MCP servers") {
            if store.servers.isEmpty {
                Text("No MCP servers yet. Add one below by its web address, or as a command on this Mac. Enabled servers expose their tools to Grux chat as mcp_<server>_<tool>.")
                    .font(.caption).foregroundStyle(.secondary)
            }

            ForEach(store.servers) { server in
                serverRow(server)
                if let why = rowError[server.id], server.enabled, manager.signInChallenges[server.id] != nil {
                    rowRepair(server, why: why)
                }
            }

            if adding {
                addForm
            } else {
                Button("Add MCP server") { adding = true }
                    .font(.caption)
            }

            Text("Env values and tokens stay in your Keychain, never in mcp-servers.json. A new server is saved switched off.")
                .font(.caption2).foregroundStyle(.tertiary)
        }
    }

    // MARK: - Row

    private func serverRow(_ server: MCPServerConfig) -> some View {
        let status = manager.statuses[server.id] ?? .init()
        return HStack(spacing: 8) {
            Circle()
                .fill(dotColor(status.phase))
                .frame(width: 8, height: 8)

            VStack(alignment: .leading, spacing: 1) {
                Text(server.name)
                    .font(.system(size: 12, weight: .semibold))
                Text(statusLine(server: server, status: status))
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
            }

            Spacer()

            if server.url != nil, server.enabled, manager.signInChallenges[server.id] != nil {
                Button(rowWork[server.id] == nil ? "Sign in" : "Cancel sign in") { signInAgain(server) }
                    .controlSize(.small)
            }

            if server.enabled && status.phase != .starting {
                Button {
                    manager.restartServer(id: server.id)
                } label: {
                    Image(systemName: "arrow.clockwise")
                }
                .buttonStyle(.borderless)
                .controlSize(.small)
                .help("Restart server")
            }

            Toggle("", isOn: Binding(
                get: { store.server(id: server.id)?.enabled ?? false },
                set: { on in manager.setEnabled(server.id, on) }
            ))
            .labelsHidden()
            .toggleStyle(.switch)
            .controlSize(.mini)

            Button {
                DestructiveConfirm.shared.ask(
                    question: "Remove the server \(DestructiveConfirm.quoted(server.name, or: "with no name"))?",
                    detail: "Grux stops it and deletes its stored secrets. To use it again, add it and its secrets again.",
                    confirmLabel: "Remove server") {
                    manager.stopServer(id: server.id)
                    store.remove(id: server.id)
                }
            } label: {
                Image(systemName: "trash")
            }
            .buttonStyle(.borderless)
            .controlSize(.small)
            .foregroundStyle(GruxTheme.destructiveRose)
            .help("Remove server and delete its stored secrets")
        }
        .padding(.vertical, 2)
    }

    private func rowRepair(_ server: MCPServerConfig, why: String) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Label(why, systemImage: "exclamationmark.triangle.fill")
                .font(GruxType.caption).foregroundStyle(GruxTheme.warnAmber)
            HStack(spacing: 8) {
                SecureField("Token", text: Binding(
                    get: { rowToken[server.id] ?? "" },
                    set: { rowToken[server.id] = $0 }))
                    .textFieldStyle(.roundedBorder)
                Button("Use a token") { replaceToken(server) }
                    .controlSize(.small)
                    .disabled(MCPRegistryStore.bareToken(rowToken[server.id] ?? "").isEmpty)
            }
        }
    }

    private func replaceToken(_ server: MCPServerConfig) {
        let token = MCPRegistryStore.bareToken(rowToken[server.id] ?? "")
        CustomEndpointStore.keychainDelete(account: MCPOAuth.tokenAccount(serverID: server.id))
        _ = CustomEndpointStore.keychainSet(account: server.tokenAccount, value: token)
        rowToken[server.id] = nil
        rowError[server.id] = nil
        manager.restartServer(id: server.id)
    }

    private func dotColor(_ phase: MCPManager.ServerStatus.Phase) -> Color {
        switch phase {
        case .stopped: return Color.secondary.opacity(0.4)
        case .starting: return GruxTheme.warnAmber
        case .running: return GruxTheme.successMint
        case .failed: return GruxTheme.destructiveRose
        }
    }

    private func statusLine(server: MCPServerConfig, status: MCPManager.ServerStatus) -> String {
        let cmd = server.url ?? ([server.command] + server.args).joined(separator: " ")
        switch status.phase {
        case .running:
            return "\(status.toolCount) tool\(status.toolCount == 1 ? "" : "s") | \(cmd)"
        case .starting:
            return "starting | \(cmd)"
        case .failed:
            return "failed: \(status.detail)"
        case .stopped:
            return server.enabled ? "stopped | \(cmd)" : "disabled | \(cmd)"
        }
    }

    // MARK: - Add form

    private var addForm: some View {
        VStack(alignment: .leading, spacing: 6) {
            Picker("", selection: $kind) {
                Text("Web address").tag(Kind.web)
                Text("Command on this Mac").tag(Kind.command)
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .disabled(work != nil)

            fieldLabel("Name")
            TextField("Name", text: $newName, prompt: Text("GitHub"))
                .textFieldStyle(.roundedBorder)
                .labelsHidden()

            if kind == .web {
                webFields
            } else {
                commandFields
            }

            if let addError {
                Label(addError, systemImage: "exclamationmark.triangle.fill")
                    .font(.caption).foregroundStyle(.orange)
            }

            HStack(spacing: 8) {
                if kind == .command {
                    Button("Save server") { saveNewServer() }
                        .controlSize(.small)
                        .disabled(newCommand.trimmingCharacters(in: .whitespaces).isEmpty)
                } else {
                    webButtons
                }
                Button("Cancel") { resetForm() }
                    .controlSize(.small)
            }
        }
        .padding(.vertical, 4)
    }

    private func fieldLabel(_ text: String) -> some View {
        Text(text).font(GruxType.caption).foregroundStyle(GruxTheme.textSecondary)
    }

    @ViewBuilder private var commandFields: some View {
        TextField("Command", text: $newCommand, prompt: Text("npx, uvx or /usr/local/bin/server"))
            .textFieldStyle(.roundedBorder)
        TextField("Args, space separated", text: $newArgs, prompt: Text("-y @modelcontextprotocol/server-github"))
            .textFieldStyle(.roundedBorder)
        TextField("Env, optional", text: $newEnv, prompt: Text("KEY=value, OTHER=value"))
            .textFieldStyle(.roundedBorder)
    }

    @ViewBuilder private var webFields: some View {
        fieldLabel("Address")
        TextField("Address", text: $newAddress, prompt: Text("https://mcp.example.com/mcp"))
            .textFieldStyle(.roundedBorder)
            .labelsHidden()
            .disabled(work != nil)
            .onChange(of: newAddress) { _, _ in
                challenge = nil
                addError = nil
            }
        if usingToken {
            SecureField("Token", text: $newToken)
                .textFieldStyle(.roundedBorder)
        } else if challenge != nil {
            Text("This server asks you to sign in. Your browser opens, and the token stays in your Keychain.")
                .font(GruxType.caption).foregroundStyle(GruxTheme.textSecondary)
        }
    }

    @ViewBuilder private var webButtons: some View {
        let empty = newAddress.trimmingCharacters(in: .whitespaces).isEmpty
        if usingToken {
            Button("Add server") { addWithToken() }
                .controlSize(.small)
                .disabled(empty || newToken.trimmingCharacters(in: .whitespaces).isEmpty)
        } else {
            Button(challenge == nil ? "Add server" : "Sign in and add") {
                if challenge == nil { check() } else { signInAndAdd() }
            }
            .buttonStyle(.borderedProminent)
            .controlSize(.small)
            .disabled(empty || work != nil)
            Button("Use a token") {
                work?.cancel()
                work = nil
                usingToken = true
                addError = nil
            }
            .controlSize(.small)
        }
        if work != nil {
            ProgressView().controlSize(.small)
        }
    }

    // MARK: - Web address actions

    private func address() -> URL? {
        do {
            let url = try MCPWebAddress.normalize(newAddress)
            return url
        } catch {
            addError = error.localizedDescription
            return nil
        }
    }

    // Asks the server whether it wants a sign in. One that does not is added.
    private func check() {
        guard let url = address() else { return }
        addError = nil
        work = Task {
            let connection = MCPHTTPConnection(url: url)
            do {
                try await connection.start()
                await connection.shutdown()
                guard !Task.isCancelled else { return }
                store.addWeb(name: newName, url: url)
                resetForm()
            } catch let signIn as MCPSignInRequired {
                guard !Task.isCancelled else { return }
                challenge = signIn.challenge ?? ""
                work = nil
            } catch {
                guard !Task.isCancelled else { return }
                addError = error.localizedDescription
                work = nil
            }
        }
    }

    private func signInAndAdd() {
        guard let url = address(), let asked = challenge else { return }
        addError = nil
        work = Task {
            do {
                let tokens = try await MCPOAuth.signIn(server: url, challenge: asked) { page in
                    Task { @MainActor in _ = NSWorkspace.shared.open(page) }
                }
                guard !Task.isCancelled else { return }
                store.addWeb(name: newName, url: url, signIn: tokens)
                resetForm()
            } catch {
                guard !Task.isCancelled else { return }
                addError = error.localizedDescription
                work = nil
            }
        }
    }

    private func addWithToken() {
        guard let url = address() else { return }
        store.addWeb(name: newName, url: url, token: newToken)
        resetForm()
    }

    // For a saved server whose sign in ran out or never covered this.
    private func signInAgain(_ server: MCPServerConfig) {
        if let running = rowWork.removeValue(forKey: server.id) {
            running.cancel()
            return
        }
        guard let text = server.url, let url = try? MCPWebAddress.normalize(text) else { return }
        let asked = manager.signInChallenges[server.id]
        let previous = MCPTokens.signedIn(serverID: server.id)?.scope
        rowError[server.id] = nil
        rowWork[server.id] = Task {
            do {
                let tokens = try await MCPOAuth.signIn(server: url, challenge: asked, previousScope: previous) { page in
                    Task { @MainActor in _ = NSWorkspace.shared.open(page) }
                }
                guard !Task.isCancelled, store.server(id: server.id) != nil else { return }
                // A pasted token would otherwise keep winning over the new one.
                CustomEndpointStore.keychainDelete(account: server.tokenAccount)
                MCPTokens.save(tokens, serverID: server.id)
                manager.restartServer(id: server.id)
            } catch {
                if !Task.isCancelled {
                    rowError[server.id] = error.localizedDescription
                }
            }
            rowWork[server.id] = nil
        }
    }

    private func saveNewServer() {
        let args = newArgs.split(separator: " ").map(String.init).filter { !$0.isEmpty }
        var env: [String: String] = [:]
        let separators = CharacterSet(charactersIn: ",\n")
        for entry in newEnv.components(separatedBy: separators) {
            let pair = entry.trimmingCharacters(in: .whitespaces)
            guard !pair.isEmpty else { continue }
            guard let eq = pair.firstIndex(of: "=") else {
                addError = "Env entries must be KEY=value (got '\(pair)')."
                return
            }
            let key = String(pair[pair.startIndex..<eq]).trimmingCharacters(in: .whitespaces)
            let value = String(pair[pair.index(after: eq)...]).trimmingCharacters(in: .whitespaces)
            guard !key.isEmpty else {
                addError = "Env entries must be KEY=value (got '\(pair)')."
                return
            }
            env[key] = value
        }
        guard store.add(name: newName, command: newCommand, args: args, env: env) != nil else {
            addError = "Command is required."
            return
        }
        resetForm()
    }

    private func resetForm() {
        work?.cancel()
        work = nil
        kind = .web
        newAddress = ""
        newToken = ""
        usingToken = false
        challenge = nil
        adding = false
        newName = ""
        newCommand = ""
        newArgs = ""
        newEnv = ""
        addError = nil
    }
}
