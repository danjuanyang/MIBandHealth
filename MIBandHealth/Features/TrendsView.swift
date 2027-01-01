import Charts
import SwiftUI

struct TrendsView: View {
    @Environment(AppState.self) private var app
    @State private var range = 30

    private var days: [DaySummary] { Array(app.snapshot.days.suffix(range)) }

    var body: some View {
        NavigationStack {
            ScrollView {
                GlassEffectContainer(spacing: 18) {
                    VStack(spacing: 18) {
                        Picker("范围", selection: $range) {
                            Text("7 天").tag(7)
                            Text("30 天").tag(30)
                            Text("60 天").tag(60)
                        }
                        .pickerStyle(.segmented)
                        .glassEffect(.regular, in: .capsule)

                        if days.count < 2 {
                            EmptyStateCard(icon: "chart.line.uptrend.xyaxis",
                                           title: "趋势还在积累",
                                           message: "同步 60 天历史后，这里会显示个人基线趋势。")
                        } else {
                            recoveryChart
                            hrvChart
                            comparisonCard
                            sleepChart
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.bottom, 28)
                }
            }
            .background { AuroraBackground() }
            .navigationTitle("趋势")
        }
    }

    private func date(_ day: DaySummary) -> Date {
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.timeZone = TimeZone.current
        return formatter.date(from: day.date) ?? Date()
    }

    private var recoveryChart: some View {
        GlassCard(tint: Palette.mint) {
            VStack(alignment: .leading, spacing: 12) {
                SectionTitle(icon: "leaf.fill", title: "恢复度与负荷")
                Chart(days) { day in
                    if let recovery = day.recovery {
                        BarMark(x: .value("日期", date(day), unit: .day),
                                y: .value("恢复度", recovery))
                        .foregroundStyle(Palette.recovery(recovery).opacity(0.75))
                        .cornerRadius(3)
                    }
                    LineMark(x: .value("日期", date(day), unit: .day),
                             y: .value("负荷", day.strainPercent))
                    .foregroundStyle(Palette.coral)
                    .interpolationMethod(.catmullRom)
                    .symbol(.circle)
                    .symbolSize(18)
                }
                .chartYScale(domain: 0...100)
                .frame(height: 200)
                HStack(spacing: 16) {
                    legend(Palette.mint, "恢复度")
                    legend(Palette.coral, "负荷 %")
                }
            }
        }
    }

    private var hrvChart: some View {
        GlassCard(tint: Palette.violet) {
            VStack(alignment: .leading, spacing: 12) {
                SectionTitle(icon: "waveform.path.ecg", title: "夜间 HRV 与静息心率")
                Chart(days) { day in
                    if let hrv = day.hrvMs {
                        LineMark(x: .value("日期", date(day), unit: .day),
                                 y: .value("HRV", hrv))
                        .foregroundStyle(Palette.violet)
                        .interpolationMethod(.catmullRom)
                        .symbol(.circle)
                        .symbolSize(16)
                    }
                    if let rhr = day.restingHr {
                        LineMark(x: .value("日期", date(day), unit: .day),
                                 y: .value("静息心率", rhr))
                        .foregroundStyle(Palette.rose)
                        .interpolationMethod(.catmullRom)
                        .symbol(.diamond)
                        .symbolSize(16)
                    }
                }
                .chartYScale(domain: .automatic(includesZero: false))
                .frame(height: 190)
                HStack(spacing: 16) {
                    legend(Palette.violet, "HRV ms")
                    legend(Palette.rose, "静息心率 bpm")
                }
            }
        }
    }

    private var sleepChart: some View {
        GlassCard(tint: Palette.sky) {
            VStack(alignment: .leading, spacing: 12) {
                SectionTitle(icon: "moon.fill", title: "睡眠时长")
                Chart(days) { day in
                    if let sleep = day.sleepMin {
                        BarMark(x: .value("日期", date(day), unit: .day),
                                y: .value("小时", Double(sleep) / 60))
                        .foregroundStyle(Palette.sky.opacity(0.8))
                        .cornerRadius(3)
                    }
                    RuleMark(y: .value("目标", Double(app.profile.sleepNeedMin) / 60))
                        .foregroundStyle(Palette.amber)
                        .lineStyle(StrokeStyle(lineWidth: 1.5, dash: [5, 4]))
                }
                .frame(height: 180)
            }
        }
    }

    private var comparisonCard: some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 14) {
                SectionTitle(icon: "tablecells", title: "今日 vs 7 天 vs 30 天")
                Grid(alignment: .leading, horizontalSpacing: 14, verticalSpacing: 10) {
                    GridRow {
                        Text("指标").foregroundStyle(.secondary)
                        Text("今日").gridColumnAlignment(.trailing)
                        Text("7 天均值").gridColumnAlignment(.trailing)
                        Text("30 天均值").gridColumnAlignment(.trailing)
                    }
                    .font(.caption.weight(.semibold))
                    compareRow("恢复度", { $0.recovery.map(Double.init) }, format: "%.0f")
                    compareRow("HRV ms", { $0.hrvMs }, format: "%.0f")
                    compareRow("静息心率", { $0.restingHr }, format: "%.0f")
                    compareRow("睡眠分", { $0.sleepScore.map(Double.init) }, format: "%.0f")
                    compareRow("负荷 %", { $0.strainPercent }, format: "%.0f")
                    compareRow("步数", { Double($0.steps) }, format: "%.0f")
                    compareRow("压力", { $0.stressAvg }, format: "%.0f")
                }
                .font(.subheadline)
            }
        }
    }

    private func compareRow(_ label: String,
                            _ pick: @escaping (DaySummary) -> Double?,
                            format: String) -> some View {
        let all = app.snapshot.days
        func average(_ slice: ArraySlice<DaySummary>) -> String {
            let values = slice.compactMap(pick)
            guard !values.isEmpty else { return "—" }
            return String(format: format, values.reduce(0, +) / Double(values.count))
        }
        // Prior windows exclude today so it doesn't dilute its own baseline.
        let prior7 = all.dropLast().suffix(7)
        let prior30 = all.dropLast().suffix(30)
        return GridRow {
            Text(label)
            Text(all.last.flatMap(pick).map { String(format: format, $0) } ?? "—")
                .fontWeight(.semibold)
            Text(average(prior7)).foregroundStyle(.secondary)
            Text(average(prior30)).foregroundStyle(.secondary)
        }
    }

    private func legend(_ color: Color, _ label: String) -> some View {
        HStack(spacing: 5) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
    }
}

