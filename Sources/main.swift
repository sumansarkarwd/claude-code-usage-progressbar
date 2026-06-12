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

struct UsageBreakdown {
    var session = TokenTotals()  // current 5-hour window
    var today   = TokenTotals()  // since local midnight
    var allTime = TokenTotals()  // every logged message
}

struct Usage {
    var session: Limit?              // five_hour      → "Current session"
    var weekAll: Limit?              // seven_day      → "Current week (all models)"
    var weekSonnet: Limit?           // seven_day_sonnet → "Current week (Sonnet only)"
    var breakdown: UsageBreakdown?   // local-log token totals: 5h / today / all-time
    var lastUpdated = Date()
    var error: String?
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

    /// Sum token usage from local Claude Code logs (`~/.claude/projects/**/*.jsonl`)
    /// for entries at/after `windowStart`. Each assistant turn logs a `message.usage`
    /// block; retries/streaming write duplicate lines for the same `requestId`, so we
    /// dedupe on it (≈half the lines are dupes). Files untouched since the window
    /// opened are skipped by modification date — cheap on every refresh.
    static func localTokens(since windowStart: Date) -> TokenTotals {
        var totals = TokenTotals()
        var seen = Set<String>()
        let fm = FileManager.default
        let root = fm.homeDirectoryForCurrentUser.appendingPathComponent(".claude/projects")
        guard let dirs = try? fm.contentsOfDirectory(at: root, includingPropertiesForKeys: nil) else { return totals }
        for dir in dirs {
            guard let files = try? fm.contentsOfDirectory(
                at: dir, includingPropertiesForKeys: [.contentModificationDateKey]) else { continue }
            for file in files where file.pathExtension == "jsonl" {
                if let mod = try? file.resourceValues(forKeys: [.contentModificationDateKey])
                    .contentModificationDate, mod < windowStart { continue }
                guard let text = try? String(contentsOf: file, encoding: .utf8) else { continue }
                text.enumerateLines { line, _ in
                    guard let data = line.data(using: .utf8),
                          let o = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                          let msg = o["message"] as? [String: Any],
                          let usage = msg["usage"] as? [String: Any],
                          let ts = parseDate(o["timestamp"] as? String), ts >= windowStart
                    else { return }
                    let key = (o["requestId"] as? String) ?? (o["uuid"] as? String) ?? line
                    if !seen.insert(key).inserted { return }
                    func n(_ k: String) -> Int { (usage[k] as? Int) ?? Int((usage[k] as? Double) ?? 0) }
                    totals.input       += n("input_tokens")
                    totals.output      += n("output_tokens")
                    totals.cacheCreate += n("cache_creation_input_tokens")
                    totals.cacheRead   += n("cache_read_input_tokens")
                }
            }
        }
        return totals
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
        req.setValue("claude-usage-bar", forHTTPHeaderField: "User-Agent")
        do {
            let (data, resp) = try await URLSession.shared.data(for: req)
            if let http = resp as? HTTPURLResponse, http.statusCode == 401 {
                out.error = "Session expired. Open Claude Code to refresh login."
                return out
            }
            guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                out.error = "Unexpected response."
                return out
            }
            out.session = limit(obj["five_hour"])
            out.weekAll = limit(obj["seven_day"])
            out.weekSonnet = limit(obj["seven_day_sonnet"])
            // The 5-hour window opened 5h before it resets; fall back to a rolling
            // 5h if the endpoint didn't give a reset time.
            let windowStart = (out.session?.resetsAt ?? Date().addingTimeInterval(5 * 3600))
                .addingTimeInterval(-5 * 3600)
            var breakdown = UsageBreakdown()
            breakdown.session = localTokens(since: windowStart)
            out.breakdown = breakdown
            out.loaded = true
        } catch {
            out.error = "Offline or request failed."
        }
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
    private var timer: Timer?

    init() {
        refresh()
        let t = Timer.scheduledTimer(withTimeInterval: Self.interval, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
        t.tolerance = 30
        RunLoop.main.add(t, forMode: .common)
        timer = t
    }

    func refresh() {
        guard !isRefreshing else { return }
        isRefreshing = true
        Task {
            let u = await UsageSource.fetch()
            self.usage = u
            self.isRefreshing = false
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

struct TokenBreakdown: View {
    let totals: TokenTotals

    static func fmt(_ n: Int) -> String {
        if n >= 1_000_000 { return String(format: "%.2fM", Double(n) / 1_000_000) }
        if n >= 1_000 { return String(format: "%.1fK", Double(n) / 1_000) }
        return "\(n)"
    }

    private func row(_ label: String, _ n: Int) -> some View {
        HStack {
            Text(label).font(.caption).foregroundStyle(.secondary)
            Spacer()
            Text(Self.fmt(n)).font(.caption.weight(.medium)).monospacedDigit()
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack {
                Text("Session tokens").font(.subheadline.weight(.medium))
                Spacer()
                Text(Self.fmt(totals.total))
                    .font(.subheadline.weight(.semibold)).monospacedDigit()
            }
            row("Input", totals.input)
            row("Output", totals.output)
            row("Cache write", totals.cacheCreate)
            row("Cache read", totals.cacheRead)
            Text("last 5h").font(.caption2).foregroundStyle(.secondary)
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

            if let err = u.error {
                Text(err).font(.callout).foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if !u.loaded {
                Text("Loading…").font(.callout).foregroundStyle(.secondary)
            } else {
                PercentRow(title: "Current session", limit: u.session)
                PercentRow(title: "Current week (all models)", limit: u.weekAll)
                PercentRow(title: "Current week (Sonnet only)", limit: u.weekSonnet)
                if let t = u.breakdown?.session {
                    Divider()
                    TokenBreakdown(totals: t)
                }
            }

            Divider()
            HStack {
                Text("Updated \(u.lastUpdated.formatted(date: .omitted, time: .shortened))")
                    .font(.caption2).foregroundStyle(.secondary)
                Spacer()
                Button { monitor.refresh() } label: {
                    Image(systemName: "arrow.clockwise")
                }.help("Refresh now")
                Button("Quit") { NSApp.terminate(nil) }
            }
        }
        .padding(16)
        .frame(width: 250)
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
