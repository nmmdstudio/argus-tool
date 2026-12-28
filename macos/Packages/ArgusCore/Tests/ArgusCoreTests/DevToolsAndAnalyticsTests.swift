import ArgusCore
import Foundation
import Testing

// Coverage for the real Homebrew outdated-report parsing and the
// ActiveDevicePing delivery helper (opt-out, throttle, clock-jump, retry).
// Process execution and the HTTP transport are injected fakes — no real
// `brew` runs or network calls happen here.

@Suite
struct DevToolsAndAnalyticsTests {
    private let now = Date(timeIntervalSince1970: 1_700_000_000)
    private let endpoint = URL(string: "https://ping.example.com/v1/ping")!

    // MARK: - HomebrewChecker.parseOutdatedJSON

    @Test func parseFormulaeAndCasksSortedCaseInsensitively() throws {
        let json = """
        {
          "formulae": [
            { "name": "wget", "installed_versions": ["1.21.4"], "current_version": "1.25.0" },
            { "name": "git", "installed_versions": ["2.47.0"], "current_version": "2.48.0" }
          ],
          "casks": [
            { "name": "raycast", "installed_versions": ["1.80.0"], "current_version": "1.81.0" },
            { "name": "Alacritty", "installed_versions": ["0.14.0"], "current_version": "0.15.0" }
          ]
        }
        """
        let packages = try HomebrewChecker.parseOutdatedJSON(Data(json.utf8))

        // Case-insensitive name order: Alacritty, git, raycast, wget.
        #expect(packages.map(\.name) == ["Alacritty", "git", "raycast", "wget"])
        #expect(packages.map(\.isCask) == [true, false, true, false])
        #expect(packages.map(\.id) == ["cask:Alacritty", "formula:git", "cask:raycast", "formula:wget"])

        let ids = packages.map(\.id)
        #expect(Set(ids).count == ids.count, "package IDs must be unique")

        let git = try #require(packages.first { $0.name == "git" })
        #expect(git.installedVersion == "2.47.0")
        #expect(git.currentVersion == "2.48.0")
        #expect(!git.isCask)

        let raycast = try #require(packages.first { $0.name == "raycast" })
        #expect(raycast.installedVersion == "1.80.0")
        #expect(raycast.currentVersion == "1.81.0")
        #expect(raycast.isCask)
    }

    @Test func parseTieBreakFormulaBeforeCask() throws {
        let json = """
        {
          "formulae": [
            { "name": "foo", "installed_versions": ["1.0"], "current_version": "2.0" }
          ],
          "casks": [
            { "name": "Foo", "installed_versions": ["1.0"], "current_version": "2.0" }
          ]
        }
        """
        let packages = try HomebrewChecker.parseOutdatedJSON(Data(json.utf8))

        #expect(packages.count == 2)
        #expect(packages[0].id == "formula:foo")
        #expect(!packages[0].isCask)
        #expect(packages[1].id == "cask:Foo")
        #expect(packages[1].isCask)
    }

    @Test func parseAcceptsLegacyStringInstalledVersions() throws {
        let json = """
        {
          "formulae": [
            { "name": "git", "installed_versions": ["2.47.0"], "current_version": "2.48.0" }
          ],
          "casks": [
            { "name": "raycast", "installed_versions": "1.80.0", "current_version": "1.81.0" },
            { "name": "altstore", "installed_versions": ["1.6.0"], "current_version": "1.7.0" }
          ]
        }
        """
        let packages = try HomebrewChecker.parseOutdatedJSON(Data(json.utf8))

        #expect(packages.count == 3)
        let raycast = try #require(packages.first { $0.name == "raycast" })
        #expect(raycast.installedVersion == "1.80.0", "legacy single-String shape must decode")
        #expect(raycast.isCask)
        let altstore = try #require(packages.first { $0.name == "altstore" })
        #expect(altstore.installedVersion == "1.6.0", "array shape must still decode")
    }

    @Test func parseEmptyReportYieldsNoPackages() throws {
        let packages = try HomebrewChecker.parseOutdatedJSON(Data(#"{"formulae": [], "casks": []}"#.utf8))
        #expect(packages.isEmpty)
    }

    @Test func parseMalformedJSONThrowsInvalidOutput() {
        let inputs = [
            Data("this is not json".utf8), // syntax error
            Data(#"{"formulae": "nope"}"#.utf8), // valid JSON, wrong shape
            Data(#"{"formulae": [{"name": 42}], "casks": []}"#.utf8), // bad entry field type
        ]
        for data in inputs {
            do {
                _ = try HomebrewChecker.parseOutdatedJSON(data)
                Issue.record("Expected CheckError.invalidOutput for \(String(decoding: data, as: UTF8.self))")
            } catch let CheckError.invalidOutput(message) {
                #expect(!message.isEmpty)
            } catch {
                Issue.record("Expected CheckError.invalidOutput, got \(error)")
            }
        }
    }

    // MARK: - ActiveDevicePing.sendIfDue

    @Test func sendIfDueOptOutSkipsWithoutSending() async {
        let store = ConfigStore()
        await store.write(ActiveDevicePing.optOutKey, "true")
        let spy = SendSpy(steps: [.status(204)])

        let outcome = await runPing(store: store, spy: spy, endpoint: endpoint)

        #expect(outcome == .skippedOptOut)
        let attempts = await spy.attemptCount
        #expect(attempts == 0, "opt-out must never call send")
        let seededID = await store.read(ActiveDevicePing.installIDKey)
        #expect(seededID == nil, "opt-out returns before an install ID is minted")
    }

    @Test func sendIfDueNoEndpointSeedsInstallID() async {
        let store = ConfigStore()
        let spy = SendSpy(steps: [.status(204)])

        let outcome = await runPing(store: store, spy: spy, endpoint: nil)

        #expect(outcome == .skippedNoEndpoint)
        let seededID = await store.read(ActiveDevicePing.installIDKey)
        #expect(UUID(uuidString: seededID ?? "") != nil, "install_id must be seeded for later")
        let attempts = await spy.attemptCount
        #expect(attempts == 0)
        let lastPing = await store.read(ActiveDevicePing.lastPingMillisKey)
        #expect(lastPing == nil)
    }

    @Test func sendIfDueFirstLaunchMintsPersistsAndSends() async throws {
        let store = ConfigStore()
        let spy = SendSpy(steps: [.status(204)])

        let outcome = await runPing(store: store, spy: spy, endpoint: endpoint)

        guard case let .sent(id) = outcome else {
            Issue.record("Expected .sent, got \(outcome)")
            return
        }

        // install_id persisted, matching the returned ID.
        let storedID = await store.read(ActiveDevicePing.installIDKey)
        #expect(try #require(storedID) == id.uuidString)

        // Exactly one POST carrying the exact spec payload — nothing else.
        let attempts = await spy.attempts
        #expect(attempts.count == 1)
        let attempt = try #require(attempts.first)
        #expect(attempt.url == endpoint)
        let rawObject = try JSONSerialization.jsonObject(with: attempt.body)
        let object = try #require(rawObject as? [String: Any])
        #expect(Set(object.keys) == ["install_id", "platform"])
        #expect(object["install_id"] as? String == id.uuidString)
        #expect(object["platform"] as? String == "macos")

        // Throttle bookkeeping written with this launch's timestamp.
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)
        let lastPing = await store.read(ActiveDevicePing.lastPingMillisKey)
        #expect(lastPing == "\(nowMs)")
    }

    @Test func sendIfDueThrottledWithin24Hours() async {
        let store = ConfigStore()
        await store.write(ActiveDevicePing.installIDKey, UUID().uuidString)
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)
        await store.write(ActiveDevicePing.lastPingMillisKey, "\(nowMs - 3_600_000)") // 1h ago
        let spy = SendSpy(steps: [.status(204)])

        let outcome = await runPing(store: store, spy: spy, endpoint: endpoint)

        #expect(outcome == .skippedThrottled)
        let attempts = await spy.attemptCount
        #expect(attempts == 0, "throttled ping must not call send")
    }

    @Test func sendIfDueSendsAgainAfter24HoursWithSameInstallID() async throws {
        let store = ConfigStore()
        let installID = UUID()
        await store.write(ActiveDevicePing.installIDKey, installID.uuidString)
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)
        let throttleMs = Int64(ActiveDevicePing.throttleInterval * 1000)
        await store.write(ActiveDevicePing.lastPingMillisKey, "\(nowMs - throttleMs)") // exactly 24h ago
        let spy = SendSpy(steps: [.status(204)])

        let outcome = await runPing(store: store, spy: spy, endpoint: endpoint)

        guard case let .sent(id) = outcome else {
            Issue.record("Expected .sent, got \(outcome)")
            return
        }
        #expect(id == installID, "must reuse the persisted install ID")

        let attempts = await spy.attempts
        #expect(attempts.count == 1)
        let attempt = try #require(attempts.first)
        let rawObject = try JSONSerialization.jsonObject(with: attempt.body)
        let object = try #require(rawObject as? [String: Any])
        #expect(object["install_id"] as? String == installID.uuidString)

        let lastPing = await store.read(ActiveDevicePing.lastPingMillisKey)
        #expect(lastPing == "\(nowMs)", "successful ping must refresh the throttle timestamp")
    }

    @Test func sendIfDueNegativeClockJumpSkips() async {
        let store = ConfigStore()
        await store.write(ActiveDevicePing.installIDKey, UUID().uuidString)
        let nowMs = Int64(now.timeIntervalSince1970 * 1000)
        let futureMs = nowMs + 60_000 // stored ping is "in the future" — clock jumped back
        await store.write(ActiveDevicePing.lastPingMillisKey, "\(futureMs)")
        let spy = SendSpy(steps: [.status(204)])

        let outcome = await runPing(store: store, spy: spy, endpoint: endpoint)

        #expect(outcome == .skippedThrottled)
        let attempts = await spy.attemptCount
        #expect(attempts == 0, "clock-jump protection must not call send")
        let lastPing = await store.read(ActiveDevicePing.lastPingMillisKey)
        #expect(lastPing == "\(futureMs)", "bookkeeping must stay untouched")
    }

    @Test func sendIfDueRetriesOnceAfterHTTP500() async {
        let store = ConfigStore()
        let spy = SendSpy(steps: [.status(500), .status(204)])

        let outcome = await runPing(store: store, spy: spy, endpoint: endpoint)

        guard case .sent(_) = outcome else {
            Issue.record("Expected .sent after one retry, got \(outcome)")
            return
        }
        let attempts = await spy.attemptCount
        #expect(attempts == 2, "exactly one immediate retry")
        let lastPing = await store.read(ActiveDevicePing.lastPingMillisKey)
        #expect(lastPing != nil, "successful retry must record the ping time")
    }

    @Test func sendIfDueRetriesOnceAfterThrownError() async {
        let store = ConfigStore()
        let spy = SendSpy(steps: [.failure("network unreachable"), .status(204)])

        let outcome = await runPing(store: store, spy: spy, endpoint: endpoint)

        guard case .sent(_) = outcome else {
            Issue.record("Expected .sent after one retry, got \(outcome)")
            return
        }
        let attempts = await spy.attemptCount
        #expect(attempts == 2, "exactly one immediate retry")
    }

    @Test func sendIfDueDoubleFailureReturnsFailedWithoutRecording() async {
        let store = ConfigStore()
        let spy = SendSpy(steps: [.status(500), .status(503)])

        let outcome = await runPing(store: store, spy: spy, endpoint: endpoint)

        guard case let .failed(reason) = outcome else {
            Issue.record("Expected .failed, got \(outcome)")
            return
        }
        #expect(!reason.isEmpty)
        let attempts = await spy.attemptCount
        #expect(attempts == 2, "initial attempt plus exactly one retry")
        let lastPing = await store.read(ActiveDevicePing.lastPingMillisKey)
        #expect(lastPing == nil, "failed pings must not update the throttle timestamp")
    }

    @Test func sendIfDueDoubleThrownErrorReturnsFailed() async {
        let store = ConfigStore()
        let spy = SendSpy(steps: [.failure("boom"), .failure("boom again")])

        let outcome = await runPing(store: store, spy: spy, endpoint: endpoint)

        guard case let .failed(reason) = outcome else {
            Issue.record("Expected .failed, got \(outcome)")
            return
        }
        #expect(reason.contains("boom again"), "last failure reason must be reported")
        let attempts = await spy.attemptCount
        #expect(attempts == 2)
        let lastPing = await store.read(ActiveDevicePing.lastPingMillisKey)
        #expect(lastPing == nil)
    }

    // MARK: - Helpers

    /// Runs `sendIfDue` against the in-memory config store and send spy,
    /// always injecting the spy transport so no real network call is made.
    private func runPing(
        store: ConfigStore,
        spy: SendSpy,
        endpoint: URL?,
        platform: ActiveDevicePing.Platform = .macOS
    ) async -> ActiveDevicePing.PingOutcome {
        await ActiveDevicePing.sendIfDue(
            endpoint: endpoint,
            platform: platform,
            now: now,
            readConfig: { key in await store.read(key) },
            writeConfig: { key, value in await store.write(key, value) },
            send: { url, body in try await spy.send(url: url, body: body) }
        )
    }
}

// MARK: - Test doubles

/// In-memory stand-in for the `app_config` key/value store.
private actor ConfigStore {
    private var values: [String: String] = [:]

    func read(_ key: String) -> String? {
        values[key]
    }

    func write(_ key: String, _ value: String) {
        values[key] = value
    }
}

private struct RecordedAttempt: Sendable {
    let url: URL
    let body: Data
}

private struct StubSendError: Error, CustomStringConvertible {
    let description: String
}

/// Scripted transport: records every attempt, then replays the scripted
/// steps (HTTP status codes or thrown errors) in order. Defaults to 204
/// once the script is exhausted.
private actor SendSpy {
    enum Step: Sendable {
        case status(Int)
        case failure(String)
    }

    private var steps: [Step]
    private(set) var attempts: [RecordedAttempt] = []

    init(steps: [Step]) {
        self.steps = steps
    }

    var attemptCount: Int {
        attempts.count
    }

    func send(url: URL, body: Data) async throws -> Int {
        attempts.append(RecordedAttempt(url: url, body: body))
        guard !steps.isEmpty else {
            return 204
        }
        switch steps.removeFirst() {
        case let .status(code):
            return code
        case let .failure(message):
            throw StubSendError(description: message)
        }
    }
}
