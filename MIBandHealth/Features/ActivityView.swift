import SwiftUI

struct ActivityView: View {
    @Environment(AppState.self) private var app

    private var load: HealthAnalytics.TrainingLoad {
        HealthAnalytics.trainingLoad(days: app.snapshot.days)
    }
    private var vo2: Double? {
        HealthAnalytics.vo2Max(
            workouts: app.snapshot.workouts,
            restingHr: app.snapshot.days.suffix(60).compactMap(\.restingHr)
                .last,
            profile: app.profile)
    }

    var body: some View {
        NavigationStack {
            ScrollView {
                GlassEffectContainer(spacing: 18) {
                    VStack(spacing: 18) {
                        summaryGrid
                        if app.snapshot.workouts.isEmpty {
                            EmptyStateCard(icon: "figure.run",
                                           title: "暂无运动记录",
                                           message: "手环记录的跑步、骑行、健走等运动会显示在这里。")
                        } else {
                            ForEach(app.snapshot.workouts.sorted { $0.start > $1.start }) { workout in
                                workoutCard(workout)
                            }
                        }
                    }
                    .padding(.horizontal, 18)
                    .padding(.bottom, 28)
                }
            }
            .background { AuroraBackground() }
            .navigationTitle("活动")
        }
    }

    private var summaryGrid: some View {
        LazyVGrid(columns: [GridItem(.flexible(), spacing: 14),
                            GridItem(.flexible(), spacing: 14)], spacing: 14) {
            MetricTile(icon: "scale.3d", label: "训练平衡 ACWR",
                       value: load.acwr.map { String(format: "%.2f", $0) } ?? "—",
                       detail: load.statusLabel, tint: Palette.coral)
            MetricTile(icon: "heart.circle.fill", label: "每周有氧",
                       value: String(load.weeklyZone2PlusMinutes), unit: "分钟",
                       detail: "Z2+ · 目标 150 分钟", tint: Palette.mint)
            MetricTile(icon: "lungs.fill", label: "VO₂ max 推估",
                       value: vo2.map { String(format: "%.1f", $0) } ?? "—",
                       unit: "ml/kg/min",
                       detail: vo2 == nil ? "需要近 60 天户外跑记录" : "基于户外跑 ACSM 公式",
                       tint: Palette.sky)
            MetricTile(icon: "flame.fill", label: "急性负荷",
                       value: String(Int(load.acute.rounded())), unit: "TRIMP",
                       detail: "慢性基线 \(Int(load.chronic.rounded()))",
                       tint: Palette.amber)
        }
    }

    private func workoutCard(_ workout: WorkoutRecord) -> some View {
        GlassCard {
            VStack(alignment: .leading, spacing: 12) {
                HStack(spacing: 12) {
                    Image(systemName: workout.symbol)
                        .font(.title3.weight(.semibold))
                        .foregroundStyle(Palette.mint)
                        .frame(width: 48, height: 48)
                        .glassEffect(.regular.tint(Palette.mint.opacity(0.22)),
                                     in: .circle)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(workout.displayName).font(.headline)
                        Text(dateLabel(workout.start))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                    }
                    Spacer()
                    Text(durationLabel(workout.durationSec))
                        .font(.system(.headline, design: .rounded).weight(.bold))
                }
                HStack(spacing: 18) {
                    if let distance = workout.distanceM {
                        stat("距离", String(format: "%.2f km", Double(distance) / 1000))
                    }
                    if let pace = workout.avgPaceSecPerKm {
                        stat("配速", "\(pace / 60)'\(String(format: "%02d", pace % 60))\"/km")
                    }
                    if let avgHr = workout.avgHr {
                        stat("平均心率", "\(avgHr) bpm")
                    }
                    if let calories = workout.calories {
                        stat("热量", "\(calories) 千卡")
                    }
                    Spacer()
                }
                if workout.zonesSec.reduce(0, +) > 0 {
                    zoneBar(workout.zonesSec)
                }
            }
        }
    }

    private func stat(_ label: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(value).font(.subheadline.weight(.semibold))
            Text(label).font(.caption).foregroundStyle(.secondary)
        }
    }

    private func zoneBar(_ zones: [Int]) -> some View {
        let total = max(1, zones.reduce(0, +))
        let colors = [Palette.sky, Palette.mint, Palette.amber,
                      Palette.coral, Palette.rose]
        return GeometryReader { geo in
            HStack(spacing: 2) {
                ForEach(0..<5, id: \.self) { zone in
                    Capsule()
                        .fill(colors[zone])
                        .frame(width: max(0, geo.size.width
                                          * CGFloat(zones[zone]) / CGFloat(total) - 2))
                }
            }
        }
        .frame(height: 8)
    }

    private func dateLabel(_ timestamp: Int64) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "M月d日 HH:mm"
        return formatter.string(from: Date(timeIntervalSince1970: TimeInterval(timestamp)))
    }

    private func durationLabel(_ seconds: Int) -> String {
        let minutes = seconds / 60
        return minutes >= 60 ? "\(minutes / 60) 小时 \(minutes % 60) 分"
                             : "\(minutes) 分钟"
    }
}
