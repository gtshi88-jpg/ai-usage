import Foundation

/// ~/.claude/projects/**/*.jsonl から assistant メッセージの usage を集計する。
/// ファイルごとにパース済みエントリをキャッシュし、追記分だけ差分パースする。
final class ClaudeCollector {
    struct Entry {
        let timestamp: Date
        let model: String
        let input: Int
        let output: Int
        let cacheRead: Int
        let cacheCreate: Int
        let dedupKey: String?
    }

    private struct FileCache {
        var parsedOffset: UInt64
        var mtime: Date
        var entries: [Entry]
    }

    private var cache: [String: FileCache] = [:]
    private let projectsURL: URL

    init(projectsURL: URL? = nil) {
        self.projectsURL = projectsURL
            ?? UsageSnapshot.realHomeDirectory().appendingPathComponent(".claude/projects")
    }

    func collect(now: Date = Date()) -> ClaudeUsage {
        let calendar = Calendar.current
        let startOfToday = calendar.startOfDay(for: now)
        let fiveHoursAgo = now.addingTimeInterval(-5 * 3600)
        let cutoff = min(startOfToday, fiveHoursAgo)

        let files = recentFiles(modifiedAfter: cutoff)
        for file in files {
            updateCache(for: file)
        }

        var usage = ClaudeUsage()
        var seen = Set<String>()
        for (path, fileCache) in cache {
            // 対象外になった古いファイルはキャッシュから落とす
            if fileCache.mtime < cutoff {
                cache.removeValue(forKey: path)
                continue
            }
            for entry in fileCache.entries {
                if let key = entry.dedupKey {
                    if seen.contains(key) { continue }
                    seen.insert(key)
                }
                let total = entry.input + entry.output + entry.cacheRead + entry.cacheCreate
                let cost = Pricing.cost(
                    model: entry.model, input: entry.input, output: entry.output,
                    cacheRead: entry.cacheRead, cacheCreate: entry.cacheCreate)
                if entry.timestamp >= startOfToday {
                    usage.todayInputTokens += entry.input
                    usage.todayOutputTokens += entry.output
                    usage.todayCacheReadTokens += entry.cacheRead
                    usage.todayCacheCreateTokens += entry.cacheCreate
                    usage.todayCostUSD += cost
                    usage.todayMessages += 1
                }
                if entry.timestamp >= fiveHoursAgo {
                    usage.fiveHourTokens += total
                    usage.fiveHourCostUSD += cost
                }
            }
        }
        return usage
    }

    private func recentFiles(modifiedAfter cutoff: Date) -> [URL] {
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(
            at: projectsURL,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey],
            options: [.skipsHiddenFiles]
        ) else { return [] }

        var result: [URL] = []
        for case let url as URL in enumerator {
            guard url.pathExtension == "jsonl" else { continue }
            guard let mtime = try? url.resourceValues(forKeys: [.contentModificationDateKey])
                .contentModificationDate, mtime >= cutoff else { continue }
            result.append(url)
        }
        return result
    }

    private func updateCache(for url: URL) {
        let path = url.path
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: path),
              let size = attrs[.size] as? UInt64,
              let mtime = attrs[.modificationDate] as? Date else { return }

        var fileCache = cache[path] ?? FileCache(parsedOffset: 0, mtime: mtime, entries: [])
        if size < fileCache.parsedOffset {
            // ファイルが縮んだ(置き換えられた)場合は最初からパースし直す
            fileCache = FileCache(parsedOffset: 0, mtime: mtime, entries: [])
        }
        guard size > fileCache.parsedOffset else {
            fileCache.mtime = mtime
            cache[path] = fileCache
            return
        }

        var newEntries: [Entry] = []
        let newOffset = JSONLScanner.scan(
            url: url, fromOffset: fileCache.parsedOffset, needle: "\"input_tokens\""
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
              obj["type"] as? String == "assistant",
              let message = obj["message"] as? [String: Any],
              let usage = message["usage"] as? [String: Any],
              let tsString = obj["timestamp"] as? String,
              let timestamp = ISO8601.parse(tsString) else { return nil }

        var dedupKey: String?
        if let messageId = message["id"] as? String {
            dedupKey = messageId + ":" + ((obj["requestId"] as? String) ?? "")
        }

        return Entry(
            timestamp: timestamp,
            model: (message["model"] as? String) ?? "",
            input: (usage["input_tokens"] as? Int) ?? 0,
            output: (usage["output_tokens"] as? Int) ?? 0,
            cacheRead: (usage["cache_read_input_tokens"] as? Int) ?? 0,
            cacheCreate: (usage["cache_creation_input_tokens"] as? Int) ?? 0,
            dedupKey: dedupKey)
    }
}

/// モデル別の概算単価(USD / 1M トークン)。API 定価ベースの推定値。
enum Pricing {
    static func cost(model: String, input: Int, output: Int, cacheRead: Int, cacheCreate: Int)
        -> Double
    {
        let m = model.lowercased()
        let rates: (inp: Double, out: Double, cWrite: Double, cRead: Double)
        if m.contains("haiku") {
            rates = (1, 5, 1.25, 0.1)
        } else if m.contains("sonnet") {
            rates = (3, 15, 3.75, 0.3)
        } else if m.contains("opus") || m.contains("fable") || m.contains("mythos") {
            rates = (15, 75, 18.75, 1.5)
        } else {
            rates = (3, 15, 3.75, 0.3)
        }
        return (Double(input) * rates.inp
            + Double(output) * rates.out
            + Double(cacheCreate) * rates.cWrite
            + Double(cacheRead) * rates.cRead) / 1_000_000
    }
}
