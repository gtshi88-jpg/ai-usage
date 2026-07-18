import SwiftUI
import WidgetKit

@main
struct AIUsageApp: App {
    @StateObject private var store = UsageStore()

    var body: some Scene {
        MenuBarExtra {
            MenuContent(store: store)
        } label: {
            Text(store.menuBarTitle)
        }
    }
}

struct MenuContent: View {
    @ObservedObject var store: UsageStore

    var body: some View {
        if let snapshot = store.snapshot {
            Section("Claude Code プラン使用量") {
                if let p = snapshot.claudePlan.fiveHourPercent {
                    Text("5時間制限: \(Int(p))%")
                }
                if let p = snapshot.claudePlan.weeklyAllPercent {
                    Text("週次・全モデル: \(Int(p))%")
                }
                if let p = snapshot.claudePlan.weeklyScopedPercent {
                    Text("週次・\(snapshot.claudePlan.weeklyScopedModel ?? "モデル"): \(Int(p))%")
                }
                if let error = snapshot.claudePlan.lastError {
                    Text("⚠️ \(error)")
                }
                if let fetchedAt = snapshot.claudePlan.fetchedAt, snapshot.claudePlan.isStale {
                    Text("⚠️ 上記は \(fetchedAt.formatted(date: .abbreviated, time: .shortened)) 時点")
                }
            }
            Section("Claude Code(今日のトークン)") {
                Text("トークン: \(TokenFormatter.compact(snapshot.claude.todayTotalTokens))")
                Text("推定コスト: \(TokenFormatter.cost(snapshot.claude.todayCostUSD))")
            }
            Section("Codex") {
                ForEach(Array(snapshot.codex.limits.enumerated()), id: \.offset) { _, limit in
                    if limit.hasReset {
                        Text("\(limit.label)枠: リセット済み")
                    } else {
                        Text("\(limit.label)枠: \(Int(limit.usedPercent))% 使用")
                    }
                }
                if let recorded = snapshot.codex.rateLimitTimestamp, snapshot.codex.isStale {
                    Text("⚠️ 上記は \(recorded.formatted(date: .abbreviated, time: .shortened)) 時点")
                    Text("(Codex 実行中しか記録されません)")
                }
                Text("今日: \(TokenFormatter.compact(snapshot.codex.todayTotalTokens)) tok")
            }
            Divider()
            Text("更新: \(snapshot.generatedAt.formatted(date: .omitted, time: .shortened))")
        } else {
            Text("集計中…")
        }
        Divider()
        Button("今すぐ更新") { store.refresh() }
        Button("終了") { NSApplication.shared.terminate(nil) }
            .keyboardShortcut("q")
    }
}

@MainActor
final class UsageStore: ObservableObject {
    @Published var snapshot: UsageSnapshot?

    private let claudeCollector = ClaudeCollector()
    private let codexCollector = CodexCollector()
    private var timer: Timer?
    private var isRefreshing = false

    var menuBarTitle: String {
        guard let s = snapshot else { return "AI …" }
        var parts: [String] = []
        if let p = s.claudePlan.fiveHourPercent {
            // 古い値をそのまま出すと最新に見えてしまうので印を付ける
            parts.append(s.claudePlan.isStale ? "C \(Int(p))%⚠︎" : "C \(Int(p))%")
        } else {
            parts.append("C \(TokenFormatter.cost(s.claude.todayCostUSD))")
        }
        if let limit = s.codex.limits.first, !limit.hasReset {
            parts.append(s.codex.isStale ? "X \(Int(limit.usedPercent))%⚠︎" : "X \(Int(limit.usedPercent))%")
        }
        return parts.joined(separator: " · ")
    }

    // WidgetKit は 1 日あたりの再描画回数に上限(概ね 40〜70 回/日)があるため、
    // reloadAllTimelines を高頻度で呼ぶとウィジェットが凍結する。5 分間隔に抑える。
    private static let refreshInterval: TimeInterval = 300

    init() {
        snapshot = UsageSnapshot.load()
        refresh()
        timer = Timer.scheduledTimer(
            withTimeInterval: Self.refreshInterval, repeats: true
        ) { [weak self] _ in
            Task { @MainActor in self?.refresh() }
        }
    }

    /// ウィジェットに表示される値のいずれかが変わったかどうか。
    private static func displayedValuesChanged(_ a: UsageSnapshot, _ b: UsageSnapshot) -> Bool {
        a.claudePlan.fiveHourPercent != b.claudePlan.fiveHourPercent
            || a.claudePlan.weeklyAllPercent != b.claudePlan.weeklyAllPercent
            || a.claudePlan.weeklyScopedPercent != b.claudePlan.weeklyScopedPercent
            || a.claudePlan.authExpired != b.claudePlan.authExpired
            || TokenFormatter.compact(a.claude.todayTotalTokens)
                != TokenFormatter.compact(b.claude.todayTotalTokens)
            || TokenFormatter.cost(a.claude.todayCostUSD)
                != TokenFormatter.cost(b.claude.todayCostUSD)
            || a.codex.limits != b.codex.limits
            || a.codex.isStale != b.codex.isStale
            || TokenFormatter.compact(a.codex.todayTotalTokens)
                != TokenFormatter.compact(b.codex.todayTotalTokens)
    }

    func refresh() {
        guard !isRefreshing else { return }
        isRefreshing = true
        let previousPlan = snapshot?.claudePlan ?? ClaudePlanUsage()
        Task { [claudeCollector, codexCollector] in
            // isRefreshing が立ちっぱなしになると以後の更新が全て無視されるため必ず戻す
            defer { self.isRefreshing = false }

            let now = Date()
            // ログ集計とサブプロセス起動はバックグラウンドで回す
            let (claude, codex) = await Task.detached(priority: .utility) {
                let claude = claudeCollector.collect(now: now)
                var codex = codexCollector.collect(now: now)
                // ログの値は「最後に Codex を実行した時点」のものなので、
                // 取れるなら app-server 経由の最新値で上書きする
                if let live = CodexAppServer.fetchRateLimits() {
                    codex.limits = live.limits
                    codex.planType = live.planType ?? codex.planType
                    codex.rateLimitTimestamp = Date()
                }
                return (claude, codex)
            }.value
            let claudePlan = await PlanUsageFetcher.fetch(previous: previousPlan)

            let snapshot = UsageSnapshot(
                generatedAt: now, claude: claude, claudePlan: claudePlan, codex: codex)
            try? snapshot.save()

            // WidgetKit の再描画予算(約40〜70回/日)を浪費しないよう、
            // ウィジェットに表示される値が実際に変わった時だけリロードを要求する
            let previous = self.snapshot
            self.snapshot = snapshot
            if previous == nil || Self.displayedValuesChanged(previous!, snapshot) {
                WidgetCenter.shared.reloadAllTimelines()
            }
        }
    }
}
