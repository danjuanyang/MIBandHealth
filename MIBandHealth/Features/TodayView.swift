import Charts
import SwiftUI

struct TodayView: View {
    @Environment(AppState.self) private var app

    private var today: DaySummary? { app.snapshot.today }
    private var monitor: HealthAnalytics.HealthMonitorResult {
        HealthAnalytics.healthMonitor(days: app.snapshot.days)
    }
    private var load: HealthAnalytics.TrainingLoad {
        HealthAnalytics.trainingLoad(days: app.snapshot.days)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                GlassEffectContainer(spacing: 18) {
                    VStack(spacing: 18) {
                        if let today {
                            hero(today)
                            monitorCard
                            metricsGrid(today)
                            strainCard(today)
                            sleepCard(today)
                            heartRateCard
                        } else {
                            EmptyStateCard(
                                icon: "moon.zzz",
                                title: "还没有数据",
                                message: "下拉刷新同步小米云端数据，昨晚睡眠同步后会生成恢复度。")
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.bottom, 28)
                }
            }
            .background { AuroraBackground() }
            .navigationTitle("今日")
            .navigationBarTitleDisplayMode(.large)
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    Button {
                        Task { await app.sync() }
                    } label: {
                        if app.isSyncing {
                            ProgressView()
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                    }
                    .disabled(app.isSyncing || app.snapshot.isDemo)
                }
            }
            .refreshable { await app.sync() }
        }
    }

    private func hero(_ today: DaySummary) -> some View {
        let zone = HealthAnalytics.recoveryZone(today.recovery)
        let target = HealthAnalytics.targetStrain(
            recovery: today.recovery, monitor: monitor, load: load)
        return GlassCard(radius: 36, tint: Palette.recovery(today.recovery)) {
            VStack(spacing: 16) {
                HStack {
                    VStack(alignment: .leading, spacing: 3) {
                        Text(zone.label)
                            .font(.title3.weight(.bold))
                        Text(zone.advice)
                            .font(.subheadline)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    if let model = app.snapshot.deviceModel {
                        Label(model, systemImage: "applewatch")
                            .font(.caption.weight(.medium))
                            .padding(.horizontal, 10)
                            .padding(.vertical, 6)
                            .glassEffect(.regular, in: .capsule)
                    }
                }
                ScoreRing(score: today.recovery, caption: "恢复度")
                HStack(spacing: 10) {
                    Label("建议负荷 \(Int(target.lowerBound))–\(Int(target.upperBound))%",
                          systemImage: "target")
                    Spacer()
                    Label("当前 \(Int(today.strainPercent.rounded()))% · \(today.strainIndex, specifier: "%.1f")",
                          systemImage: "flame.fill")
                }
                .font(.footnote.weight(.semibold))
                .foregroundStyle(.secondary)
            }
        }
    }

    private var monitorCard: some View {
        let status = monitor.status
        let color: Color = status == .alert ? Palette.coral
            : status == .watch ? Palette.amber : Palette.mint
        return GlassCard(tint: color) {
            HStack(spacing: 14) {
                Image(systemName: status == .normal
                      ? "checkmark.shield.fill" : "exclamationmark.shield.fill")
                    .font(.title2)
                    .foregroundStyle(color)
                    .frame(width: 52, height: 52)
                    .glassEffect(.regular.tint(color.opacity(0.25)), in: .circle)
                VStack(alignment: .leading, spacing: 3) {
                    Text("身体异常雷达 · \(status.label)")
                        .font(.headline)
                    Text(monitor.reasons.isEmpty
                         ? "夜间静息心率、HRV、血氧与呼吸频率都在个人基线内"
                         : monitor.reasons.joined(separator: "；"))
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
                Spacer()
            }
        }
    }

    private func metricsGrid(_ today: DaySummary) -> some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 14),
                            GridItem(.flexible(), spacing: 14)], spacing: 14) {
            MetricTile(icon: "waveform.path.ecg", label: "夜间 HRV",
                       value: today.hrvMs.map { String(Int($0.rounded())) } ?? "—",
                       unit: "ms", detail: hrvDetail, tint: Palette.violet)
            MetricTile(icon: "heart.fill", label: "静息心率",
                       value: today.restingHr.map { String(Int($0.rounded())) } ?? "—",
                       unit: "bpm", detail: rhrDetail, tint: Palette.rose)
            MetricTile(icon: "moon.fill", label: "睡眠",
                       value: today.sleepScore.map(String.init) ?? "—",
                       unit: "分", detail: formatMinutes(today.sleepMin),
                       tint: Palette.sky)
            MetricTile(icon: "lungs.fill", label: "夜间血氧",
                       value: today.spo2Median.map { String(Int($0.rounded())) } ?? "—",
                       unit: "%",
                       detail: today.breathRate.map {
                           "呼吸 \(String(format: "%.1f", $0)) 次/分"
                       },
                       tint: Palette.mint)
            MetricTile(icon: "figure.walk", label: "步数",
                       value: today.steps.formatted(), unit: "步",
                       detail: "活动热量 \(today.calories) 千卡", tint: Palette.amber)
            MetricTile(icon: "brain.head.profile", label: "压力",
                       value: today.stressAvg.map { String(Int($0.rounded())) } ?? "—",
                       unit: "平均",
                       detail: today.stressMax.map { "峰值 \($0)" },
                       tint: Palette.coral)
        }
    }

    private var hrvDetail: String? {
        let baseline = app.snapshot.days.dropLast().suffix(60).compactMap(\.hrvMs)
        guard let today = today?.hrvMs, baseline.count >= 3 else {
            return "基线校准中"
        }
        let geoMean = exp(baseline.map(log).reduce(0, +) / Double(baseline.count))
        let delta = (today / geoMean - 1) * 100
        return "较 60 天基线 \(delta >= 0 ? "+" : "")\(Int(delta.rounded()))%"
    }

    private var rhrDetail: String? {
        let baseline = app.snapshot.days.dropLast().suffix(60).compactMap(\.restingHr)
        guard let today = today?.restingHr, baseline.count >= 3 else {
            return "基线校准中"
        }
        let mean = baseline.reduce(0, +) / Double(baseline.count)
        let delta = today - mean
        return "较基线 \(delta >= 0 ? "+" : "")\(String(format: "%.0f", delta)) bpm"
    }

    private func strainCard(_ today: DaySummary) -> some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 14) {
                SectionTitle(icon: "flame.fill", title: "心血管负荷",
                             trailing: "TRIMP \(Int(today.trimp.rounded()))")
                ForEach(0..<5, id: \.self) { zone in
                    HStack(spacing: 10) {
                        Text("Z\(zone + 1)")
                            .font(.caption.weight(.bold))
                            .frame(width: 26, alignment: .leading)
                        GeometryReader { geo in
                            let maxMinutes = max(1, today.zoneMinutes.max() ?? 1)
                            Capsule()
                                .fill(zoneColor(zone).opacity(0.22))
                                .overlay(alignment: .leading) {
                                    Capsule()
                                        .fill(zoneColor(zone))
                                        .frame(width: geo.size.width
                                               * CGFloat(today.zoneMinutes[zone])
                                               / CGFloat(maxMinutes))
                                }
                        }
                        .frame(height: 10)
                        Text("\(today.zoneMinutes[zone]) 分")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .frame(width: 52, alignment: .trailing)
                    }
                }
                Text("训练平衡 \(load.acwr.map { String(format: "%.2f", $0) } ?? "—") · \(load.statusLabel) · 近 7 天 Z2+ \(load.weeklyZone2PlusMinutes) 分钟")
                    .font(.footnote)
                    .foregroundStyle(.secondary)
            }
        }
    }

    private func zoneColor(_ zone: Int) -> Color {
        [Palette.sky, Palette.mint, Palette.amber, Palette.coral, Palette.rose][zone]
    }

    private func sleepCard(_ today: DaySummary) -> some View {
        GlassCard(tint: Palette.sky) {
            VStack(alignment: .leading, spacing: 14) {
                SectionTitle(icon: "moon.stars.fill", title: "昨晚睡眠",
                             trailing: "\(formatClock(today.bedtime)) → \(formatClock(today.wakeTime))")
                if !app.snapshot.sleepStages.isEmpty {
                    Chart(app.snapshot.sleepStages, id: \.start) { stage in
                        BarMark(
                            xStart: .value("开始", Date(timeIntervalSince1970: TimeInterval(stage.start))),
                            xEnd: .value("结束", Date(timeIntervalSince1970: TimeInterval(stage.end))),
                            y: .value("阶段", stageLabel(stage.stage)))
                        .foregroundStyle(stageColor(stage.stage))
                        .cornerRadius(4)
                    }
                    .chartYAxis {
                        AxisMarks(values: ["清醒", "REM", "浅睡", "深睡"]) { _ in
                            AxisValueLabel()
                        }
                    }
                    .chartXAxis {
                        AxisMarks(values: .stride(by: .hour, count: 2)) { _ in
                            AxisGridLine()
                            AxisValueLabel(format: .dateTime.hour())
                        }
                    }
                    .frame(height: 150)
                }
                HStack(spacing: 16) {
                    sleepStat("深睡", today.deepMin, Palette.violet)
                    sleepStat("REM", today.remMin, Palette.sky)
                    sleepStat("浅睡", today.lightMin, Palette.mint)
                    sleepStat("清醒", today.awakeMin, Palette.amber)
                    Spacer()
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(today.sleepEfficiency.map { "\($0)%" } ?? "—")
                            .font(.system(.headline, design: .rounded).weight(.bold))
                        Text("效率").font(.caption).foregroundStyle(.secondary)
                    }
                }
            }
        }
    }

    private func sleepStat(_ label: String, _ minutes: Int?, _ color: Color) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Circle().fill(color).frame(width: 7, height: 7)
                Text(label).font(.caption).foregroundStyle(.secondary)
            }
            Text(minutes.map { "\($0) 分" } ?? "—")
                .font(.system(.subheadline, design: .rounded).weight(.semibold))
        }
    }

    private func stageLabel(_ stage: Int) -> String {
        switch stage {
        case 3: return "深睡"
        case 4: return "REM"
        case 5: return "清醒"
        default: return "浅睡"
        }
    }

    private func stageColor(_ stage: Int) -> Color {
        switch stage {
        case 3: return Palette.violet
        case 4: return Palette.sky
        case 5: return Palette.amber
        default: return Palette.mint
        }
    }

    private var heartRateCard: some View {
        GlassCard(tint: Palette.rose) {
            VStack(alignment: .leading, spacing: 12) {
                SectionTitle(icon: "heart.fill", title: "今日心率",
                             trailing: app.snapshot.heartRateToday.last
                                 .map { "\($0.bpm) bpm" })
                if app.snapshot.heartRateToday.count > 1 {
                    Chart(app.snapshot.heartRateToday) { sample in
                        AreaMark(
                            x: .value("时间", Date(timeIntervalSince1970: TimeInterval(sample.timestamp))),
                            y: .value("心率", sample.bpm))
                        .foregroundStyle(LinearGradient(
                            colors: [Palette.rose.opacity(0.35), Palette.rose.opacity(0.02)],
                            startPoint: .top, endPoint: .bottom))
                        .interpolationMethod(.catmullRom)
                        LineMark(
                            x: .value("时间", Date(timeIntervalSince1970: TimeInterval(sample.timestamp))),
                            y: .value("心率", sample.bpm))
                        .foregroundStyle(Palette.rose)
                        .interpolationMethod(.catmullRom)
                    }
                    .chartYScale(domain: .automatic(includesZero: false))
                    .frame(height: 170)
                } else {
                    Text("同步后这里会显示全天心率曲线")
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}
