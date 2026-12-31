import XCTest
@testable import AIUsageNotch

final class ParserTests: XCTestCase {
    private func data(_ json: String) -> Data { Data(json.utf8) }

    // Fixtures mirror the live spike responses (values only, no credentials).

    func testClaudeParseProAccount() throws {
        let json = """
        {
          "five_hour": {"utilization": 25.0, "utilization_precise": 24.1, "resets_at": "2026-12-30T13:10:00+00:00"},
          "seven_day": {"utilization": 99.0, "utilization_precise": 99.1, "resets_at": "2026-12-31T23:00:00+00:00"},
          "seven_day_opus": null, "seven_day_sonnet": null, "seven_day_oauth_apps": null,
          "limits": [
            {"kind": "session", "percent": 25, "resets_at": "2026-12-30T13:10:00+00:00", "scope": null},
            {"kind": "weekly_all", "percent": 99, "resets_at": "2026-12-31T23:00:00+00:00", "scope": null}
          ],
          "meter": {"show_from": 70.0, "warning": 75.0, "critical": 90.0},
          "extra_usage": {"is_enabled": false}
        }
        """
        let snap = try ClaudeProvider.parse(data: data(json), plan: "Pro")
        XCTAssertEqual(snap.state, .live)
        XCTAssertEqual(snap.windows.count, 2)
        XCTAssertEqual(snap.windows[0].label, "Session · 5h")
        XCTAssertEqual(snap.windows[0].usedPercent, 24.1, accuracy: 0.001)
        XCTAssertEqual(snap.windows[1].usedPercent, 99.1, accuracy: 0.001)
        XCTAssertEqual(snap.warnPercent, 75)
        XCTAssertEqual(snap.criticalPercent, 90)
        XCTAssertNil(snap.footnote)
    }

    func testClaudeScopedLimitsFromLimitsArray() throws {
        let json = """
        {
          "five_hour": {"utilization": 10, "resets_at": "2026-12-30T13:10:00+00:00"},
          "seven_day": {"utilization": 40, "resets_at": "2026-12-31T23:00:00+00:00"},
          "seven_day_opus": {"utilization": 55, "resets_at": "2026-12-31T23:00:00+00:00"},
          "limits": [
            {"kind": "weekly_scoped", "percent": 55, "resets_at": "2026-12-31T23:00:00+00:00",
             "scope": {"model": {"display_name": "Opus"}}}
          ],
          "extra_usage": {"is_enabled": true}
        }
        """
        let snap = try ClaudeProvider.parse(data: data(json), plan: "Max")
        XCTAssertEqual(snap.windows.map(\.label), ["Session · 5h", "Week · all models", "Week · Opus"])
        XCTAssertEqual(snap.footnote, "Extra usage on — overage is billed to credits")
    }

    func testChatGPTClassifyByWindowLength() throws {
        // secondary listed first deliberately: classification must use seconds.
        let json = """
        {
          "plan_type": "plus",
          "rate_limit": {
            "primary_window": {"used_percent": 0, "limit_window_seconds": 604800, "reset_at": 1799229416},
            "secondary_window": {"used_percent": 2, "limit_window_seconds": 18000, "reset_at": 1798642616}
          },
          "code_review_rate_limit": null,
          "credits": {"has_credits": false, "balance": "0"},
          "rate_limit_reset_credits": {"available_count": 0}
        }
        """
        let snap = try ChatGPTProvider.parse(data: data(json))
        XCTAssertEqual(snap.plan, "Plus")
        XCTAssertEqual(snap.windows.map(\.label), ["Session · 5h", "Week"])
        XCTAssertEqual(snap.windows[0].usedPercent, 2)
        XCTAssertNil(snap.footnote)
    }

    func testChatGPTCreditsFootnote() throws {
        let json = """
        {
          "plan_type": "pro",
          "rate_limit": {"primary_window": {"used_percent": 50, "limit_window_seconds": 604800, "reset_at": 1799229416},
                         "secondary_window": null},
          "credits": {"has_credits": true, "unlimited": false, "balance": "12.50"},
          "rate_limit_reset_credits": {"available_count": 2}
        }
        """
        let snap = try ChatGPTProvider.parse(data: data(json))
        XCTAssertEqual(snap.windows.count, 1)
        XCTAssertEqual(snap.windows[0].label, "Week")
        XCTAssertEqual(snap.footnote, "Credits balance: 12.50 · 2 rate-limit resets available")
    }

    func testOpenCodeGoParseAndRateLimited() throws {
        let json = """
        {"usage": {
          "rolling": {"status": "ok", "percent": 0, "resetsAt": "2026-12-30T15:03:48.000Z"},
          "weekly": {"status": "rate-limited", "percent": 100, "resetsAt": "2027-01-04T00:00:00.000Z"},
          "monthly": {"status": "ok", "percent": 18, "resetsAt": "2027-01-14T10:46:45.000Z"}
        }}
        """
        let snap = try OpenCodeGoProvider.parse(data: data(json))
        XCTAssertEqual(snap.windows.map(\.label), ["Session · 5h", "Week", "Month"])
        XCTAssertEqual(snap.windows.map(\.usedPercent), [0, 100, 18])
        XCTAssertNotNil(snap.windows[2].resetsAt)
    }

    func testPercentClamping() {
        let w = UsageWindow(label: "X", usedPercent: 140, resetsAt: nil)
        XCTAssertEqual(w.usedPercent, 100)
        XCTAssertEqual(w.clampedPercent, 100)
    }

    func testWingWidthForEnabledCounts() {
        // 38pt notch: padding = (38-24)/2 = 7 per side, so the gap around
        // every ring is uniform (2*7 slack) instead of the old fixed 2pt.
        XCTAssertEqual(NotchGeometry.wingWidth(forEnabledCount: 0, notchHeight: 38), 0)
        XCTAssertEqual(NotchGeometry.wingWidth(forEnabledCount: 1, notchHeight: 38), 38)
        XCTAssertEqual(NotchGeometry.wingWidth(forEnabledCount: 2, notchHeight: 38), 68)
        XCTAssertEqual(NotchGeometry.wingWidth(forEnabledCount: 3, notchHeight: 38), 98)
        // 32pt notch: padding shrinks to 4 per side.
        XCTAssertEqual(NotchGeometry.wingWidth(forEnabledCount: 1, notchHeight: 32), 32)
        XCTAssertEqual(NotchGeometry.wingWidth(forEnabledCount: 3, notchHeight: 32), 92)
        // Very short notches keep the 4pt minimum padding.
        XCTAssertEqual(NotchGeometry.wingWidth(forEnabledCount: 1, notchHeight: 20), 32)
    }

    func testCodexAuthParsing() throws {
        // Shape written by `codex login` (browser sign-in) in ~/.codex/auth.json.
        let json = """
        {"auth_mode": "chatgpt", "OPENAI_API_KEY": null,
         "tokens": {"access_token": "tok123", "account_id": "acct-9", "refresh_token": "r"},
         "last_refresh": "2026-12-31T00:00:00Z"}
        """
        let access = try XCTUnwrap(Credentials.parseCodexAuth(data(json)))
        XCTAssertEqual(access.token, "tok123")
        XCTAssertEqual(access.accountID, "acct-9")
        XCTAssertNil(access.expiresAt)
        // API-key-only Codex files have no tokens to reuse.
        XCTAssertNil(Credentials.parseCodexAuth(data(#"{"OPENAI_API_KEY": "sk-x"}"#)))
    }

    func testAuthDictMutationPreservesOtherProviders() {
        let original: [String: Any] = [
            "openai": ["type": "oauth", "access": "tok"],
            "opencode-go": ["type": "api", "key": "k1"],
            "anthropic": ["type": "api", "key": "k2"],
        ]
        // Sign out of ChatGPT removes only that entry.
        let signedOut = CredentialActions.mutated(original, key: "openai", entry: nil)
        XCTAssertNil(signedOut["openai"])
        XCTAssertEqual((signedOut["opencode-go"] as? [String: Any])?["key"] as? String, "k1")
        XCTAssertEqual((signedOut["anthropic"] as? [String: Any])?["key"] as? String, "k2")
        // Connecting Go replaces only the Go entry.
        let connected = CredentialActions.mutated(
            signedOut, key: "opencode-go", entry: ["type": "api", "key": "newkey"])
        XCTAssertEqual((connected["opencode-go"] as? [String: Any])?["key"] as? String, "newkey")
        XCTAssertEqual((connected["anthropic"] as? [String: Any])?["key"] as? String, "k2")
    }
}
