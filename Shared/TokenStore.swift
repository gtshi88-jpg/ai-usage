import Foundation

/// Claude Code が Keychain に保存している OAuth 認証情報の読み書きと更新。
///
/// 重要な前提:
/// - Keychain の項目("Claude Code-credentials")には claudeAiOauth 以外に mcpOAuth /
///   organizationUuid も入っている。書き戻す際は**必ず全体を保持**すること。
/// - refresh すると refresh token がローテートされ、古い方はサーバ側で無効になる。
///   そのため「更新したら必ず Keychain へ書き戻す」ことが必須。書き戻しに失敗した場合は
///   復旧用ファイルに退避してから諦める(でないと Claude Code CLI のログインが切れる)。
enum TokenStore {
    private static let service = "Claude Code-credentials"
    private static let clientID = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"
    private static let tokenURL = URL(string: "https://api.anthropic.com/v1/oauth/token")!
    /// Cloudflare が既定の User-Agent を弾く(error 1010)ため明示的に指定する。
    static let userAgent = "claude-cli/2.1.202 (external, cli)"

    enum TokenError: Error {
        case notFound
        case refreshFailed(status: Int)
        case refreshTokenExpired
        case keychainWriteFailed
    }

    struct Credentials {
        var accessToken: String
        var refreshToken: String
        var expiresAt: Date
        var refreshTokenExpiresAt: Date?
        var subscriptionType: String?
        /// Keychain に入っている JSON 全体(書き戻し時の保持用)
        var fullPayload: [String: Any]
        var account: String

        var isExpired: Bool {
            // 期限ちょうどでの失敗を避けるため 60 秒の余裕を持たせる
            Date().addingTimeInterval(60) >= expiresAt
        }
        var isRefreshTokenExpired: Bool {
            guard let rte = refreshTokenExpiresAt else { return false }
            return Date() >= rte
        }
    }

    /// 有効なアクセストークンを返す。期限切れなら更新して Keychain に書き戻す。
    static func validAccessToken() async throws -> (token: String, subscription: String?) {
        guard var creds = load() else { throw TokenError.notFound }
        guard creds.isExpired else {
            return (creds.accessToken, creds.subscriptionType)
        }
        guard !creds.isRefreshTokenExpired else { throw TokenError.refreshTokenExpired }
        try await refresh(&creds)
        return (creds.accessToken, creds.subscriptionType)
    }

    // MARK: - Keychain

    static func load() -> Credentials? {
        guard let raw = runSecurity(["find-generic-password", "-s", service, "-w"]),
              let data = raw.data(using: .utf8),
              let full = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let oauth = full["claudeAiOauth"] as? [String: Any],
              let access = oauth["accessToken"] as? String, !access.isEmpty,
              let refresh = oauth["refreshToken"] as? String, !refresh.isEmpty,
              let expiresMs = (oauth["expiresAt"] as? NSNumber)?.doubleValue
        else { return nil }

        let account = keychainAccount() ?? NSUserName()
        var refreshExpiry: Date?
        if let rteMs = (oauth["refreshTokenExpiresAt"] as? NSNumber)?.doubleValue {
            refreshExpiry = Date(timeIntervalSince1970: rteMs / 1000)
        }
        return Credentials(
            accessToken: access,
            refreshToken: refresh,
            expiresAt: Date(timeIntervalSince1970: expiresMs / 1000),
            refreshTokenExpiresAt: refreshExpiry,
            subscriptionType: oauth["subscriptionType"] as? String,
            fullPayload: full,
            account: account)
    }

    /// Keychain 項目の account 名(通常はユーザ名)を取得する。
    private static func keychainAccount() -> String? {
        guard let out = runSecurity(["find-generic-password", "-s", service], useStderr: true)
        else { return nil }
        // 出力に `"acct"<blob>="gotoushuuhei"` の形で含まれる
        guard let range = out.range(of: "\"acct\"<blob>=\"") else { return nil }
        let rest = out[range.upperBound...]
        guard let end = rest.firstIndex(of: "\"") else { return nil }
        return String(rest[..<end])
    }

    // MARK: - Refresh

    private static func refresh(_ creds: inout Credentials) async throws {
        var request = URLRequest(url: tokenURL, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(userAgent, forHTTPHeaderField: "User-Agent")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "grant_type": "refresh_token",
            "refresh_token": creds.refreshToken,
            "client_id": clientID,
        ])

        let (data, response) = try await URLSession.shared.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        guard status == 200,
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let newAccess = obj["access_token"] as? String
        else { throw TokenError.refreshFailed(status: status) }

        // 新しい値を claudeAiOauth にマージ(他のキーはそのまま保持)
        var oauth = (creds.fullPayload["claudeAiOauth"] as? [String: Any]) ?? [:]
        oauth["accessToken"] = newAccess
        creds.accessToken = newAccess
        if let newRefresh = obj["refresh_token"] as? String, !newRefresh.isEmpty {
            oauth["refreshToken"] = newRefresh
            creds.refreshToken = newRefresh
        }
        if let expiresIn = (obj["expires_in"] as? NSNumber)?.doubleValue {
            let expiry = Date().addingTimeInterval(expiresIn)
            oauth["expiresAt"] = NSNumber(value: expiry.timeIntervalSince1970 * 1000)
            creds.expiresAt = expiry
        }
        if let rtExpiresIn = (obj["refresh_token_expires_in"] as? NSNumber)?.doubleValue {
            let expiry = Date().addingTimeInterval(rtExpiresIn)
            oauth["refreshTokenExpiresAt"] = NSNumber(value: expiry.timeIntervalSince1970 * 1000)
            creds.refreshTokenExpiresAt = expiry
        }
        creds.fullPayload["claudeAiOauth"] = oauth

        try persist(creds)
    }

    /// Keychain へ書き戻す。失敗したら復旧用ファイルへ退避してからエラーを投げる。
    private static func persist(_ creds: Credentials) throws {
        guard let data = try? JSONSerialization.data(
                withJSONObject: creds.fullPayload, options: [.sortedKeys]),
              let json = String(data: data, encoding: .utf8)
        else { throw TokenError.keychainWriteFailed }

        let ok = runSecurity([
            "add-generic-password", "-U", "-s", service, "-a", creds.account, "-w", json,
        ]) != nil

        if !ok {
            // ローテート済みの新トークンを失うと再ログインが必要になるため必ず退避する
            let fallback = UsageSnapshot.realHomeDirectory()
                .appendingPathComponent(UsageSnapshot.snapshotDirectory)
                .appendingPathComponent("recovered-credentials.json")
            try? FileManager.default.createDirectory(
                at: fallback.deletingLastPathComponent(), withIntermediateDirectories: true)
            try? data.write(to: fallback, options: [.atomic, .completeFileProtection])
            NSLog("AIUsage: keychain write failed; new credentials saved to \(fallback.path)")
            throw TokenError.keychainWriteFailed
        }
    }

    // MARK: - security(1)

    @discardableResult
    private static func runSecurity(_ args: [String], useStderr: Bool = false) -> String? {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = args
        let out = Pipe(), err = Pipe()
        process.standardOutput = out
        process.standardError = err
        do { try process.run() } catch { return nil }
        let outData = out.fileHandleForReading.readDataToEndOfFile()
        let errData = err.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        let data = useStderr ? errData : outData
        return String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
