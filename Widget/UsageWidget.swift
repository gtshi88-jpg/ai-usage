import SwiftUI
import WidgetKit

@main
struct AIUsageWidgetBundle: WidgetBundle {
    var body: some Widget {
        AIUsageWidget()
    }
}

struct UsageEntry: TimelineEntry {
    let date: Date
    let snapshot: UsageSnapshot?
}

struct UsageTimelineProvider: TimelineProvider {
    func placeholder(in context: Context) -> UsageEntry {
        UsageEntry(date: Date(), snapshot: .sample)
    }

    func getSnapshot(in context: Context, completion: @escaping (UsageEntry) -> Void) {
        completion(UsageEntry(date: Date(), snapshot: UsageSnapshot.load() ?? .sample))
    }

    func getTimeline(in context: Context, completion: @escaping (Timeline<UsageEntry>) -> Void) {
        // データ更新はアプリ側が値の変化時に reloadAllTimelines で通知する。
        // ここでの .after はアプリが落ちている場合などの保険(予算節約のため15分)。
        let entry = UsageEntry(date: Date(), snapshot: UsageSnapshot.load())
        let next = Date().addingTimeInterval(15 * 60)
        completion(Timeline(entries: [entry], policy: .after(next)))
    }
}

struct AIUsageWidget: Widget {
    var body: some WidgetConfiguration {
        StaticConfiguration(kind: "AIUsageWidget", provider: UsageTimelineProvider()) { entry in
            UsageWidgetView(entry: entry)
                .containerBackground(.fill.tertiary, for: .widget)
        }
        .configurationDisplayName("AI 使用量")
        .description("Claude Code と Codex の使用量を表示します")
        .supportedFamilies([.systemSmall, .systemMedium])
    }
}

struct UsageWidgetView: View {
    @Environment(\.widgetFamily) private var family
    let entry: UsageEntry

    var body: some View {
        if let snapshot = entry.snapshot {
            switch family {
            case .systemSmall: SmallView(snapshot: snapshot)
            default: MediumView(snapshot: snapshot)
            }
        } else {
            VStack(spacing: 6) {
                Image(systemName: "exclamationmark.triangle")
                Text("AI Usage アプリを\n起動してください")
                    .font(.caption)
                    .multilineTextAlignment(.center)
            }
            .foregroundStyle(.secondary)
        }
    }
}

private struct SmallView: View {
    let snapshot: UsageSnapshot

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack(spacing: 5) {
                Image(systemName: "asterisk.circle.fill")
                    .foregroundStyle(.orange)
                Text("Claude Code")
                    .font(.caption.bold())
                Spacer()
            }
            if let p = snapshot.claudePlan.fiveHourPercent {
                percentBar(label: "5時間", percent: p)
                if let w = snapshot.claudePlan.weeklyAllPercent {
                    percentBar(label: "週次", percent: w)
                }
                if let s = snapshot.claudePlan.weeklyScopedPercent {
                    percentBar(
                        label: "週次·\(snapshot.claudePlan.weeklyScopedModel ?? "")",
                        percent: s)
                }
            } else {
                Text(TokenFormatter.cost(snapshot.claude.todayCostUSD))
                    .font(.title3.bold().monospacedDigit())
                Text("\(TokenFormatter.compact(snapshot.claude.todayTotalTokens)) tok 今日")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Divider()

            HStack(spacing: 5) {
                Image(systemName: "chevron.left.forwardslash.chevron.right")
                    .font(.caption2)
                    .foregroundStyle(.teal)
                Text("Codex")
                    .font(.caption.bold())
                Spacer()
            }
            if let limit = snapshot.codex.limits.first {
                percentBar(
                    label: limit.label + (snapshot.codex.isStale ? " ⚠︎" : ""),
                    percent: limit.hasReset ? 0 : limit.usedPercent)
            }
        }
    }
}

/// ラベル + パーセント + バーを1行にまとめた縦積みコンポーネント。
@ViewBuilder
private func percentBar(label: String, percent: Double) -> some View {
    VStack(alignment: .leading, spacing: 1) {
        HStack {
            Text(label)
                .font(.system(size: 10))
                .foregroundStyle(.secondary)
                .lineLimit(1)
            Spacer()
            Text("\(Int(percent))%")
                .font(.system(size: 10, weight: .bold).monospacedDigit())
                .foregroundStyle(percentColor(percent))
        }
        ProgressView(value: min(percent, 100), total: 100)
            .tint(percentColor(percent))
    }
}

private struct MediumView: View {
    let snapshot: UsageSnapshot

    var body: some View {
        HStack(spacing: 14) {
            // Claude パネル
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 5) {
                    Image(systemName: "asterisk.circle.fill")
                        .foregroundStyle(.orange)
                    Text("Claude Code")
                        .font(.caption.bold())
                    if let plan = snapshot.claudePlan.subscriptionType {
                        planBadge(plan)
                    }
                }
                if snapshot.claudePlan.hasData {
                    limitRow(
                        label: "5時間",
                        percent: snapshot.claudePlan.fiveHourPercent,
                        resetsAt: snapshot.claudePlan.fiveHourResetsAt)
                    limitRow(
                        label: "週次·全モデル",
                        percent: snapshot.claudePlan.weeklyAllPercent,
                        resetsAt: snapshot.claudePlan.weeklyAllResetsAt)
                    limitRow(
                        label: "週次·\(snapshot.claudePlan.weeklyScopedModel ?? "")",
                        percent: snapshot.claudePlan.weeklyScopedPercent,
                        resetsAt: snapshot.claudePlan.weeklyScopedResetsAt)
                    if snapshot.claudePlan.isStale {
                        Text("⚠︎ 値が古い可能性")
                            .font(.system(size: 8))
                            .foregroundStyle(.orange)
                    } else {
                        Text("今日 \(TokenFormatter.compact(snapshot.claude.todayTotalTokens)) tok · \(TokenFormatter.cost(snapshot.claude.todayCostUSD))")
                            .font(.system(size: 8))
                            .foregroundStyle(.tertiary)
                    }
                } else {
                    Text(TokenFormatter.cost(snapshot.claude.todayCostUSD))
                        .font(.title2.bold().monospacedDigit())
                    Text("今日 \(TokenFormatter.compact(snapshot.claude.todayTotalTokens)) tok")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                    if snapshot.claudePlan.authExpired {
                        Text("要再ログイン")
                            .font(.system(size: 8))
                            .foregroundStyle(.red)
                    }
                }
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)

            Divider()

            // Codex パネル
            VStack(alignment: .leading, spacing: 6) {
                HStack(spacing: 5) {
                    Image(systemName: "chevron.left.forwardslash.chevron.right")
                        .font(.caption)
                        .foregroundStyle(.teal)
                    Text("Codex")
                        .font(.caption.bold())
                    if let plan = snapshot.codex.planType {
                        planBadge(plan)
                    }
                }
                if snapshot.codex.hasData {
                    ForEach(Array(snapshot.codex.limits.enumerated()), id: \.offset) { _, limit in
                        limitRow(
                            label: limit.label,
                            percent: limit.hasReset ? 0 : limit.usedPercent,
                            resetsAt: limit.resetsAt)
                    }
                    if let recorded = snapshot.codex.rateLimitTimestamp, snapshot.codex.isStale {
                        Text("⚠︎ \(recorded.formatted(date: .abbreviated, time: .shortened)) 時点")
                            .font(.system(size: 8))
                            .foregroundStyle(.orange)
                    }
                } else {
                    Text("データなし")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                }
                Text("今日 \(TokenFormatter.compact(snapshot.codex.todayTotalTokens)) tok")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                Spacer(minLength: 0)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    @ViewBuilder
    private func limitRow(label: String, percent: Double?, resetsAt: Date?) -> some View {
        if let percent {
            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(label)
                        .font(.caption2)
                    Spacer()
                    Text("\(Int(percent))%")
                        .font(.caption2.bold().monospacedDigit())
                        .foregroundStyle(percentColor(percent))
                }
                ProgressView(value: min(percent, 100), total: 100)
                    .tint(percentColor(percent))
                if let resetsAt {
                    Text("リセット \(resetsAt.formatted(date: .omitted, time: .shortened))")
                        .font(.system(size: 8))
                        .foregroundStyle(.tertiary)
                }
            }
        }
    }
}

@ViewBuilder
private func planBadge(_ plan: String) -> some View {
    Text(plan)
        .font(.system(size: 8))
        .padding(.horizontal, 4)
        .padding(.vertical, 1)
        .background(.quaternary, in: Capsule())
}

private func percentColor(_ percent: Double) -> Color {
    switch percent {
    case ..<50: .green
    case ..<80: .orange
    default: .red
    }
}

extension UsageSnapshot {
    static let sample: UsageSnapshot = {
        var claude = ClaudeUsage()
        claude.todayInputTokens = 250_000
        claude.todayOutputTokens = 80_000
        claude.todayCacheReadTokens = 900_000
        claude.todayCostUSD = 12.34
        claude.todayMessages = 210
        claude.fiveHourTokens = 620_000
        var plan = ClaudePlanUsage()
        plan.fiveHourPercent = 47
        plan.fiveHourResetsAt = Date().addingTimeInterval(3600 * 3)
        plan.weeklyAllPercent = 15
        plan.weeklyAllResetsAt = Date().addingTimeInterval(3600 * 24 * 3)
        plan.weeklyScopedPercent = 17
        plan.weeklyScopedModel = "Fable"
        plan.weeklyScopedResetsAt = Date().addingTimeInterval(3600 * 24 * 3)
        plan.subscriptionType = "pro"
        var codex = CodexUsage()
        codex.todayTotalTokens = 350_000
        codex.limits = [
            CodexRateLimit(
                usedPercent: 41, windowMinutes: 300,
                resetsAt: Date().addingTimeInterval(3600 * 2)),
            CodexRateLimit(
                usedPercent: 6, windowMinutes: 10080,
                resetsAt: Date().addingTimeInterval(3600 * 24 * 5)),
        ]
        codex.planType = "plus"
        codex.rateLimitTimestamp = Date()
        return UsageSnapshot(
            generatedAt: Date(), claude: claude, claudePlan: plan, codex: codex)
    }()
}
