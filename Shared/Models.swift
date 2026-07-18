import Foundation

struct UsageSnapshot: Codable {
    var generatedAt: Date
    var claude: ClaudeUsage
    var claudePlan: ClaudePlanUsage = ClaudePlanUsage()
    var codex: CodexUsage

    static let snapshotDirectory = "Library/Application Support/AIUsageWidget"
    static let snapshotFileName = "usage.json"

    // サンドボックス内(ウィジェット)でも実ホームを解決する
    static func realHomeDirectory() -> URL {
        if let pw = getpwuid(getuid()), let dir = pw.pointee.pw_dir {
            return URL(fileURLWithPath: String(cString: dir))
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }

    static func snapshotURL() -> URL {
        realHomeDirectory()
            .appendingPathComponent(snapshotDirectory)
            .appendingPathComponent(snapshotFileName)
    }

    static func load() -> UsageSnapshot? {
        guard let data = try? Data(contentsOf: snapshotURL()) else { return nil }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try? decoder.decode(UsageSnapshot.self, from: data)
    }

    func save() throws {
        let url = UsageSnapshot.snapshotURL()
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        try encoder.encode(self).write(to: url, options: .atomic)
    }
}

struct ClaudeUsage: Codable {
    var todayInputTokens: Int = 0
    var todayOutputTokens: Int = 0
    var todayCacheReadTokens: Int = 0
    var todayCacheCreateTokens: Int = 0
    var todayCostUSD: Double = 0
    var todayMessages: Int = 0
    var fiveHourTokens: Int = 0
    var fiveHourCostUSD: Double = 0

    var todayTotalTokens: Int {
        todayInputTokens + todayOutputTokens + todayCacheReadTokens + todayCacheCreateTokens
    }
}

/// Claude Code の公式プラン使用量(api/oauth/usage 由来)。
/// `/status` パネルが表示するのと同じ値。
struct ClaudePlanUsage: Codable {
    var fiveHourPercent: Double?
    var fiveHourResetsAt: Date?
    var weeklyAllPercent: Double?
    var weeklyAllResetsAt: Date?
    var weeklyScopedPercent: Double?
    var weeklyScopedModel: String?
    var weeklyScopedResetsAt: Date?
    var subscriptionType: String?
    /// この % を実際にサーバから取得できた時刻。取得に失敗しても更新しない。
    var fetchedAt: Date?
    var authExpired: Bool = false
    /// 直近の取得失敗理由(成功時は nil)
    var lastError: String?

    var hasData: Bool { fiveHourPercent != nil }

    /// 値が古い(15分以上取得できていない)かどうか。
    var isStale: Bool {
        guard let fetchedAt else { return hasData }
        return Date().timeIntervalSince(fetchedAt) > 15 * 60
    }
}

/// Codex のレート制限枠 1 つ分。
struct CodexRateLimit: Codable, Equatable {
    var usedPercent: Double
    var windowMinutes: Int?
    var resetsAt: Date?

    /// ラベルは window_minutes から組み立てる。
    /// Codex 側は primary の意味を変えてくる(5時間枠 → 週間枠に変わった実績あり)ので、
    /// primary/secondary の位置でラベルを決め打ちしてはいけない。
    var label: String {
        guard let windowMinutes else { return "制限" }
        switch windowMinutes {
        case ..<60: return "\(windowMinutes)分"
        case ..<1440: return "\(windowMinutes / 60)時間"
        case 1440: return "日間"
        case 10080: return "週間"
        default: return "\(windowMinutes / 1440)日間"
        }
    }

    /// リセット時刻を過ぎている = この % は過ぎ去った窓のもので、現在値ではない。
    var hasReset: Bool {
        guard let resetsAt else { return false }
        return Date() >= resetsAt
    }
}

struct CodexUsage: Codable {
    var todayTotalTokens: Int = 0
    var limits: [CodexRateLimit] = []
    var planType: String?
    /// この値がログに書かれた時刻(= 最後に Codex を実行した時刻)。
    var rateLimitTimestamp: Date?

    var hasData: Bool { !limits.isEmpty }

    /// Codex は実行中にしかログへレート制限を書かないため、
    /// 最後の実行から時間が経つほど値は古くなる。
    var isStale: Bool {
        guard let rateLimitTimestamp else { return false }
        return Date().timeIntervalSince(rateLimitTimestamp) > 30 * 60
    }
}

enum TokenFormatter {
    static func compact(_ tokens: Int) -> String {
        let t = Double(tokens)
        switch t {
        case 1_000_000...: return String(format: "%.1fM", t / 1_000_000)
        case 1_000...: return String(format: "%.0fK", t / 1_000)
        default: return "\(tokens)"
        }
    }

    static func cost(_ usd: Double) -> String {
        usd >= 100 ? String(format: "$%.0f", usd) : String(format: "$%.2f", usd)
    }
}
