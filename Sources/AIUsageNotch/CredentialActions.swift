import Foundation

/// Sign-in presence checks and explicit sign-in/out actions requested by the
/// user from Settings. Reading paths stay in `Credentials`; this file only
/// mutates credentials when the user asks, and always backs up edited files
/// first (auth.json → auth.json.aiusagenotch-backup, ~/.claude.json likewise).
/// Claude sign-in/out goes through the official `claude auth` CLI so token
/// rotation stays with Claude Code; ChatGPT sign-in goes through Codex or
/// OpenCode's provider login; OpenCode Go sign-in stores a pasted API key.
enum CredentialActions {

    enum Presence: Equatable {
        case signedIn(detail: String?)
        case expired
        case apiKey
        case signedOut

        var hasCredentials: Bool {
            switch self {
            case .signedIn, .expired, .apiKey: return true
            case .signedOut: return false
            }
        }

        var statusText: String {
            switch self {
            case .signedIn(let detail): return detail.map { "Signed in — \($0)" } ?? "Signed in"
            case .expired: return "Sign-in expired"
            case .apiKey: return "API-key sign-in"
            case .signedOut: return "Not signed in"
            }
        }
    }

    /// Synchronous presence probe. The Claude branch may shell out to
    /// `security` (≤3s worst case) — callers run this off the main thread.
    static func presence(of kind: ProviderKind) -> Presence {
        switch kind {
        case .claude:
            if let access = Credentials.readClaude() {
                if let expires = access.expiresAt, expires < Date() { return .expired }
                return .signedIn(detail: access.plan)
            }
            return Credentials.claudeUsesAPIKey ? .apiKey : .signedOut
        case .chatgpt:
            guard let access = Credentials.readOpenAI() else { return .signedOut }
            if let expires = access.expiresAt, expires < Date() { return .expired }
            return .signedIn(detail: "via OpenCode")
        case .opencodeGo:
            return Credentials.readOpenCodeGoKey() != nil
                ? .signedIn(detail: "API key")
                : .signedOut
        }
    }

    // MARK: - OpenCode auth.json mutation (ChatGPT + OpenCode Go)

    private static var authURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/share/opencode/auth.json")
    }

    /// Pure dictionary mutation, fixture-tested: sets or removes one entry
    /// while preserving every other provider untouched.
    static func mutated(_ dict: [String: Any], key: String, entry: [String: Any]?) -> [String: Any] {
        var copy = dict
        if let entry {
            copy[key] = entry
        } else {
            copy.removeValue(forKey: key)
        }
        return copy
    }

    @discardableResult
    static func writeAuthEntry(key: String, entry: [String: Any]?) -> Bool {
        let url = authURL
        var dict: [String: Any] = [:]
        var permissions: Int = 0o600
        if let data = try? Data(contentsOf: url),
           let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any] {
            dict = parsed
            if let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
               let mode = attrs[.posixPermissions] as? NSNumber {
                permissions = mode.intValue
            }
            // One rolling backup of the pre-edit file, next to the original.
            let backup = url.appendingPathExtension("aiusagenotch-backup")
            try? FileManager.default.copyItem(at: url, to: backup)
            try? FileManager.default.setAttributes(
                [.posixPermissions: permissions], ofItemAtPath: backup.path)
        }
        dict = mutated(dict, key: key, entry: entry)
        guard let data = try? JSONSerialization.data(
            withJSONObject: dict, options: [.prettyPrinted, .sortedKeys])
        else { return false }
        do {
            try data.write(to: url, options: .atomic)
            try FileManager.default.setAttributes(
                [.posixPermissions: permissions], ofItemAtPath: url.path)
            return true
        } catch {
            return false
        }
    }

    static func signOutChatGPT() -> Bool {
        let opencodeOK = writeAuthEntry(key: "openai", entry: nil)
        // `readOpenAI()` now also falls back to the Codex CLI's browser
        // sign-in, so sign-out must clear that store too — otherwise the
        // Codex token keeps ChatGPT "signed in" and Sign Out does nothing.
        _ = signOutCodex()
        return opencodeOK
    }

    /// Removes the OAuth tokens from ~/.codex/auth.json (backing the file up
    /// first, like every other credential write here), leaving the rest of
    /// Codex's config untouched.
    @discardableResult
    static func signOutCodex() -> Bool {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex/auth.json")
        guard let data = try? Data(contentsOf: url),
              var dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              dict["tokens"] != nil
        else { return true } // nothing Codex-side to clear
        let backup = url.appendingPathExtension("aiusagenotch-backup")
        try? FileManager.default.copyItem(at: url, to: backup)
        dict.removeValue(forKey: "tokens")
        dict["OPENAI_API_KEY"] = nil
        guard let out = try? JSONSerialization.data(
            withJSONObject: dict, options: [.prettyPrinted, .sortedKeys])
        else { return false }
        do {
            try out.write(to: url, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    static func connectOpenCodeGo(key rawKey: String) -> Bool {
        let key = rawKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { return false }
        return writeAuthEntry(key: "opencode-go", entry: ["type": "api", "key": key])
    }

    static func signOutOpenCodeGo() -> Bool {
        // The Go key may also be the one stored under `opencode` (written by
        // OpenCode's own browser sign-in, and read back as a fallback by
        // `readOpenCodeGoKey()`). If both entries hold the *same* key, it's
        // one credential in two places — remove both, or sign-out would
        // silently snap straight back to signed-in. A different `opencode`
        // key (e.g. a separate Zen key) is left alone.
        let auth = Credentials.opencodeAuth()
        let goKey = (auth?["opencode-go"] as? [String: Any])?["key"] as? String
        let ok = writeAuthEntry(key: "opencode-go", entry: nil)
        if let goKey, !goKey.isEmpty,
           (auth?["opencode"] as? [String: Any])?["key"] as? String == goKey {
            _ = writeAuthEntry(key: "opencode", entry: nil)
        }
        return ok
    }

    // MARK: - Claude sign out (official CLI first, manual cleanup fallback)

    static func claudeBinary() -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        for candidate in ["\(home)/.local/bin/claude", "/opt/homebrew/bin/claude", "/usr/local/bin/claude"] {
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return "claude"
    }

    static func signOutClaude() async -> Bool {
        let binary = claudeBinary()
        let cliOutput = await Task.detached {
            Credentials.runProcess(binary, ["auth", "logout"], timeout: 15)
        }.value
        if cliOutput != nil { return true }

        // Fallback: remove the credentials Claude Code stored.
        _ = await Task.detached {
            Credentials.runProcess(
                "/usr/bin/security",
                ["delete-generic-password", "-s", "Claude Code-credentials"],
                timeout: 5)
        }.value
        let home = FileManager.default.homeDirectoryForCurrentUser
        try? FileManager.default.removeItem(
            at: home.appendingPathComponent(".claude/.credentials.json"))
        removePrimaryAPIKeyIfPresent()
        return true
    }

    /// API-key logins keep the key in ~/.claude.json: strip that one field
    /// (backing the file up first) so sign-out covers API-key mode too.
    static func removePrimaryAPIKeyIfPresent() {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude.json")
        guard let data = try? Data(contentsOf: url),
              var dict = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              dict["primaryApiKey"] != nil
        else { return }
        let backup = url.appendingPathExtension("aiusagenotch-backup")
        try? FileManager.default.copyItem(at: url, to: backup)
        dict.removeValue(forKey: "primaryApiKey")
        if let out = try? JSONSerialization.data(
            withJSONObject: dict, options: [.prettyPrinted, .sortedKeys]) {
            try? out.write(to: url, options: .atomic)
        }
    }

    // MARK: - Terminal sign-in flows

    /// Opens a Terminal window on a login shell and runs `command` there, so
    /// interactive/browser OAuth flows work exactly as they do manually.
    @discardableResult
    static func openTerminalRunning(_ command: String, hint: String) async -> Bool {
        func escape(_ s: String) -> String {
            s.replacingOccurrences(of: "\\", with: "\\\\")
             .replacingOccurrences(of: "\"", with: "\\\"")
        }
        let shellCommand = "clear; echo '\(escape(hint))'; \(command)"
        let script = """
        tell application "Terminal" to activate
        tell application "Terminal" to do script "\(escape(shellCommand))"
        """
        return await Task.detached {
            Credentials.runProcess("/usr/bin/osascript", ["-e", script], timeout: 10) != nil
        }.value
    }

    static func signInClaude() async -> Bool {
        await openTerminalRunning(
            "\(claudeBinary()) auth login",
            hint: "Sign in to Claude in the browser tab that opens, then return to AI Usage Notch and press Refresh."
        )
    }

    static func opencodeBinary() -> String {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        for candidate in ["\(home)/.local/bin/opencode", "/opt/homebrew/bin/opencode", "/usr/local/bin/opencode"] {
            if FileManager.default.isExecutableFile(atPath: candidate) { return candidate }
        }
        return "opencode"
    }

    /// OpenCode Go's browser sign-in: `opencode auth login` (choose the
    /// OpenCode Go / OpenCode provider) completes in the browser and writes
    /// the workspace key to auth.json itself — no manual key entry. The
    /// paste-a-key field in Settings stays as the fallback.
    static func signInOpenCodeGo() async -> Bool {
        await openTerminalRunning(
            "\(opencodeBinary()) auth login",
            hint: "Choose the OpenCode Go (or OpenCode) provider and sign in in the browser tab that opens. OpenCode stores the key itself — then return to AI Usage Notch and press Refresh."
        )
    }

    static func signInChatGPT() async -> Bool {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let codex = ["/opt/homebrew/bin/codex", "\(home)/.local/bin/codex", "/usr/local/bin/codex"]
            .first { FileManager.default.isExecutableFile(atPath: $0) }
        let command: String
        let hint: String
        if let codex {
            command = "\(codex) login"
            hint = "Sign in to ChatGPT in the browser tab that opens, then return to AI Usage Notch and press Refresh."
        } else {
            command = "opencode auth login || /usr/local/bin/opencode auth login"
            hint = "In OpenCode, choose the OpenAI / ChatGPT provider and sign in. Then return to AI Usage Notch and press Refresh."
        }
        return await openTerminalRunning(command, hint: hint)
    }
}
