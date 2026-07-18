import Foundation

/// ~/.codex/sessions/YYYY/MM/DD/rollout-*.jsonl から token_count イベントを集計する。
///
/// 制約: Codex はレート制限を**実行中にログへ書くだけ**で、外から取得する API は無い
/// (chatgpt.com は Cloudflare で弾かれ、使用量だけを返すエンドポイントも存在しない)。
/// そのため % は「最後に Codex を実行した時点」の値にしかならない。
/// 古い値を現在値のように見せないよう、記録時刻を必ず一緒に持ち回る。
final class CodexCollector {
    /// レート制限を探して遡る日数。最後の実行が数日前でも値を出せるようにする。
    private static let lookbackDays = 8

    struct Entry {
        let timestamp: Date
        let lastTokens: Int
        let limits: [CodexRateLimit]
        let planType: String?
    }

    private struct FileCache {
        var parsedOffset: UInt64
        var mtime: Date
        var entries: [Entry]
    }

    private var cache: [String: FileCache] = [:]
    private let sessionsURL: URL

    init(sessionsURL: URL? = nil) {
        self.sessionsURL = sessionsURL
            ?? UsageSnapshot.realHomeDirectory().appendingPathComponent(".codex/sessions")
    }

    func collect(now: Date = Date()) -> CodexUsage {
        let calendar = Calendar.current
        let startOfToday = calendar.startOfDay(for: now)

        for dayOffset in 0..<Self.lookbackDays {
            guard let day = calendar.date(byAdding: .day, value: -dayOffset, to: now) else {
                continue
            }
            for file in files(for: day) {
                updateCache(for: file)
            }
        }

        var usage = CodexUsage()
        var latest: Entry?
        let cutoff = calendar.date(byAdding: .day, value: -Self.lookbackDays, to: now)
            ?? .distantPast

        for (path, fileCache) in cache {
            if fileCache.mtime < cutoff {
                cache.removeValue(forKey: path)
                continue
            }
            for entry in fileCache.entries {
                if entry.timestamp >= startOfToday {
                    usage.todayTotalTokens += entry.lastTokens
                }
                if !entry.limits.isEmpty,
                   entry.timestamp > (latest?.timestamp ?? .distantPast) {
                    latest = entry
                }
            }
        }

        if let latest {
            usage.limits = latest.limits
            usage.planType = latest.planType
            usage.rateLimitTimestamp = latest.timestamp
        }
        return usage
    }

    private func files(for day: Date) -> [URL] {
        let calendar = Calendar.current
        let comps = calendar.dateComponents([.year, .month, .day], from: day)
        guard let y = comps.year, let m = comps.month, let d = comps.day else { return [] }
        let dir = sessionsURL
            .appendingPathComponent(String(format: "%04d", y))
            .appendingPathComponent(String(format: "%02d", m))
            .appendingPathComponent(String(format: "%02d", d))
        let urls = (try? FileManager.default.contentsOfDirectory(
            at: dir, includingPropertiesForKeys: nil)) ?? []
        return urls.filter { $0.pathExtension == "jsonl" }
    }

    private func updateCache(for url: URL) {
        let path = url.path
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let size = attrs[.size] as? UInt64,
              let mtime = attrs[.modificationDate] as? Date else { return }

        var fileCache = cache[path] ?? FileCache(parsedOffset: 0, mtime: mtime, entries: [])
        if size < fileCache.parsedOffset {
            fileCache = FileCache(parsedOffset: 0, mtime: mtime, entries: [])
        }
        guard size > fileCache.parsedOffset else {
            fileCache.mtime = mtime
            cache[path] = fileCache
            return
        }

        var newEntries: [Entry] = []
        let newOffset = JSONLScanner.scan(
            url: url, fromOffset: fileCache.parsedOffset, needle: "\"token_count\""
        ) { line in
            guard let entry = Self.parseLine(line) else { return }
            newEntries.append(entry)
        }
        fileCache.entries.append(contentsOf: newEntries)
        fileCache.parsedOffset = newOffset
        fileCache.mtime = mtime
        cache[path] = fileCache
    }

    private static func parseLine(_ line: Data) -> Entry? {
        guard let obj = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
              obj["type"] as? String == "event_msg",
              let payload = obj["payload"] as? [String: Any],
              payload["type"] as? String == "token_count",
              let tsString = obj["timestamp"] as? String,
              let timestamp = ISO8601.parse(tsString) else { return nil }

        let info = payload["info"] as? [String: Any]
        let lastUsage = info?["last_token_usage"] as? [String: Any]
        let lastTokens = (lastUsage?["total_tokens"] as? Int) ?? 0

        let rateLimits = payload["rate_limits"] as? [String: Any]
        // primary / secondary は「枠の種類」ではなく単なる並び順。中身の
        // window_minutes を見て解釈する(Codex 側が意味を変えてくるため)。
        let limits = ["primary", "secondary"].compactMap { key -> CodexRateLimit? in
            guard let dict = rateLimits?[key] as? [String: Any],
                  let percent = (dict["used_percent"] as? NSNumber)?.doubleValue
            else { return nil }
            var resetsAt: Date?
            if let epoch = (dict["resets_at"] as? NSNumber)?.doubleValue {
                resetsAt = Date(timeIntervalSince1970: epoch)
            }
            return CodexRateLimit(
                usedPercent: percent,
                windowMinutes: (dict["window_minutes"] as? NSNumber)?.intValue,
                resetsAt: resetsAt)
        }

        return Entry(
            timestamp: timestamp,
            lastTokens: lastTokens,
            limits: limits,
            planType: rateLimits?["plan_type"] as? String)
    }
}
