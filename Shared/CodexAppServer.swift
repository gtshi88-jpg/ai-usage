import Foundation

/// Codex 本体の app-server(JSON-RPC / stdio)に `account/rateLimits/read` を投げて
/// **最新の**レート制限を取得する。
///
/// なぜ HTTP を直接叩かないか:
/// `https://chatgpt.com/backend-api/codex/usage` が本来のエンドポイントだが、
/// chatgpt.com の Cloudflare は TLS 指紋でボットを判定するため、curl / URLSession からは
/// ヘッダーを揃えても 403 になる。Codex 自身の HTTP クライアントに取りに行かせるのが
/// 唯一安定する方法。
///
/// ログ(~/.codex/sessions)から読む方法もあるが、それは「最後に Codex を実行した時点」の
/// 値しか得られない(しかも Codex は新しめの版で rollout ログを書かなくなる場面がある)。
enum CodexAppServer {
    struct Result {
        var limits: [CodexRateLimit]
        var planType: String?
    }

    static func fetchRateLimits(timeout: TimeInterval = 30) -> Result? {
        guard let binary = locateBinary() else { return nil }

        let process = Process()
        process.executableURL = binary
        process.arguments = ["app-server"]
        let stdin = Pipe(), stdout = Pipe()
        process.standardInput = stdin
        process.standardOutput = stdout
        process.standardError = Pipe()

        do { try process.run() } catch { return nil }
        defer {
            if process.isRunning { process.terminate() }
        }

        // initialize → rateLimits/read の順に送る
        let requests = [
            #"{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"clientInfo":{"name":"AIUsage","title":"AIUsage","version":"1.0"}}}"#,
            #"{"jsonrpc":"2.0","id":2,"method":"account/rateLimits/read","params":{}}"#,
        ]
        for request in requests {
            guard let data = (request + "\n").data(using: .utf8) else { return nil }
            do {
                try stdin.fileHandleForWriting.write(contentsOf: data)
            } catch {
                return nil
            }
        }

        let result = readResponse(from: stdout, matchingID: 2, timeout: timeout)
        if process.isRunning { process.terminate() }
        return result
    }

    /// id が一致する JSON-RPC 応答を 1 行ずつ探す。timeout を過ぎたら諦める。
    private static func readResponse(from pipe: Pipe, matchingID id: Int, timeout: TimeInterval)
        -> Result?
    {
        let semaphore = DispatchSemaphore(value: 0)
        var found: Result?
        let handle = pipe.fileHandleForReading

        DispatchQueue.global(qos: .utility).async {
            var buffer = Data()
            while true {
                let chunk = handle.availableData
                if chunk.isEmpty { break }  // EOF
                buffer.append(chunk)

                while let newline = buffer.firstIndex(of: 0x0A) {
                    let line = buffer[buffer.startIndex..<newline]
                    buffer = Data(buffer[buffer.index(after: newline)...])
                    guard !line.isEmpty,
                          let obj = try? JSONSerialization.jsonObject(with: Data(line))
                            as? [String: Any],
                          (obj["id"] as? NSNumber)?.intValue == id
                    else { continue }
                    found = parse(obj)
                    semaphore.signal()
                    return
                }
            }
            semaphore.signal()
        }

        _ = semaphore.wait(timeout: .now() + timeout)
        return found
    }

    private static func parse(_ response: [String: Any]) -> Result? {
        guard let result = response["result"] as? [String: Any],
              let rateLimits = result["rateLimits"] as? [String: Any]
        else { return nil }

        // primary / secondary は枠の種類ではなく並び順。window から意味を導出する。
        let limits = ["primary", "secondary"].compactMap { key -> CodexRateLimit? in
            guard let dict = rateLimits[key] as? [String: Any],
                  let percent = (dict["usedPercent"] as? NSNumber)?.doubleValue
            else { return nil }
            var resetsAt: Date?
            if let epoch = (dict["resetsAt"] as? NSNumber)?.doubleValue {
                resetsAt = Date(timeIntervalSince1970: epoch)
            }
            return CodexRateLimit(
                usedPercent: percent,
                windowMinutes: (dict["windowDurationMins"] as? NSNumber)?.intValue,
                resetsAt: resetsAt)
        }
        guard !limits.isEmpty else { return nil }
        return Result(limits: limits, planType: rateLimits["planType"] as? String)
    }

    /// codex の実行ファイルを探す。
    /// GUI アプリの PATH は最小限(/usr/bin:/bin:…)なので `which` に頼れない。
    /// npm 版は `codex` が node スクリプトなので、**node 不要の vendored バイナリ**を優先する。
    private static func locateBinary() -> URL? {
        let fm = FileManager.default
        let home = UsageSnapshot.realHomeDirectory()
        var candidates: [URL] = []

        // 1. fnm/npm 配下の vendored バイナリ(ユーザが実際に使う最新版)
        let fnmRoot = home.appendingPathComponent(".local/share/fnm/node-versions")
        if let versions = try? fm.contentsOfDirectory(
            at: fnmRoot, includingPropertiesForKeys: nil) {
            for version in versions.sorted(by: { $0.path > $1.path }) {
                let vendor = version.appendingPathComponent(
                    "installation/lib/node_modules/@openai/codex/node_modules/@openai/codex-darwin-arm64/vendor")
                if let arches = try? fm.contentsOfDirectory(
                    at: vendor, includingPropertiesForKeys: nil) {
                    for arch in arches {
                        candidates.append(arch.appendingPathComponent("bin/codex"))
                    }
                }
            }
        }
        // 2. グローバル npm / Homebrew / 手動インストール
        candidates += [
            URL(fileURLWithPath: "/opt/homebrew/bin/codex"),
            URL(fileURLWithPath: "/usr/local/bin/codex"),
            home.appendingPathComponent(".codex/bin/codex"),
        ]

        for candidate in candidates where fm.isExecutableFile(atPath: candidate.path) {
            return candidate
        }
        return nil
    }
}
