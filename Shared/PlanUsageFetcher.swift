import Foundation

/// Claude Code の公式使用量エンドポイントを叩く。
/// メニューバーアプリ(非サンドボックス)からのみ呼ぶこと。ウィジェットはスナップショット経由で読む。
enum PlanUsageFetcher {
    private static let usageURL = URL(string: "https://api.anthropic.com/api/oauth/usage")!

    /// 取得を試み、失敗したら前回値を保持したうえで「古い」ことが分かる状態で返す。
    /// 取得できなかったのに最新であるかのように見せない、というのがこの関数の責務。
    static func fetch(previous: ClaudePlanUsage) async -> ClaudePlanUsage {
        let token: String
        let subscription: String?
        do {
            (token, subscription) = try await TokenStore.validAccessToken()
        } catch {
            return stale(previous, reason: authFailureReason(error), authExpired: true)
        }

        var request = URLRequest(url: usageURL, timeoutInterval: 15)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")
        request.setValue(TokenStore.userAgent, forHTTPHeaderField: "User-Agent")

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            let status = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200 else {
                // 401/403 は認証切れ。429 等も「取得できていない」ことを明示する
                return stale(
                    previous,
                    reason: status == 429 ? "レート制限(429)" : "取得失敗(HTTP \(status))",
                    authExpired: status == 401 || status == 403)
            }
            guard var parsed = parse(data) else {
                return stale(previous, reason: "応答を解釈できません", authExpired: false)
            }
            parsed.subscriptionType = subscription
            return parsed
        } catch {
            return stale(previous, reason: "通信エラー", authExpired: false)
        }
    }

    private static func authFailureReason(_ error: Error) -> String {
        switch error {
        case TokenStore.TokenError.notFound:
            return "認証情報が見つかりません"
        case TokenStore.TokenError.refreshTokenExpired:
            return "要再ログイン(claude /login)"
        case TokenStore.TokenError.keychainWriteFailed:
            return "Keychain 書き込み失敗"
        case TokenStore.TokenError.refreshFailed(let status):
            return "トークン更新失敗(HTTP \(status))"
        default:
            return "認証エラー"
        }
    }

    /// 前回値を保持しつつ、最新ではないことを記録して返す。
    private static func stale(_ previous: ClaudePlanUsage, reason: String, authExpired: Bool)
        -> ClaudePlanUsage
    {
        var result = previous
        result.authExpired = authExpired
        result.lastError = reason
        // fetchedAt は更新しない — UI 側が「いつ時点の値か」を判断できるようにするため
        return result
    }

    private static func parse(_ data: Data) -> ClaudePlanUsage? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        var usage = ClaudePlanUsage()
        usage.fetchedAt = Date()
        usage.authExpired = false
        usage.lastError = nil

        if let limits = obj["limits"] as? [[String: Any]] {
            for limit in limits {
                let percent = (limit["percent"] as? NSNumber)?.doubleValue
                let resets = (limit["resets_at"] as? String).flatMap(ISO8601.parse)
                switch limit["kind"] as? String {
                case "session":
                    usage.fiveHourPercent = percent
                    usage.fiveHourResetsAt = resets
                case "weekly_all":
                    usage.weeklyAllPercent = percent
                    usage.weeklyAllResetsAt = resets
                case "weekly_scoped":
                    usage.weeklyScopedPercent = percent
                    usage.weeklyScopedResetsAt = resets
                    if let scope = limit["scope"] as? [String: Any],
                       let model = scope["model"] as? [String: Any] {
                        usage.weeklyScopedModel = model["display_name"] as? String
                    }
                default:
                    break
                }
            }
        }
        // limits が無い旧形式へのフォールバック
        if usage.fiveHourPercent == nil, let fh = obj["five_hour"] as? [String: Any] {
            usage.fiveHourPercent = (fh["utilization"] as? NSNumber)?.doubleValue
            usage.fiveHourResetsAt = (fh["resets_at"] as? String).flatMap(ISO8601.parse)
        }
        if usage.weeklyAllPercent == nil, let sd = obj["seven_day"] as? [String: Any] {
            usage.weeklyAllPercent = (sd["utilization"] as? NSNumber)?.doubleValue
            usage.weeklyAllResetsAt = (sd["resets_at"] as? String).flatMap(ISO8601.parse)
        }
        return usage.fiveHourPercent != nil ? usage : nil
    }
}
