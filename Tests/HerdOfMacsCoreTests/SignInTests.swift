import XCTest
@testable import HerdOfMacsCore

final class SignInTests: TemporaryTest {
    let claudeJSON = #"{"loggedIn": true, "authMethod": "claude.ai", "loginExpiresAt": "2026-11-25T13:50:04.105Z", "email": "someone@example.com", "orgId": "org-123"}"#
    let claudeText = "Login method: Claude Max account\nEmail: someone@example.com\nSign-in ends: between 2026-11-22 and 2026-11-25 (2026-11-25T13:50:04.105Z)\n"

    func signIns(_ runner: RecordingRunner, now: String = "2026-11-16T00:00:00Z") -> SignIns {
        var signIns = SignIns(paths: paths, runner: runner, environment: [
            "HERDOFMACS_CLAUDE_BIN": "/stub/claude", "HERDOFMACS_CODEX_BIN": "/stub/codex",
            "CODEX_HOME": directory.appendingPathComponent("codex").path])
        signIns.now = SignIns.parseISO(now)!
        signIns.timeZone = TimeZone(identifier: "UTC")!
        return signIns
    }
    func claudeRunner(json: String? = nil, status: Int32 = 0) -> RecordingRunner {
        let runner = RecordingRunner()
        runner.respond = { [claudeJSON, claudeText] invocation in
            ProcessResult(status: status, output: invocation.arguments.last == "--json" ? json ?? claudeJSON : claudeText)
        }
        return runner
    }
    func writeCodexAuth(_ object: [String: Any]) throws {
        let file = directory.appendingPathComponent("codex/auth.json")
        try FileManager.default.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONSerialization.data(withJSONObject: object).write(to: file)
    }
    func jwt(exp: Double) throws -> String {
        let encode = { (data: Data) in data.base64EncodedString().replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_").replacingOccurrences(of: "=", with: "") }
        let payload = try JSONSerialization.data(withJSONObject: ["exp": exp, "email": "someone@example.com"])
        return encode(Data("{}".utf8)) + "." + encode(payload) + ".signature"
    }

    func testClaudeWarnsOnEarliestEndWithoutAccountDetails() {
        let runner = claudeRunner()
        let line = signIns(runner).claude()
        XCTAssertEqual(line, "⚠️ Signed in · Log in again between 2026-11-22 and 2026-11-25")
        XCTAssertFalse(line.contains("someone@") || line.contains("org-123"))
        XCTAssertEqual(runner.calls.map(\.executable), ["/stub/claude", "/stub/claude"])
        XCTAssertEqual(runner.calls.map(\.arguments), [["auth", "status", "--json"], ["auth", "status", "--text"]])
    }
    func testClaudeDoesNotWarnSevenDaysBeforeEarliestEnd() {
        XCTAssertEqual(signIns(claudeRunner(), now: "2026-11-15T08:00:00Z").claude(),
                       "✅ Signed in · Log in again between 2026-11-22 and 2026-11-25")
    }
    func testClaudeEndedSignedOutAndUnavailable() {
        XCTAssertEqual(signIns(claudeRunner(), now: "2026-11-26T00:00:00Z").claude(), "🔴 Expired 2026-11-25 · Run claude auth login")
        let rangeOnly = claudeRunner(json: #"{"loggedIn":true}"#)
        XCTAssertTrue(signIns(rangeOnly, now: "2026-11-26T00:00:00Z").claude().hasPrefix("🔴 Expired"))
        XCTAssertEqual(signIns(claudeRunner(json: #"{"loggedIn": false, "authMethod": "none", "loginExpiresAt": null}"#, status: 1)).claude(),
                       "🔴 Signed out · Run claude auth login")
        let missing = RecordingRunner()
        missing.respond = { _ in throw VitalsError("Required executable not found: claude") }
        XCTAssertEqual(signIns(missing).claude(), "⚠️ Status unavailable")
        XCTAssertEqual(signIns(claudeRunner(json: "not json")).claude(), "⚠️ Status unavailable")
    }
    func testCodexChatGPTReportsRenewalAndTokenExpiryWithoutTokens() throws {
        let access = try jwt(exp: SignIns.parseISO("2026-11-19T09:22:45Z")!.timeIntervalSince1970)
        try writeCodexAuth(["auth_mode": "chatgpt", "last_refresh": "2026-11-09T09:22:45.901199Z",
                            "tokens": ["id_token": "id-secret", "access_token": access, "refresh_token": "refresh-secret"]])
        let runner = RecordingRunner()
        runner.respond = { _ in ProcessResult(status: 0, output: "Logged in using ChatGPT\n") }
        let line = signIns(runner).codex(detail: true)
        XCTAssertEqual(line, "✅ Signed in · ChatGPT · Auto-renews · Renewed 2026-11-09 · Token valid until 2026-11-19")
        for secret in ["id-secret", "refresh-secret", access, "someone@"] { XCTAssertFalse(line.contains(secret)) }
        XCTAssertEqual(runner.calls.map(\.arguments), [["login", "status"]])
        let expiredToken = signIns(runner, now: "2026-11-20T00:00:00Z").codex(detail: true)
        XCTAssertTrue(expiredToken.hasPrefix("✅ Signed in"))
        XCTAssertTrue(expiredToken.hasSuffix("⚠️ Token expired 2026-11-19"))
    }
    func testCodexAPIKeySignedOutAndMissingFile() throws {
        let runner = RecordingRunner()
        runner.respond = { _ in ProcessResult(status: 0, output: "Logged in using an API key - sk-proj-***ABCDE\n") }
        try writeCodexAuth(["auth_mode": "apikey", "OPENAI_API_KEY": "sk-proj-secret"])
        let line = signIns(runner).codex()
        XCTAssertEqual(line, "✅ Signed in · API key")
        XCTAssertFalse(line.contains("sk-"))
        try FileManager.default.removeItem(at: directory.appendingPathComponent("codex/auth.json"))
        XCTAssertEqual(signIns(runner).codex(), "✅ Signed in · API key")
        runner.respond = { _ in ProcessResult(status: 1, output: "Not logged in\n") }
        XCTAssertEqual(signIns(runner).codex(), "🔴 Signed out · Run codex login")
        runner.respond = { _ in ProcessResult(status: 1, output: "Session expired") }
        XCTAssertEqual(signIns(runner).codex(), "🔴 Expired · Run codex login")
    }
}

final class CredentialKeyTests: TemporaryTest {
    let fpr = "C41AF82A4FD0D37728128F13D361C67AF1FD6C76"
    func colons(primary: String, sub: String, subValidity: String = "u") -> String {
        """
        tru::1:1794792697:1857864697:3:1:5
        pub:u:384:19:D361C67AF1FD6C76:1794792697:\(primary)::u:::scESC:::::nistp384:::0:
        fpr:::::::::\(fpr):
        uid:u::::1794792697::9794FA83::herdofmacs <admin@example.com>::::::::::0:
        sub:\(subValidity):384:18:9A298CDB7086CCDE:1794792697:\(sub):::::e:::::nistp384::
        """
    }
    func key(_ output: String, now: String = "2026-11-16T00:00:00Z") throws -> (CredentialKey, RecordingRunner) {
        let config = directory.appendingPathComponent("dsc/config")
        try FileManager.default.createDirectory(at: config.deletingLastPathComponent(), withIntermediateDirectories: true)
        try "vault:\n  - /v\nlogin:\n    fingerprint: \(fpr)\n    added_at: x\n".write(to: config, atomically: true, encoding: .utf8)
        let settings = try Settings.parse("telegram:\n  dotsecenv_config: ~/dsc/config\n  gpg_home: ~/gnupg\n")
        let runner = RecordingRunner()
        runner.respond = { _ in ProcessResult(status: 0, output: output) }
        return (CredentialKey(home: directory, settings: settings, runner: runner, now: SignIns.parseISO(now)!), runner)
    }

    func testReportsEarliestExpiryAndQueriesConfiguredKeyring() throws {
        // primary 2028-11-15, encryption subkey 2027-01-01
        let (check, runner) = try key(colons(primary: "1857864697", sub: "1798761600"))
        XCTAssertEqual(check.report(), "✅ Key expires 2027-01-01")
        XCTAssertNil(check.warning())
        XCTAssertEqual(runner.calls.first?.arguments, ["--homedir", directory.path + "/gnupg", "--batch", "--with-colons", "--fixed-list-mode", "--list-keys", fpr])
    }
    func testWarnsWithinThirtyDaysAndWhenExpired() throws {
        let soon = try key(colons(primary: "1857864697", sub: "1857864697"), now: "2028-11-01T00:00:00Z").0
        XCTAssertEqual(soon.warning(), "Telegram key C41AF82A…F1FD6C76 expires 2028-11-15 (in 14 days)")
        XCTAssertEqual(soon.report(), "⚠️ Key expires 2028-11-15")
        let expired = try key(colons(primary: "1857864697", sub: "1857864697"), now: "2028-12-01T00:00:00Z").0
        XCTAssertEqual(expired.report(), "🔴 Key expired 2028-11-15")
        XCTAssertEqual(expired.warning(), "Telegram key C41AF82A…F1FD6C76 expired 2028-11-15")
    }
    func testIgnoresRevokedSubkeysAndHandlesNoExpiry() throws {
        let check = try key(colons(primary: "", sub: "1798761600", subValidity: "r")).0
        XCTAssertEqual(check.report(), "✅ Key does not expire")
        XCTAssertNil(check.warning())
    }
    func testUnknownKeyIsReportedButNotAHealthWarning() throws {
        let check = try key("").0
        XCTAssertTrue(check.report().contains("expiry unavailable"))
        XCTAssertNil(check.warning())
    }
}

final class UpdateHeaderTests: XCTestCase {
    func testListsFailedStepsOnlyWhenThereAreAny() {
        XCTAssertEqual(CommandDispatcher.updateHeader(["started_at": .text("2026-11-16 01:30:06"), "ok_steps": .number(10), "failed_steps": .text(""), "dry_run": .number(1)], status: "OK"),
                       "Update — OK (dry run)\n2026-11-16 01:30:06\nSteps: 10 OK, none failed")
        XCTAssertEqual(CommandDispatcher.updateHeader(["started_at": .text("2026-11-16 02:11:08"), "ok_steps": .number(10), "failed_steps": .text("Brew Cask (ARM)"), "dry_run": .number(0)], status: "FAILED"),
                       "Update — FAILED\n2026-11-16 02:11:08\nSteps: 10 OK, 1 failed: Brew Cask (ARM)")
        XCTAssertEqual(CommandDispatcher.updateHeader(["started_at": .text("x"), "failed_steps": .null], status: "ERROR"), "Update — ERROR\nx")
    }
}
