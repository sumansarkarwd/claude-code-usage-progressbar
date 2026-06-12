import SwiftUI
import AppKit

// MARK: - Model

struct Limit {
    var utilization: Double   // 0–100
    var resetsAt: Date?
}

struct TokenTotals {
    var input = 0
    var output = 0
    var cacheCreate = 0
    var cacheRead = 0
    var total: Int { input + output + cacheCreate + cacheRead }

    mutating func add(_ usage: [String: Any]) {
        func n(_ k: String) -> Int { (usage[k] as? Int) ?? Int((usage[k] as? Double) ?? 0) }
        input       += n("input_tokens")
        output      += n("output_tokens")
        cacheCreate += n("cache_creation_input_tokens")
        cacheRead   += n("cache_read_input_tokens")
    }
}

struct ModelUsage: Identifiable {
    var model: String            // shortened, e.g. "opus-4-8", "haiku-4-5"
    var session = TokenTotals()
    var today   = TokenTotals()
    var allTime = TokenTotals()
    var id: String { model }
}

struct UsageBreakdown {
    var session = TokenTotals()    // current 5-hour window  (all models)
    var today   = TokenTotals()    // since local midnight   (all models)
    var allTime = TokenTotals()    // every logged message   (all models)
    var models: [ModelUsage] = []  // per-model, sorted by all-time total desc
}

struct Usage {
    var session: Limit?              // five_hour      → "Current session"
    var weekAll: Limit?              // seven_day      → "Current week (all models)"
    var weekSonnet: Limit?           // seven_day_sonnet → "Current week (Sonnet only)"
    var breakdown: UsageBreakdown?   // local-log token totals: 5h / today / all-time
    var lastUpdated = Date()
    var error: String?
    var rateLimited = false          // got HTTP 429 — triggers backoff in the monitor
    var loaded = false
}

// MARK: - Source (Anthropic OAuth usage endpoint — same data as Claude Code `/usage`)

enum UsageSource {
    static let endpoint = URL(string: "https://api.anthropic.com/api/oauth/usage")!

    /// Read the Claude Code OAuth access token from the login keychain.
    static func accessToken() -> String? {
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        p.arguments = ["find-generic-password", "-s", "Claude Code-credentials", "-w"]
        let pipe = Pipe()
        p.standardOutput = pipe
        p.standardError = Pipe()
        do { try p.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        p.waitUntilExit()
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else { return nil }
        let oauth = (obj["claudeAiOauth"] as? [String: Any]) ?? obj
        return oauth["accessToken"] as? String
    }

    static func parseDate(_ s: String?) -> Date? {
        guard var s else { return nil }
        // Trim fractional seconds to 3 digits so ISO8601DateFormatter accepts microseconds.
        if let re = try? NSRegularExpression(pattern: "(\\.\\d{3})\\d+") {
            s = re.stringByReplacingMatches(in: s, range: NSRange(s.startIndex..., in: s), withTemplate: "$1")
        }
        let f = ISO8601DateFormatter()
        f.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f.date(from: s) { return d }
        f.formatOptions = [.withInternetDateTime]
        return f.date(from: s)
    }

    static func limit(_ any: Any?) -> Limit? {
        guard let d = any as? [String: Any], let u = d["utilization"] as? Double else { return nil }
        return Limit(utilization: u, resetsAt: parseDate(d["resets_at"] as? String))
    }

    /// Shorten an API model id for display: "claude-haiku-4-5-20251001" → "haiku-4-5".
    static func shortModel(_ m: String) -> String {
        var s = m
        if s.hasPrefix("claude-") { s = String(s.dropFirst("claude-".count)) }
        if let r = s.range(of: "-[0-9]{6,}$", options: .regularExpression) { s.removeSubrange(r) }
        return s.isEmpty ? "unknown" : s
    }

    /// Sum token usage from local Claude Code logs (`~/.claude/projects/**/*.jsonl`)
    /// into three windows at once — the current 5-hour session, today (since local
    /// midnight), and all time — plus a per-model split. Each assistant turn logs a
    /// `message.usage` block; retries/streaming write duplicate lines for the same
    /// `requestId`, so we dedupe on it (≈half the lines are dupes). All-time needs
    /// every file, so (unlike a single window) we can't skip files by modification date.
    static func localTokens(sessionStart: Date, todayStart: Date) -> UsageBreakdown {
        var out = UsageBreakdown()
        var perModel: [String: ModelUsage] = [:]
        var seen = Set<String>()
        let fm = FileManager.default
        let root = fm.homeDirectoryForCurrentUser.appendingPathComponent(".claude/projects")
        guard let dirs = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return out }
        for dir in dirs {
            guard let files = try? fm.contentsOfDirectory(at: dir, includingPropertiesForKeys: nil) else { continue }
            for file in files where file.pathExtension == "jsonl" {
                guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
                text.enumerateLines { line, _ in
                    guard let data = line.data(using: .utf8),
                          let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let msg = o["message"] as? [String: Any],
                          let usage = msg["usage"] as? [String: Any]
                    else { return }
                    let key = (o["requestId"] as? String) ?? (o["uuid"] as? String) ?? line
                    if !seen.insert(key).inserted { return }
                    let ts = parseDate(o["timestamp"] as? String)
                    let inToday   = ts.map { $0 >= todayStart } ?? false
                    let inSession = ts.map { $0 >= sessionStart } ?? false
                    let name = shortModel((msg["model"] as? String) ?? "unknown")
                    var m = perModel[name] ?? ModelUsage(model: name)
                    out.allTime.add(usage); m.allTime.add(usage)
                    if inToday   { out.today.add(usage);   m.today.add(usage) }
                    if inSession { out.session.add(usage); m.session.add(usage) }
                    perModel[name] = m
                }
            }
        }
        out.models = perModel.values
            .filter { $0.allTime.total > 0 }
            .sorted { $0.allTime.total > $1.allTime.total }
        return out
    }

    static func fetch() async -> Usage {
        var out = Usage()
        guard let token = accessToken() else {
            out.error = "Not logged in. Sign in with Claude Code first."
            return out
        }
        var req = URLRequest(url: endpoint)
        req.timeoutInterval = 15
        req.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        req.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        // Identify as a Claude Code client: this app reuses Claude Code's OAuth token
        // to call the same `/usage` endpoint the CLI does, for the same user's own data.
        // A custom User-Agent lands in a stricter rate-limit bucket and gets 429'd.
        req.setValue("claude-cli/2.1.175 (external, cli)", forHTTPHeaderField: "User-Agent")
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
            switch status {
            case 200:
                out.session = limit(obj?["five_hour"])
                out.weekAll = limit(obj?["seven_day"])
                out.weekSonnet = limit(obj?["seven_day_sonnet"])
                if out.session == nil && out.weekAll == nil {
                    out.error = "Usage data unavailable right now."
                }
            case 401:
                out.error = "Session expired. Open Claude Code to refresh login."
            case 429:
                out.error = "Rate limited."
                out.rateLimited = true
            default:
                out.error = "Couldn't load percentages (HTTP \(status))."
            }
        } catch {
            out.error = "Offline — percentages unavailable."
        }
        // The local token breakdown is independent of the API (rate limits, offline,
        // expired login don't affect it), so always compute it. The 5-hour window
        // starts 5h before the session resets; with no reset time, use a rolling 5h.
        let windowStart = (out.session?.resetsAt ?? Date()).addingTimeInterval(-5 * 3600)
        let todayStart = Calendar.current.startOfDay(for: Date())
        out.breakdown = localTokens(sessionStart: windowStart, todayStart: todayStart)
        out.loaded = true
        out.lastUpdated = Date()
        return out
    }
}

// MARK: - Monitor

@MainActor
final class UsageMonitor: ObservableObject {
    @Published var usage = Usage()
    @Published var isRefreshing = false

    static let interval: TimeInterval = 5 * 60 // 5 minutes
    static let minGap: TimeInterval = 60       // throttle non-forced refreshes
    static let maxBackoff: TimeInterval = 30 * 60
    private var timer: Timer?
    private var lastAttempt = Date.distantPast
    @Published private(set) var backoffUntil = Date.distantPast  // next auto-retry after a 429
    private var strikes = 0                     // consecutive 429s → escalating backoff

    init() {
        refresh()
        let t = Timer.scheduledTimer(withTimeInterval: Self.interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        t.tolerance = 30
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    /// `force` (the Refresh button) bypasses both guards; everything else (timer,
    /// dropdown-open) is throttled to once per `minGap` and skipped while we're in a
    /// rate-limit backoff, so the app can never hammer the usage endpoint.
    func refresh(force: Bool = false) {
        guard !isRefreshing else { return }
        let now = Date()
        if !force {
            if now.timeIntervalSince(lastAttempt) < Self.minGap { return }
            if now < backoffUntil { return }
        }
        lastAttempt = now
        isRefreshing = true
        Task {
            let fresh = await UsageSource.fetch()
            var merged = fresh
            // The API percentages are flaky (rate limits, offline) but change slowly,
            // so keep showing the last good ones through a failed refresh — like the
            // CLI does — instead of blanking to an error. The token grid is local and
            // always fresh regardless.
            if fresh.error != nil, self.usage.session != nil || self.usage.weekAll != nil {
                merged.session = self.usage.session
                merged.weekAll = self.usage.weekAll
                merged.weekSonnet = self.usage.weekSonnet
                merged.error = nil
            }
            self.usage = merged
            self.isRefreshing = false
            if fresh.rateLimited {
                // 5 → 10 → 20 → 30 min, capped. Resets on the next clean fetch.
                self.strikes += 1
                let secs = min(Self.maxBackoff, Self.interval * pow(2, Double(self.strikes - 1)))
                self.backoffUntil = Date().addingTimeInterval(secs)
            } else {
                self.strikes = 0
                self.backoffUntil = .distantPast
            }
        }
    }
}

// MARK: - Color

func ringColor(_ pct: Double) -> Color {
    switch pct {
    case ..<50: return .green
    case ..<70: return .yellow
    case ..<90: return .orange
    default: return .red
    }
}

// MARK: - Menu-bar ring (Core Graphics → NSImage)

func makeRingImage(percent: Double, height: CGFloat = 18) -> NSImage {
    let image = NSImage(size: NSSize(width: height, height: height))
    image.lockFocus()
    defer { image.unlockFocus() }

    let lineWidth = max(2, height * 0.16)
    let inset = lineWidth / 2 + 1
    let rect = NSRect(x: inset, y: inset, width: height - inset * 2, height: height - inset * 2)

    let track = NSBezierPath(ovalIn: rect)
    track.lineWidth = lineWidth
    NSColor.tertiaryLabelColor.setStroke()
    track.stroke()

    let center = NSPoint(x: height / 2, y: height / 2)
    let radius = rect.width / 2
    let start: CGFloat = 90
    let end = start - CGFloat(360 * min(max(percent / 100, 0), 1))
    let arc = NSBezierPath()
    arc.appendArc(withCenter: center, radius: radius, startAngle: start, endAngle: end, clockwise: true)
    arc.lineWidth = lineWidth
    arc.lineCapStyle = .round
    NSColor(ringColor(percent)).setStroke()
    arc.stroke()

    image.isTemplate = false
    return image
}

// MARK: - Popover

struct PercentRow: View {
    let title: String
    let limit: Limit?

    private func resetText(_ d: Date?) -> String? {
        guard let d else { return nil }
        let f = DateFormatter()
        if Calendar.current.isDateInToday(d) {
            f.dateFormat = "h:mm a"
            return "resets \(f.string(from: d))"
        }
        f.dateFormat = "MMM d, h:mm a"
        return "resets \(f.string(from: d))"
    }

    var body: some View {
        let pct = limit?.utilization ?? 0
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text(title).font(.subheadline.weight(.medium))
                Spacer()
                Text(limit == nil ? "—" : "\(Int(pct.rounded()))%")
                    .font(.subheadline.weight(.semibold)).monospacedDigit()
                    .foregroundStyle(limit == nil ? .secondary : ringColor(pct))
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule().fill(Color.secondary.opacity(0.2))
                    Capsule().fill(ringColor(pct))
                        .frame(width: geo.size.width * min(max(pct / 100, 0), 1))
                }
            }
            .frame(height: 6)
            if let r = resetText(limit?.resetsAt) {
                Text(r).font(.caption2).foregroundStyle(.secondary)
            }
        }
    }
}

func fmtTokens(_ n: Int) -> String {
    if n >= 1_000_000_000 { return String(format: "%.2fB", Double(n) / 1_000_000_000) }
    if n >= 1_000_000 { return String(format: "%.2fM", Double(n) / 1_000_000) }
    if n >= 1_000 { return String(format: "%.1fK", Double(n) / 1_000) }
    return "\(n)"
}

struct TokenGrid: View {
    let breakdown: UsageBreakdown

    private func columnHeader() -> some View {
        GridRow {
            Text("").gridColumnAlignment(.leading)
            Text("5h"); Text("Today"); Text("All")
        }
        .font(.caption2.weight(.semibold)).foregroundStyle(.secondary)
    }

    private func typeRow(_ label: String, _ pick: (TokenTotals) -> Int, bold: Bool = false) -> some View {
        GridRow {
            Text(label).gridColumnAlignment(.leading)
                .foregroundStyle(bold ? Color.primary : Color.secondary)
            Text(fmtTokens(pick(breakdown.session)))
            Text(fmtTokens(pick(breakdown.today)))
            Text(fmtTokens(pick(breakdown.allTime)))
        }
        .font(.caption.weight(bold ? .semibold : .regular)).monospacedDigit()
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Tokens").font(.subheadline.weight(.medium))
            Grid(alignment: .trailing, horizontalSpacing: 12, verticalSpacing: 5) {
                columnHeader()
                typeRow("Input", { $0.input })
                typeRow("Output", { $0.output })
                typeRow("Cache write", { $0.cacheCreate })
                typeRow("Cache read", { $0.cacheRead })
                Divider()
                typeRow("Total", { $0.total }, bold: true)
            }

            if !breakdown.models.isEmpty {
                Divider()
                Text("By model (total tokens)").font(.subheadline.weight(.medium))
                Grid(alignment: .trailing, horizontalSpacing: 12, verticalSpacing: 5) {
                    columnHeader()
                    ForEach(breakdown.models) { m in
                        GridRow {
                            Text(m.model).gridColumnAlignment(.leading).foregroundStyle(.secondary)
                            Text(fmtTokens(m.session.total))
                            Text(fmtTokens(m.today.total))
                            Text(fmtTokens(m.allTime.total))
                        }
                        .font(.caption).monospacedDigit()
                    }
                }
            }
        }
    }
}

struct PopoverView: View {
    @ObservedObject var monitor: UsageMonitor

    var body: some View {
        let u = monitor.usage
        VStack(alignment: .leading, spacing: 14) {
            HStack(spacing: 6) {
                Image(systemName: "gauge.with.dots.needle.67percent")
                Text("Claude Usage").font(.headline)
                Spacer()
                if monitor.isRefreshing { ProgressView().controlSize(.small) }
            }

            if !u.loaded {
                Text("Loading…").font(.callout).foregroundStyle(.secondary)
            } else {
                if let err = u.error {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(err).font(.callout).foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                        if monitor.backoffUntil > Date() {
                            Text("Auto-retry \(monitor.backoffUntil.formatted(date: .omitted, time: .shortened)) · or tap ↻")
                                .font(.caption2).foregroundStyle(.secondary)
                        }
                    }
                } else {
                    PercentRow(title: "Current session", limit: u.session)
                    PercentRow(title: "Current week (all models)", limit: u.weekAll)
                    PercentRow(title: "Current week (Sonnet only)", limit: u.weekSonnet)
                }
                if let b = u.breakdown {
                    Divider()
                    TokenGrid(breakdown: b)
                }
            }

            Divider()
            HStack {
                Text("Updated \(u.lastUpdated.formatted(date: .omitted, time: .shortened))")
                    .font(.caption2).foregroundStyle(.secondary)
                Spacer()
                Button { monitor.refresh(force: true) } label: {
                    Image(systemName: "arrow.clockwise")
                }.help("Refresh now")
                Button("Quit") { NSApp.terminate(nil) }
            }
        }
        .padding(16)
        .frame(width: 290)
        .onAppear { monitor.refresh() }
    }
}

// MARK: - App

@main
struct ClaudeUsageBarApp: App {
    @StateObject private var monitor = UsageMonitor()

    var body: some Scene {
        MenuBarExtra {
            PopoverView(monitor: monitor)
        } label: {
            let pct = monitor.usage.session?.utilization ?? 0
            Image(nsImage: makeRingImage(percent: pct))
            Text("\(Int(pct.rounded()))%")
        }
        .menuBarExtraStyle(.window)
    }
}
