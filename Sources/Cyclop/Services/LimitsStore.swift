import Foundation

/// What is left of the subscription limits: Claude, Codex, Command Code and
/// Antigravity.
///
/// - Claude: `GET api.anthropic.com/api/oauth/usage`, the endpoint behind
///   Claude Code's `/usage`, authorised with the token Claude Code keeps in the
///   Keychain. Undocumented, and the one grey-zone read in the app — so it is
///   kept as quiet as it can be: only while the tab is open, at most once every
///   five minutes, backing off on 429. The token is only ever read, never
///   refreshed: refresh tokens are single-use, and rotating one here would sign
///   Claude Code out. An expired token waits for Claude Code to renew it.
///   The status line file (`Scripts/claude-statusline.sh`) stays as a second
///   source for when the endpoint is unavailable; the newer of the two wins.
/// - Codex: `codex app-server` answers `account/rateLimits/read` over JSON-RPC
///   on stdin/stdout — the same call Codex's own `/status` makes.
/// - Antigravity: `agy -p /usage --output-format json`, the CLI's own quota
///   screen. It answers without starting a conversation or spending tokens,
///   and Cyclop never touches the Google sign-in.
///
/// Nothing runs while the tab is not on screen: the store refreshes when the
/// tab is opened and once a minute while it stays open.
@MainActor
final class LimitsStore: ObservableObject {
    struct Window: Equatable {
        let usedPercent: Double
        let resetsAt: Date?

        var remainingPercent: Int { Int((100 - usedPercent).rounded()).clamped(0, 100) }

        /// A window whose reset time has passed is full again, whatever the
        /// last snapshot said.
        func current(at now: Date) -> Window {
            guard let resetsAt, resetsAt <= now else { return self }
            return Window(usedPercent: 0, resetsAt: nil)
        }
    }

    struct Snapshot: Equatable {
        var session: Window?
        var week: Window?
        var plan: String?
        var updatedAt: Date?
        var failure: String?
        /// Credit balance for services that bill in money (Command Code).
        var balance: String?
        var renews: Date?
    }

    /// Antigravity keeps two pools, each with its own 5-hour and weekly window:
    /// Gemini models, and the Claude and GPT models it resells.
    struct Pools: Equatable {
        var gemini = Snapshot()
        var thirdParty = Snapshot()
        var updatedAt: Date?
        var failure: String?
    }

    @Published private(set) var antigravity = Pools()
    @Published private(set) var isLoadingAntigravity = false
    @Published private(set) var claude = Snapshot()
    @Published private(set) var codex = Snapshot()
    @Published private(set) var commandCode = Snapshot()
    @Published private(set) var isLoadingCodex = false
    @Published private(set) var now = Date()

    static let claudeFileName = "claude-limits.json"

    private var enabled = false
    private var active = false
    private var timer: Timer?
    private var codexProcess: Process?
    private var codexBuffer = Data()
    private var codexNextAttempt = Date.distantPast
    private var codexBackoff: TimeInterval = 0
    private var commandCodeLoading = false
    private var commandCodeNextAttempt = Date.distantPast
    private var commandCodeBackoff: TimeInterval = 0
    private var antigravityNextAttempt = Date.distantPast
    private var antigravityBackoff: TimeInterval = 0
    private var antigravityOutdated = false

    /// The two Claude sources, kept apart and combined into `claude`.
    private var claudeFromAPI = Snapshot()
    private var claudeFromFile = Snapshot()
    private var claudeLoading = false
    private var claudeNextAttempt = Date.distantPast
    private var claudeBackoff: TimeInterval = 0
    private var claudeRateLimitedUntil = Date.distantPast

    private let refreshInterval: TimeInterval = 60
    private let claudeInterval: TimeInterval = 5 * 60
    private let antigravityInterval: TimeInterval = 5 * 60
    /// Minimum cooldown before retrying a transient failure when the user
    /// reopens the tab, so a quick hover-out/hover-in after VPN/network
    /// recovery refreshes immediately without hammering on every frame.
    private let failureReopenCooldown: TimeInterval = 10
    private var lastFailureAt: [String: Date] = [:]
    private let codexTimeout: Duration = .seconds(20)

    private let session: URLSession = {
        let config = URLSessionConfiguration.ephemeral
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.timeoutIntervalForRequest = 20
        return URLSession(configuration: config)
    }()

    func start() { enabled = true }

    func stop() {
        enabled = false
        setActive(false)
        finishCodex(nil)
    }

    /// True while the tab is on screen in an open panel.
    func setActive(_ value: Bool) {
        let value = value && enabled
        guard value != active else { return }
        active = value
        timer?.invalidate()
        timer = nil
        guard active else { return }
        refresh(reopened: true)
        let timer = Timer(timeInterval: refreshInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated { self?.refresh(force: true) }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    /// Manual retry triggered from the UI: clears transient backoffs and
    /// re-queries every provider that is not rate-limited or outdated.
    func retryNow() {
        now = Date()
        if now >= claudeRateLimitedUntil {
            claudeNextAttempt = .distantPast
            claudeBackoff = 0
        }
        codexNextAttempt = .distantPast
        codexBackoff = 0
        commandCodeNextAttempt = .distantPast
        commandCodeBackoff = 0
        if !antigravityOutdated {
            antigravityNextAttempt = .distantPast
            antigravityBackoff = 0
        }
        lastFailureAt.removeAll()
        refresh(force: true)
    }

    private func canRetryFailed(_ key: String) -> Bool {
        guard let failedAt = lastFailureAt[key] else { return false }
        return now.timeIntervalSince(failedAt) >= failureReopenCooldown
    }

    func refresh(force: Bool = false, reopened: Bool = false) {
        now = Date()
        readClaudeFile()
        let retryClaude = reopened && claudeFromAPI.failure != nil && now >= claudeRateLimitedUntil && canRetryFailed("claude")
        if now >= claudeNextAttempt || retryClaude { fetchClaude() }

        let retryCodex = reopened && codex.failure != nil && canRetryFailed("codex")
        if force || now >= codexNextAttempt || retryCodex { fetchCodex() }

        let retryCC = reopened && commandCode.failure != nil && canRetryFailed("commandCode")
        if now >= commandCodeNextAttempt || retryCC { fetchCommandCode() }

        let retryAG = reopened && antigravity.failure != nil && !antigravityOutdated && canRetryFailed("antigravity")
        if now >= antigravityNextAttempt || retryAG { fetchAntigravity() }
    }

    // MARK: - Claude

    /// The newer source with numbers in it; a failure from the endpoint rides
    /// along so a stale figure is not mistaken for a live one.
    private func publishClaude() {
        let candidates = [claudeFromAPI, claudeFromFile].filter { $0.session != nil || $0.week != nil }
        if var best = candidates.max(by: { ($0.updatedAt ?? .distantPast) < ($1.updatedAt ?? .distantPast) }) {
            best.failure = claudeFromAPI.failure
            claude = best
        } else {
            claude = Snapshot(
                failure: claudeFromAPI.failure
                    ?? (claudeLoading ? nil : localized("Appears after a reply in Claude Code"))
            )
        }
    }

    private func readClaudeFile() {
        defer { publishClaude() }
        let url = Support.file(Self.claudeFileName)
        guard let data = try? Data(contentsOf: url),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            claudeFromFile = Snapshot()
            return
        }
        let limits = root["rate_limits"] as? [String: Any] ?? [:]
        func window(_ key: String) -> Window? {
            guard let item = limits[key] as? [String: Any],
                  let used = (item["used_percentage"] as? NSNumber)?.doubleValue
            else { return nil }
            let reset = (item["resets_at"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
            return Window(usedPercent: used, resetsAt: reset)
        }
        let updated = (root["updated_at"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
        claudeFromFile = Snapshot(session: window("five_hour"), week: window("seven_day"), updatedAt: updated)
    }

    private enum ClaudeResult: Sendable {
        case data(Data)
        case signedOut
        /// The sign-in itself has run out, not just the hour-long token: the
        /// refresh token is past its date, and no amount of using Claude Code
        /// renews it. Only a fresh `/login` does.
        case loggedOut
        case rateLimited(retryAfter: TimeInterval?)
        case failed
    }

    private func fetchClaude() {
        guard !claudeLoading else { return }
        claudeLoading = true
        claudeNextAttempt = Date().addingTimeInterval(claudeInterval)
        // The file was published a moment ago with loading still false; say
        // again, so "appears after a reply" does not stand in for a request
        // that is already on its way.
        publishClaude()
        Task { [session] in
            let result = await Self.requestClaudeUsage(session: session)
            self.claudeLoading = false
            self.handleClaude(result)
        }
    }

    private func handleClaude(_ result: ClaudeResult) {
        switch result {
        case .data(let data):
            if let snapshot = Self.parseClaudeUsage(data) {
                claudeFromAPI = snapshot
                claudeBackoff = 0
                claudeRateLimitedUntil = .distantPast
                lastFailureAt["claude"] = nil
            } else {
                claudeFromAPI.failure = localized("Unexpected answer from Claude")
                lastFailureAt["claude"] = Date()
            }
        case .signedOut:
            claudeFromAPI.failure = localized("Open Claude Code to renew sign-in")
            lastFailureAt["claude"] = Date()
        case .loggedOut:
            claudeFromAPI.failure = localized("Sign in again: run claude in Terminal, then /login")
            lastFailureAt["claude"] = Date()
        case .rateLimited(let retryAfter):
            claudeBackoff = min(max(claudeBackoff * 2, claudeInterval), 30 * 60)
            let wait = max(retryAfter ?? 0, claudeBackoff)
            claudeRateLimitedUntil = Date().addingTimeInterval(wait)
            claudeNextAttempt = claudeRateLimitedUntil
            claudeFromAPI.failure = localized("Claude asked to wait, retrying later")
        case .failed:
            claudeBackoff = min(max(claudeBackoff * 2, 30), claudeInterval)
            claudeNextAttempt = Date().addingTimeInterval(claudeBackoff)
            claudeFromAPI.failure = localized("Claude did not answer")
            lastFailureAt["claude"] = Date()
        }
        publishClaude()
    }

    /// Off the main actor: `security` and the request both block for a while.
    /// The token lives only inside this function.
    private nonisolated static func requestClaudeUsage(session: URLSession) async -> ClaudeResult {
        let token: String
        switch await readClaudeToken() {
        case .token(let value): token = value
        case .missing: return .signedOut
        case .loggedOut: return .loggedOut
        case .unavailable: return .failed
        }
        var request = URLRequest(url: URL(string: "https://api.anthropic.com/api/oauth/usage")!)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.setValue("Cyclop", forHTTPHeaderField: "User-Agent")
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse
        else { return .failed }
        switch http.statusCode {
        case 200: return .data(data)
        case 401, 403: return .signedOut
        case 429:
            let retry = http.value(forHTTPHeaderField: "Retry-After").flatMap(TimeInterval.init)
            return .rateLimited(retryAfter: retry)
        default: return .failed
        }
    }

    /// A token missing or about to expire is `.missing` — Claude Code will put
    /// a fresh one there. A keychain that did not answer is `.unavailable`.
    private enum TokenRead: Sendable {
        case token(String)
        case missing
        /// Claude Code in the Terminal is signed out. The Code tab of the
        /// desktop app signs in on its own and never writes here, so having
        /// that open does not bring this back.
        case loggedOut
        case unavailable
    }

    /// Through `/usr/bin/security` rather than `SecItemCopyMatching`: Claude
    /// Code stores the item with that tool, so the tool is already on its access
    /// list and no dialog appears — while Cyclop itself, re-signed ad hoc on
    /// every build, would be asked about again after each one.
    ///
    private nonisolated static func readClaudeToken() async -> TokenRead {
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        task.arguments = ["find-generic-password", "-s", "Claude Code-credentials", "-w"]
        let output = Pipe()
        task.standardOutput = output
        task.standardError = FileHandle.nullDevice
        do { try task.run() } catch { return .unavailable }
        // A locked keychain puts up an unlock dialog and `security` waits on it
        // for as long as it stays open. Without a deadline the read below would
        // never return, and the Claude column would stop updating for good.
        DispatchQueue.global().asyncAfter(deadline: .now() + 15) {
            if task.isRunning { task.terminate() }
        }
        let data = output.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        // 44 is errSecItemNotFound: Claude Code has never signed in here.
        if task.terminationReason == .exit, task.terminationStatus == 44 { return .missing }
        guard task.terminationReason == .exit, task.terminationStatus == 0,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else { return .unavailable }
        guard let oauth = root["claudeAiOauth"] as? [String: Any] else { return .missing }
        if let refreshExpires = (oauth["refreshTokenExpiresAt"] as? NSNumber)?.doubleValue,
           Date(timeIntervalSince1970: refreshExpires / 1000) < Date() {
            return .loggedOut
        }
        guard let token = oauth["accessToken"] as? String, !token.isEmpty else { return .missing }
        if let expires = (oauth["expiresAt"] as? NSNumber)?.doubleValue,
           Date(timeIntervalSince1970: expires / 1000) < Date().addingTimeInterval(60) {
            return .missing
        }
        return .token(token)
    }

    /// Reads the `limits` list when present — the newer shape — and the flat
    /// `five_hour` / `seven_day` objects otherwise.
    private static func parseClaudeUsage(_ data: Data) -> Snapshot? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        var session: Window?
        var week: Window?
        if let limits = root["limits"] as? [[String: Any]] {
            for item in limits {
                guard let percent = (item["percent"] as? NSNumber)?.doubleValue else { continue }
                let window = Window(usedPercent: percent, resetsAt: date(item["resets_at"]))
                switch item["kind"] as? String {
                case "session": session = window
                case "weekly_all": week = window
                default: break
                }
            }
        }
        func flat(_ key: String) -> Window? {
            guard let item = root[key] as? [String: Any],
                  let used = (item["utilization"] as? NSNumber)?.doubleValue
            else { return nil }
            return Window(usedPercent: used, resetsAt: date(item["resets_at"]))
        }
        session = session ?? flat("five_hour")
        week = week ?? flat("seven_day")
        guard session != nil || week != nil else { return nil }
        return Snapshot(session: session, week: week, updatedAt: Date())
    }

    /// ISO 8601 with microseconds, which `ISO8601DateFormatter` will not take:
    /// the fraction is dropped, a second is precise enough for a countdown.
    private nonisolated static func date(_ value: Any?) -> Date? {
        guard var text = value as? String else { return nil }
        if let dot = text.firstIndex(of: "."),
           let zone = text[dot...].firstIndex(where: { $0 == "+" || $0 == "-" || $0 == "Z" }) {
            text.removeSubrange(dot..<zone)
        }
        return ISO8601DateFormatter().date(from: text)
    }

    /// "prolite" -> "Pro Lite", "plus" -> "Plus".
    private static func planName(_ raw: String?) -> String? {
        guard let raw, !raw.isEmpty else { return nil }
        let known = ["prolite": "Pro Lite", "pro": "Pro", "plus": "Plus", "free": "Free",
                     "team": "Team", "business": "Business", "enterprise": "Enterprise", "edu": "Edu"]
        return known[raw.lowercased()] ?? raw.capitalized
    }

    // MARK: - Command Code

    /// `api.commandcode.ai/alpha/billing/*` with the key `cmd login` keeps in
    /// `~/.commandcode/auth.json` — the same calls the CLI's `/usage` makes.
    /// The key is only read here and never leaves the request header.
    private func fetchCommandCode() {
        guard !commandCodeLoading else { return }
        let file = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".commandcode/auth.json")
        guard FileManager.default.fileExists(atPath: file.path) else {
            commandCode = Snapshot(failure: localized("Command Code is not installed"))
            commandCodeNextAttempt = Date().addingTimeInterval(claudeInterval)
            lastFailureAt["commandCode"] = nil
            return
        }
        commandCodeLoading = true
        commandCodeNextAttempt = Date().addingTimeInterval(claudeInterval)
        Task { [session] in
            let snapshot = await Self.requestCommandCode(session: session, file: file)
            self.commandCodeLoading = false
            // A failure keeps the last good numbers and only adds the message.
            if let failure = snapshot.failure {
                self.commandCodeBackoff = min(max(self.commandCodeBackoff * 2, 30), self.claudeInterval)
                self.commandCodeNextAttempt = Date().addingTimeInterval(self.commandCodeBackoff)
                self.lastFailureAt["commandCode"] = Date()
                if self.commandCode.updatedAt != nil {
                    self.commandCode.failure = failure
                } else {
                    self.commandCode = snapshot
                }
            } else {
                self.commandCodeBackoff = 0
                self.commandCodeNextAttempt = Date().addingTimeInterval(self.claudeInterval)
                self.lastFailureAt["commandCode"] = nil
                self.commandCode = snapshot
            }
        }
    }

    private nonisolated static func requestCommandCode(session: URLSession, file: URL) async -> Snapshot {
        guard let data = try? Data(contentsOf: file),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let key = root["apiKey"] as? String, !key.isEmpty
        else { return Snapshot(failure: localized("Sign in again: run cmd login")) }

        func get(_ path: String) async -> (Int, [String: Any])? {
            var request = URLRequest(url: URL(string: "https://api.commandcode.ai" + path)!)
            request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
            request.setValue("Cyclop", forHTTPHeaderField: "User-Agent")
            guard let (body, response) = try? await session.data(for: request),
                  let http = response as? HTTPURLResponse
            else { return nil }
            return (http.statusCode, (try? JSONSerialization.jsonObject(with: body) as? [String: Any]) ?? [:])
        }
        guard let (status, credits) = await get("/alpha/billing/credits") else {
            return Snapshot(failure: localized("Command Code did not answer"))
        }
        if status == 401 || status == 403 { return Snapshot(failure: localized("Sign in again: run cmd login")) }
        guard status == 200 else { return Snapshot(failure: localized("Command Code did not answer")) }

        let c = credits["credits"] as? [String: Any] ?? [:]
        let money = ["monthlyCredits", "purchasedCredits", "freeCredits"]
            .reduce(0.0) { $0 + ((c[$1] as? NSNumber)?.doubleValue ?? 0) }
        var snapshot = Snapshot(updatedAt: Date())
        snapshot.balance = String(format: "$%.2f", money)

        // Rolling windows, when the plan has them. The key names are the CLI's
        // (`fiveHour`, `weekly`); the value shape is read leniently.
        if let limits = (credits["windowLimits"] ?? c["windowLimits"]) as? [String: Any] {
            func window(_ item: Any?) -> Window? {
                guard let item = item as? [String: Any] else { return nil }
                func number(_ keys: [String]) -> Double? {
                    keys.compactMap { (item[$0] as? NSNumber)?.doubleValue }.first
                }
                var used = number(["usedPercent", "percent", "utilization", "usagePercent"])
                if used == nil, let spent = number(["used", "usedCredits"]),
                   let cap = number(["limit", "cap", "total"]), cap > 0 {
                    used = spent / cap * 100
                }
                guard let used else { return nil }
                var reset: Date?
                for key in ["resetsAt", "resetAt", "reset", "resetsAtMs"] {
                    if let n = (item[key] as? NSNumber)?.doubleValue {
                        reset = Date(timeIntervalSince1970: n > 1e11 ? n / 1000 : n)
                    } else if let text = item[key] as? String {
                        reset = date(text)
                    }
                    if reset != nil { break }
                }
                return Window(usedPercent: used, resetsAt: reset)
            }
            snapshot.session = window(limits["fiveHour"])
            snapshot.week = window(limits["weekly"])
        }

        if let (code, sub) = await get("/alpha/billing/subscriptions"), code == 200,
           let data = sub["data"] as? [String: Any] {
            snapshot.plan = planLabel(data["planId"] as? String)
            snapshot.renews = (data["currentPeriodEnd"] as? String).flatMap(date)
        }
        return snapshot
    }

    private nonisolated static func planLabel(_ id: String?) -> String? {
        guard let id = id?.lowercased() else { return nil }
        let names = ["individual-go": "Go", "individual-goat": "GOAT", "individual-pro": "Pro",
                     "individual-max": "Max", "individual-ultra": "Ultra",
                     "individual-provider": "Provider", "teams-pro": "Team Pro"]
        return names.first(where: { id.hasPrefix($0.key) })?.value
    }

    // MARK: - Antigravity

    private static let antigravityCandidates: [String] = {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return ["/opt/homebrew/bin/agy", "/usr/local/bin/agy", "\(home)/.local/bin/agy"]
    }()

    private enum AntigravityResult: Sendable {
        case data(Data)
        case failed
    }

    private func fetchAntigravity() {
        guard !isLoadingAntigravity else { return }
        guard let path = Self.antigravityCandidates.first(where: FileManager.default.isExecutableFile) else {
            antigravity = Pools(failure: localized("Antigravity CLI not found"))
            antigravityNextAttempt = Date().addingTimeInterval(antigravityInterval)
            return
        }
        isLoadingAntigravity = true
        antigravityNextAttempt = Date().addingTimeInterval(antigravityInterval)
        let folder = Support.directory("antigravity")
        Task {
            let result = await Self.runAntigravityUsage(path: path, folder: folder)
            self.isLoadingAntigravity = false
            self.handleAntigravity(result)
        }
    }

    private func handleAntigravity(_ result: AntigravityResult) {
        guard case .data(let data) = result,
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            // The last good numbers stay; only the message is added.
            // Transient network/VPN blips recover quickly with progressive backoff
            // instead of locking out for 30 minutes on the first hiccup.
            antigravity.failure = localized("Antigravity did not answer, check agy in Terminal")
            antigravityBackoff = min(max(antigravityBackoff * 2, 60), 15 * 60)
            antigravityNextAttempt = Date().addingTimeInterval(antigravityBackoff)
            lastFailureAt["antigravity"] = Date()
            return
        }
        guard let pools = Self.parseAntigravity(root) else {
            // An answer without the quota block means this `agy` took
            // "/usage" for a prompt. Asking again would spend quota, so not
            // until Cyclop is restarted.
            antigravity.failure = localized("Update Antigravity CLI: run agy update")
            antigravityOutdated = true
            antigravityNextAttempt = .distantFuture
            lastFailureAt["antigravity"] = nil
            return
        }
        antigravityBackoff = 0
        antigravityNextAttempt = Date().addingTimeInterval(antigravityInterval)
        lastFailureAt["antigravity"] = nil
        antigravity = pools
    }

    private static func parseAntigravity(_ root: [String: Any]) -> Pools? {
        guard let command = root["command"] as? [String: Any],
              command["name"] as? String == "usage",
              let data = command["data"] as? [String: Any],
              let groups = data["groups"] as? [[String: Any]]
        else { return nil }
        let updated = Date()
        var pools = Pools(updatedAt: updated)
        for bucket in groups.flatMap({ $0["buckets"] as? [[String: Any]] ?? [] }) {
            guard let id = bucket["id"] as? String,
                  let remaining = (bucket["remaining_fraction"] as? NSNumber)?.doubleValue
            else { continue }
            // An untouched window reports 1970 as its reset: it has none.
            let reset = (bucket["reset_time"] as? String)
                .flatMap(date)
                .flatMap { $0.timeIntervalSince1970 > 86_400 ? $0 : nil }
            let window = Window(usedPercent: (1 - remaining) * 100, resetsAt: reset)
            let pool: WritableKeyPath<Pools, Snapshot>
            if id.hasPrefix("gemini-") { pool = \.gemini }
            else if id.hasPrefix("3p-") { pool = \.thirdParty }
            else { continue }
            if id.hasSuffix("-5h") { pools[keyPath: pool].session = window }
            if id.hasSuffix("-weekly") { pools[keyPath: pool].week = window }
            pools[keyPath: pool].updatedAt = updated
        }
        guard pools.gemini.updatedAt != nil || pools.thirdParty.updatedAt != nil else { return nil }
        return pools
    }

    private nonisolated static func runAntigravityUsage(path: String, folder: URL) async -> AntigravityResult {
        await withCheckedContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                let task = Process()
                task.executableURL = URL(fileURLWithPath: path)
                // One log file, overwritten: by default every run leaves a new
                // one in the CLI's own folder.
                task.arguments = [
                    "-p", "/usage", "--output-format", "json", "--print-timeout", "25s",
                    "--log-file", folder.appendingPathComponent("agy.log").path,
                ]
                task.currentDirectoryURL = folder
                var environment = ProcessInfo.processInfo.environment
                let extra = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
                environment["PATH"] = environment["PATH"].map { "\(extra):\($0)" } ?? extra
                task.environment = environment
                let output = Pipe()
                task.standardOutput = output
                task.standardInput = FileHandle.nullDevice
                task.standardError = FileHandle.nullDevice
                do {
                    try task.run()
                } catch {
                    continuation.resume(returning: .failed)
                    return
                }
                let deadline = DispatchWorkItem { if task.isRunning { task.terminate() } }
                DispatchQueue.global().asyncAfter(deadline: .now() + 35, execute: deadline)
                let data = output.fileHandleForReading.readDataToEndOfFile()
                task.waitUntilExit()
                deadline.cancel()
                continuation.resume(returning: task.terminationStatus == 0 ? .data(data) : .failed)
            }
        }
    }

    // MARK: - Codex

    /// Where Homebrew and npm put it. A GUI app starts with a bare PATH, so
    /// `/usr/bin/env codex` would find nothing.
    private static let codexCandidates: [String] = {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        return [
            "/opt/homebrew/bin/codex",
            "/usr/local/bin/codex",
            "\(home)/.local/bin/codex",
            "\(home)/.npm-global/bin/codex",
            "\(home)/.bun/bin/codex",
        ]
    }()

    private func fetchCodex() {
        guard codexProcess == nil else { return }
        guard let path = Self.codexCandidates.first(where: FileManager.default.isExecutableFile) else {
            codex = Snapshot(failure: localized("Codex CLI not found"))
            return
        }

        let task = Process()
        task.executableURL = URL(fileURLWithPath: path)
        task.arguments = ["app-server"]
        var environment = ProcessInfo.processInfo.environment
        let extra = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin"
        environment["PATH"] = environment["PATH"].map { "\(extra):\($0)" } ?? extra
        task.environment = environment

        let output = Pipe()
        let input = Pipe()
        task.standardOutput = output
        task.standardInput = input
        task.standardError = FileHandle.nullDevice

        output.fileHandleForReading.readabilityHandler = { [weak self] handle in
            let chunk = handle.availableData
            // At end of file the handler keeps firing with empty data until it
            // is removed — hundreds of thousands of times a second.
            guard !chunk.isEmpty else {
                handle.readabilityHandler = nil
                return
            }
            Task { @MainActor in self?.consumeCodex(chunk) }
        }
        task.terminationHandler = { [weak self] _ in
            Task { @MainActor in
                guard let self, self.codexProcess === task else { return }
                self.finishCodex(localized("Codex did not answer"))
            }
        }

        do {
            try task.run()
        } catch {
            codex.failure = localized("Codex did not answer")
            return
        }
        codexProcess = task
        codexBuffer = Data()
        isLoadingCodex = true

        // Stdin stays open: closing it tells the server to quit before it has
        // answered. The process is terminated once the reply is in.
        let requests = [
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientInfo":{"name":"cyclop","version":"1"}}}"#,
            #"{"jsonrpc":"2.0","method":"initialized"}"#,
            #"{"jsonrpc":"2.0","id":2,"method":"account/rateLimits/read"}"#,
        ]
        // The throwing variant: a server that quit during start-up would make
        // the old `write(_:)` raise an exception and take the app down with it.
        do {
            try input.fileHandleForWriting.write(contentsOf: Data((requests.joined(separator: "\n") + "\n").utf8))
        } catch {
            finishCodex(localized("Codex did not answer"))
            return
        }

        Task { [weak self, codexTimeout] in
            try? await Task.sleep(for: codexTimeout)
            guard let self, self.codexProcess === task else { return }
            self.finishCodex(localized("Codex did not answer"))
        }
    }

    private func consumeCodex(_ chunk: Data) {
        guard codexProcess != nil else { return }
        codexBuffer.append(chunk)
        while let newline = codexBuffer.firstIndex(of: 0x0A) {
            let line = codexBuffer[codexBuffer.startIndex..<newline]
            codexBuffer.removeSubrange(codexBuffer.startIndex...newline)
            guard let message = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  (message["id"] as? NSNumber)?.intValue == 2
            else { continue }

            if let error = message["error"] as? [String: Any] {
                finishCodex(error["message"] as? String ?? localized("Codex did not answer"))
                return
            }
            let result = message["result"] as? [String: Any] ?? [:]
            let limits = result["rateLimits"] as? [String: Any] ?? [:]
            // Which window is which comes from its length, not its position:
            // some plans report only the weekly window as "primary".
            var session: Window?
            var week: Window?
            for key in ["primary", "secondary"] {
                guard let item = limits[key] as? [String: Any],
                      let used = (item["usedPercent"] as? NSNumber)?.doubleValue
                else { continue }
                let reset = (item["resetsAt"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
                let window = Window(usedPercent: used, resetsAt: reset)
                let minutes = (item["windowDurationMins"] as? NSNumber)?.intValue
                    ?? (key == "primary" ? 300 : 10080)
                if minutes >= 24 * 60 { week = week ?? window } else { session = session ?? window }
            }
            codex = Snapshot(
                session: session,
                week: week,
                plan: Self.planName(limits["planType"] as? String),
                updatedAt: Date()
            )
            codexBackoff = 0
            codexNextAttempt = Date().addingTimeInterval(refreshInterval)
            lastFailureAt["codex"] = nil
            finishCodex(nil)
            return
        }
    }

    /// Ends the running request. A failure keeps the last good numbers on
    /// screen and only adds the message.
    private func finishCodex(_ failure: String?) {
        guard let task = codexProcess else { return }
        codexProcess = nil
        (task.standardOutput as? Pipe)?.fileHandleForReading.readabilityHandler = nil
        if task.isRunning { task.terminate() }
        isLoadingCodex = false
        if let failure {
            codex.failure = failure
            codexBackoff = min(max(codexBackoff * 2, 15), refreshInterval)
            codexNextAttempt = Date().addingTimeInterval(codexBackoff)
            lastFailureAt["codex"] = Date()
        }
    }
}

private extension Int {
    func clamped(_ lower: Int, _ upper: Int) -> Int { Swift.min(Swift.max(self, lower), upper) }
}
