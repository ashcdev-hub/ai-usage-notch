import Foundation

/// Read-only credential access. Tokens are never logged, never written back,
/// and only ever sent to their own provider's host. Claude Code / OpenCode own
/// token rotation; if a token expires we show the last good reading as stale
/// until the owning app refreshes it.
enum Credentials {

    // MARK: Claude

    struct ClaudeAccess {
        var token: String
        var plan: String?
        var expiresAt: Date?
    }

    /// True when ~/.claude.json carries a primaryApiKey (API-key login).
    static var claudeUsesAPIKey: Bool {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude.json")
        guard let data = try? Data(contentsOf: url),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return false }
        if let key = obj["primaryApiKey"] as? String, !key.isEmpty { return true }
        return false
    }

    static func readClaude() -> ClaudeAccess? {
        // Preferred: the credentials file older Claude Code versions write.
        let fileURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".claude/.credentials.json")
        if let data = try? Data(contentsOf: fileURL),
           let access = parseClaudeJSON(data) {
            return access
        }
        // Current: login Keychain item. Read via /usr/bin/security because
        // Claude Code rewrites the item's ACL on every token refresh, which
        // would otherwise trigger an "allow access" prompt roughly daily
        // for a direct SecItemCopyMatching read from a new app.
        let raw = runProcess(
            "/usr/bin/security",
            ["find-generic-password", "-s", "Claude Code-credentials", "-w"],
            timeout: 3
        )
        guard let raw, let access = parseClaudeJSON(Data(raw.utf8)) else { return nil }
        return access
    }

    private static func parseClaudeJSON(_ data: Data) -> ClaudeAccess? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let oauth = (obj["claudeAiOauth"] as? [String: Any]) ?? obj
        guard let token = oauth["accessToken"] as? String, !token.isEmpty else { return nil }
        var expires: Date?
        if let ms = oauth["expiresAt"] as? Double {
            expires = Date(timeIntervalSince1970: ms / 1000)
        }
        let plan = (oauth["subscriptionType"] as? String).map(capitalizedPlan)
        return ClaudeAccess(token: token, plan: plan, expiresAt: expires)
    }

    // MARK: OpenCode auth (ChatGPT OAuth + OpenCode Go key)

    struct OpenAIAccess {
        var token: String
        var accountID: String?
        var expiresAt: Date?
    }

    static func opencodeAuth() -> [String: Any]? {
        let url = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".local/share/opencode/auth.json")
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    static func readOpenAI() -> OpenAIAccess? {
        if let auth = opencodeAuth(),
           let entry = auth["openai"] as? [String: Any],
           let token = entry["access"] as? String, !token.isEmpty {
            var expires: Date?
            if let ms = entry["expires"] as? Double {
                expires = Date(timeIntervalSince1970: ms / 1000)
            }
            return OpenAIAccess(
                token: token,
                accountID: entry["accountId"] as? String,
                expiresAt: expires
            )
        }
        // Fallback: a browser sign-in made with the Codex CLI (`codex login`,
        // which is what Settings' ChatGPT "Sign In…" runs) stores its OAuth
        // tokens in ~/.codex/auth.json instead. Without this fallback that
        // sign-in was invisible here and ChatGPT stayed "signed out" forever.
        let codexURL = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex/auth.json")
        guard let data = try? Data(contentsOf: codexURL),
              let access = parseCodexAuth(data) else { return nil }
        return access
    }

    /// Parses Codex CLI's ~/.codex/auth.json (`tokens.access_token` /
    /// `account_id`). That file carries no expiry field, so `expiresAt` stays
    /// nil and a dead token surfaces as an HTTP-401 `.expired` instead.
    static func parseCodexAuth(_ data: Data) -> OpenAIAccess? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tokens = obj["tokens"] as? [String: Any],
              let token = tokens["access_token"] as? String, !token.isEmpty
        else { return nil }
        return OpenAIAccess(
            token: token,
            accountID: tokens["account_id"] as? String,
            expiresAt: nil
        )
    }

    static func readOpenCodeGoKey() -> String? {
        guard let auth = opencodeAuth() else { return nil }
        // `opencode-go` is the entry this app (and OpenCode Go login) writes.
        // The same workspace key also lives under `opencode` when the user
        // signed in to OpenCode in the browser (`opencode auth login`) —
        // reuse that sign-in instead of making the user re-paste the key.
        for providerID in ["opencode-go", "opencode"] {
            if let entry = auth[providerID] as? [String: Any],
               let key = entry["key"] as? String, !key.isEmpty {
                return key
            }
        }
        return nil
    }

    // MARK: Helpers

    static func capitalizedPlan(_ raw: String) -> String {
        raw.prefix(1).uppercased() + raw.dropFirst()
    }

    /// Runs a short-lived helper process, terminating it after `timeout`s.
    static func runProcess(_ path: String, _ arguments: [String], timeout: TimeInterval) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: path)
        process.arguments = arguments
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = Pipe()
        do {
            try process.run()
        } catch {
            return nil
        }
        let finished = DispatchSemaphore(value: 0)
        DispatchQueue.global().async {
            process.waitUntilExit()
            finished.signal()
        }
        if finished.wait(timeout: .now() + timeout) == .timedOut {
            process.terminate()
            return nil
        }
        guard process.terminationStatus == 0 else { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        return String(data: data, encoding: .utf8)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
