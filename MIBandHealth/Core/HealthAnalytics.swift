import Foundation

/// Health metrics engine. Formulas ported from the miband-pulse
/// "Metrics and Algorithms" wiki / `packages/core/src/analytics/`
/// (CC BY-NC-SA 4.0 — see NOTICE.md). Not a medical device.
enum HealthAnalytics {

    // MARK: Aggregation: raw streams -> per-day summaries

    static func aggregate(heartRate: [HeartRateSample],
                          restingHr: [String: Double],
                          sleep: [SleepSession],
                          spo2: [(timestamp: Int64, value: Int)],
                          stress: [(timestamp: Int64, value: Int)],
                          steps: [(timestamp: Int64, total: Int, tzOffsetMin: Int?)],
                          calories: [(timestamp: Int64, total: Int, tzOffsetMin: Int?)],
                          profile: UserProfile) -> [DaySummary] {
        var days: [String: DaySummary] = [:]
        func day(_ key: String) -> DaySummary {
            days[key] ?? DaySummary(date: key)
        }

        // Sleep: merge segments ≤3h apart into episodes, attribute by wake
        // date; longest ≥180min episode is the main sleep, rest are naps.
        let episodes = groupSleepEpisodes(sleep)
        var mainByDate: [String: SleepSession] = [:]
        for episode in episodes {
            let key = DayKey.string(timestamp: episode.end,
                                    tzOffsetMin: episode.tzOffsetMin)
            var summary = day(key)
            if episode.durationMin >= 180 {
                if let existing = mainByDate[key], existing.durationMin >= episode.durationMin {
                    summary.napMin += episode.durationMin
                } else {
                    if let existing = mainByDate[key] {
                        summary.napMin += existing.durationMin
                    }
                    mainByDate[key] = episode
                }
            } else {
                summary.napMin += episode.durationMin
            }
            days[key] = summary
        }
        for (key, main) in mainByDate {
            var summary = day(key)
            summary.sleepMin = main.durationMin
            summary.deepMin = main.deepMin
            summary.lightMin = main.lightMin
            summary.remMin = main.remMin
            summary.awakeMin = main.awakeMin
            summary.sleepEfficiency = main.efficiency
            summary.bedtime = main.start
            summary.wakeTime = main.end
            if let hrv = main.avgHrvMs, (5...300).contains(hrv) {
                summary.hrvMs = hrv
            }
            summary.breathRate = main.breathRate
            // Night SpO2 median inside the main sleep window (≥3 readings).
            let night = spo2.filter { $0.timestamp >= main.start && $0.timestamp <= main.end }
                .map { Double($0.value) }
            if night.count >= 3 { summary.spo2Median = median(night) }
            // RHR fallback layer 2: main-sleep average HR.
            if summary.restingHr == nil, let avgHr = main.avgHr {
                summary.restingHr = Double(avgHr)
            }
            days[key] = summary
        }

        for (key, bpm) in restingHr {
            var summary = day(key)
            summary.restingHr = bpm // layer 1: band-reported wins
            days[key] = summary
        }

        for bucket in steps {
            let key = DayKey.string(timestamp: bucket.timestamp,
                                    tzOffsetMin: bucket.tzOffsetMin)
            var summary = day(key)
            summary.steps += bucket.total
            days[key] = summary
        }
        for bucket in calories {
            let key = DayKey.string(timestamp: bucket.timestamp,
                                    tzOffsetMin: bucket.tzOffsetMin)
            var summary = day(key)
            summary.calories += bucket.total
            days[key] = summary
        }

        var stressByDay: [String: [Int]] = [:]
        for sample in stress {
            stressByDay[DayKey.string(timestamp: sample.timestamp, tzOffsetMin: nil),
                        default: []].append(sample.value)
        }
        for (key, values) in stressByDay {
            var summary = day(key)
            summary.stressAvg = Double(values.reduce(0, +)) / Double(values.count)
            summary.stressMax = values.max()
            days[key] = summary
        }

        // Strain per day from continuous HR (Banister TRIMP).
        var hrByDay: [String: [HeartRateSample]] = [:]
        for sample in heartRate {
            hrByDay[DayKey.string(timestamp: sample.timestamp, tzOffsetMin: nil),
                    default: []].append(sample)
        }
        let sortedKeys = days.keys.sorted()
        for (index, key) in sortedKeys.enumerated() {
            var summary = days[key]!
            let samples = (hrByDay[key] ?? []).sorted { $0.timestamp < $1.timestamp }
            // RHR fallback layer 3: P10 of minute-averaged HR over ≥6h span.
            if summary.restingHr == nil, samples.count >= 12,
               let first = samples.first, let last = samples.last,
               last.timestamp - first.timestamp >= 6 * 3600 {
                var minuteAvg: [Int64: [Int]] = [:]
                for s in samples { minuteAvg[s.timestamp / 60, default: []].append(s.bpm) }
                if minuteAvg.count >= 12 {
                    let avgs = minuteAvg.values
                        .map { Double($0.reduce(0, +)) / Double($0.count) }.sorted()
                    summary.restingHr = avgs[Int(Double(avgs.count - 1) * 0.10)]
                }
            }
            let baselineRhr = summary.restingHr
                ?? priorBaseline(sortedKeys: sortedKeys, days: days,
                                 before: index, pick: \.restingHr)
                ?? 60
            let strain = strain(samples: samples, restingHr: baselineRhr, profile: profile)
            summary.trimp = strain.trimp
            summary.strainPercent = strain.percent
            summary.zoneMinutes = strain.zoneMinutes
            days[key] = summary
        }

        // Sleep score needs prior-day debt/strain; recovery needs baselines.
        var ordered = sortedKeys.compactMap { days[$0] }
        for index in ordered.indices {
            let prior = index > 0 ? ordered[index - 1] : nil
            ordered[index].sleepScore = sleepScore(day: ordered[index],
                                                   prior: prior, profile: profile)
        }
        for index in ordered.indices {
            ordered[index].recovery = recovery(days: ordered, index: index)
        }
        return ordered
    }

    private static func groupSleepEpisodes(_ sessions: [SleepSession]) -> [SleepSession] {
        var out: [SleepSession] = []
        for session in sessions.sorted(by: { $0.start < $1.start }) {
            if var last = out.last, session.start - last.end <= 3 * 3600,
               session.start >= last.start {
                // Same night, split by a wake-up: merge.
                last.end = max(last.end, session.end)
                last.inBedEnd = max(last.inBedEnd, session.inBedEnd)
                last.durationMin += session.durationMin
                last.deepMin += session.deepMin
                last.lightMin += session.lightMin
                last.remMin += session.remMin
                last.awakeMin += session.awakeMin
                last.stages += session.stages
                if last.avgHrvMs == nil { last.avgHrvMs = session.avgHrvMs }
                if last.breathRate == nil { last.breathRate = session.breathRate }
                out[out.count - 1] = last
            } else {
                out.append(session)
            }
        }
        return out
    }

    private static func priorBaseline(sortedKeys: [String], days: [String: DaySummary],
                                      before index: Int,
                                      pick: KeyPath<DaySummary, Double?>) -> Double? {
        let prior = sortedKeys[..<index].suffix(60)
            .compactMap { days[$0]?[keyPath: pick] }
        guard !prior.isEmpty else { return nil }
        return prior.reduce(0, +) / Double(prior.count)
    }

    // MARK: Strain (Banister TRIMP)

    static func strain(samples: [HeartRateSample], restingHr: Double,
                       profile: UserProfile)
        -> (trimp: Double, percent: Double, zoneMinutes: [Int]) {
        let maxHr = Double(profile.maxHr)
        let (a, k) = profile.sex.banister
        var trimp = 0.0
        var zoneSec = [Double](repeating: 0, count: 5)
        var previous: HeartRateSample?
        for sample in samples {
            defer { previous = sample }
            guard let prev = previous else { continue }
            let gapSec = Double(sample.timestamp - prev.timestamp)
            guard gapSec > 0 else { continue }
            let minutes: Double
            let hr: Double
            if gapSec > 900 {
                // Off-wrist gap: count one slice only, never interpolate.
                minutes = gapSec < 60 ? gapSec / 60 : 1
                hr = Double(sample.bpm)
            } else {
                minutes = min(10, gapSec / 60)
                hr = (Double(prev.bpm) + Double(sample.bpm)) / 2
            }
            let hrr = min(1.05, max(0, (hr - restingHr) / max(40, maxHr - restingHr)))
            if hrr >= 0.5 {
                let zone = min(4, Int((hrr - 0.5) / 0.1))
                zoneSec[zone] += minutes * 60
            }
            guard hrr > 0.25 else { continue }
            let t = min(1, (hrr - 0.25) / 0.25)
            let weight = 0.12 + 0.88 * t * t
            trimp += minutes * weight * hrr * a * exp(k * hrr)
        }
        let percent = min(100, log(1 + trimp / 14) / log(1 + 240.0 / 14) * 100)
        return (trimp, percent, zoneSec.map { Int(($0 / 60).rounded()) })
    }

    // MARK: Sleep score

    static func sleepScore(day: DaySummary, prior: DaySummary?,
                           profile: UserProfile) -> Int? {
        guard let sleepMin = day.sleepMin, sleepMin >= 180 else { return nil }
        // Dynamic need: base + 40% of prior deficit (≤90) + prior strain (≤45).
        var need = Double(profile.sleepNeedMin)
        if let priorSleep = prior?.sleepMin {
            let deficit = max(0, Double(profile.sleepNeedMin) - Double(priorSleep))
            need += min(90, (0.4 * deficit).rounded())
        }
        if let priorStrain = prior?.strainPercent, priorStrain > 40 {
            need += min(45, ((priorStrain - 40) / 60 * 45).rounded())
        }
        let effective = Double(sleepMin) + (0.35 * Double(day.napMin)).rounded()
        let ratio = min(1, effective / max(180, need))
        let durationScore = pow(ratio, 1.85) * 100

        let staged = Double((day.deepMin ?? 0) + (day.lightMin ?? 0) + (day.remMin ?? 0))
        let stageScore: Double
        if staged > 0 {
            let deep = min(100, Double(day.deepMin ?? 0) / (0.20 * staged) * 100)
            let rem = min(100, Double(day.remMin ?? 0) / (0.23 * staged) * 100)
            stageScore = 0.5 * deep + 0.5 * rem
        } else {
            stageScore = durationScore
        }

        var continuity = min(100, max(0, (Double(day.sleepEfficiency ?? 85) - 75) / 20 * 100))
        let waso = Double(day.awakeMin ?? 0)
        if waso > 20 { continuity -= min(20, waso - 20) }
        continuity = max(0, continuity)

        let raw = 0.70 * durationScore + 0.20 * stageScore + 0.10 * continuity
        let cap = min(100.0, (100 * ratio + 2).rounded())
        return Int(min(cap, max(0, raw)).rounded())
    }

    // MARK: Recovery

    static func recovery(days: [DaySummary], index: Int) -> Int? {
        let today = days[index]
        let prior = Array(days[..<index].suffix(60))
        var parts: [(score: Double, weight: Double)] = []

        if let hrv = today.hrvMs {
            let baseline = prior.compactMap(\.hrvMs).map(log)
            parts.append((subScore(value: log(hrv), baseline: baseline,
                                   sigmaFloor: 0.12, inverted: false), 0.45))
        }
        if let rhr = today.restingHr {
            let baseline = prior.compactMap(\.restingHr)
            parts.append((subScore(value: rhr, baseline: baseline,
                                   sigmaFloor: 2.5, inverted: true), 0.30))
        }
        if let sleep = today.sleepScore {
            parts.append((Double(sleep), 0.25))
        }
        guard !parts.isEmpty else { return nil }
        let totalWeight = parts.reduce(0) { $0 + $1.weight }
        var score = parts.reduce(0) { $0 + $1.score * $1.weight } / totalWeight
        if let spo2 = today.spo2Median, spo2 < 94 {
            score -= min(15, ((94 - spo2) * 5).rounded())
        }
        return Int(min(100, max(1, score)).rounded())
    }

    /// Neutral 70 until ≥3 baseline nights; asymmetric z mapping
    /// (+15/σ up, −26/σ down, z clamped to [−2.5, +2]).
    private static func subScore(value: Double, baseline: [Double],
                                 sigmaFloor: Double, inverted: Bool) -> Double {
        guard baseline.count >= 3 else { return 70 }
        let mean = baseline.reduce(0, +) / Double(baseline.count)
        let variance = baseline.reduce(0) { $0 + ($1 - mean) * ($1 - mean) }
            / Double(baseline.count - 1)
        let sigma = max(sigmaFloor, sqrt(variance))
        var z = (value - mean) / sigma
        if inverted { z = -z }
        z = min(2.0, max(-2.5, z))
        let score = z >= 0 ? 70 + 15 * z : 70 + 26 * z
        return min(100, max(5, score.rounded()))
    }

    static func recoveryZone(_ score: Int?) -> (label: String, advice: String) {
        guard let score else { return ("等待睡眠", "同步到昨晚睡眠后生成恢复度") }
        switch score {
        case 67...: return ("状态极佳", "适合安排高强度训练或进阶负荷")
        case 34...: return ("状态平稳", "适合中度有氧或常规活动")
        default: return ("恢复偏低", "建议以休息或低强度恢复为主")
        }
    }

    // MARK: Health monitor (body anomaly radar)

    enum HealthStatus: String, Sendable {
        case normal, watch, alert, calibrating
        var label: String {
            switch self {
            case .normal: return "正常"
            case .watch: return "留意身体变化"
            case .alert: return "建议减量休息"
            case .calibrating: return "基线校准中"
            }
        }
    }

    struct HealthMonitorResult: Sendable {
        var status: HealthStatus
        var reasons: [String]
        var recommendRest: Bool { status == .alert }
    }

    static func healthMonitor(days: [DaySummary]) -> HealthMonitorResult {
        guard let today = days.last else {
            return .init(status: .calibrating, reasons: [])
        }
        let prior = Array(days.dropLast().suffix(60))
        guard prior.count >= 7 else {
            return .init(status: .calibrating,
                         reasons: ["需要至少 7 天基线数据"])
        }
        var level = 0 // 0 normal, 1 watch, 2 alert
        var reasons: [String] = []

        func madZ(_ value: Double, _ baseline: [Double]) -> Double? {
            guard baseline.count >= 7 else { return nil }
            let med = median(baseline)
            let mad = median(baseline.map { abs($0 - med) })
            let sigma = max(1e-6, 1.4826 * mad)
            return (value - med) / sigma
        }

        if let rhr = today.restingHr {
            let baseline = prior.compactMap(\.restingHr)
            if let z = madZ(rhr, baseline) {
                let delta = rhr - median(baseline)
                if z >= 2.0 && delta >= 4 {
                    level = max(level, 2); reasons.append("静息心率明显高于基线")
                } else if z >= 1.5 && delta >= 3 {
                    level = max(level, 1); reasons.append("静息心率高于平时")
                }
            }
        }
        if let hrv = today.hrvMs {
            let baseline = prior.compactMap(\.hrvMs).map(log)
            if let z = madZ(log(hrv), baseline) {
                if z <= -1.5 {
                    level = max(level, 2); reasons.append("夜间 HRV 明显低于基线")
                } else if z <= -1.0 {
                    level = max(level, 1); reasons.append("夜间 HRV 低于平时")
                }
            }
        }
        if let spo2 = today.spo2Median {
            let baseline = prior.compactMap(\.spo2Median)
            let drop = baseline.isEmpty ? 0 : median(baseline) - spo2
            if spo2 < 94 || drop >= 2.5 {
                level = max(level, 2); reasons.append("夜间血氧偏低")
            } else if spo2 < 95 {
                level = max(level, 1); reasons.append("夜间血氧略低")
            }
        }
        if let breath = today.breathRate {
            let baseline = prior.compactMap(\.breathRate)
            let rise = baseline.isEmpty ? 0 : breath - median(baseline)
            if breath >= 21 || rise >= 3 {
                level = max(level, 2); reasons.append("夜间呼吸频率明显升高")
            } else if breath >= 20 || rise >= 2 {
                level = max(level, 1); reasons.append("夜间呼吸频率略高")
            }
        }
        let status: HealthStatus = level == 2 ? .alert : level == 1 ? .watch : .normal
        return .init(status: status, reasons: reasons)
    }

    // MARK: Training load (ACWR, bias-corrected EWMA)

    struct TrainingLoad: Sendable {
        var acwr: Double?
        var acute: Double
        var chronic: Double
        var statusLabel: String
        var weeklyZone2PlusMinutes: Int
    }

    static func trainingLoad(days: [DaySummary]) -> TrainingLoad {
        let recent = Array(days.suffix(56))
        func ewma(lambda: Double) -> Double {
            var s = 0.0, w = 0.0
            for day in recent {
                s = lambda * day.trimp + (1 - lambda) * s
                w = lambda + (1 - lambda) * w
            }
            return w > 0 ? s / w : 0
        }
        let acute = ewma(lambda: 0.25)
        let chronic = ewma(lambda: 2.0 / 29.0)
        let worn28 = days.suffix(28).filter { $0.steps > 0 || $0.trimp > 0 }.count
        let worn7 = days.suffix(7).filter { $0.steps > 0 || $0.trimp > 0 }.count
        let weekly = days.suffix(7).reduce(0) {
            $0 + $1.zoneMinutes.dropFirst().reduce(0, +)
        }
        guard worn28 >= 14, worn7 >= 4 else {
            return .init(acwr: nil, acute: acute, chronic: chronic,
                         statusLabel: "校准中", weeklyZone2PlusMinutes: weekly)
        }
        let acwr = acute / max(8, chronic)
        let label: String
        if acwr > 1.35 && acute >= 20 { label = "负荷骤增" }
        else if acwr < 0.80 || acute < 12 { label = "负荷偏低" }
        else if acwr >= 1.00 { label = "最佳进步区间" }
        else { label = "稳定维持" }
        return .init(acwr: acwr, acute: acute, chronic: chronic,
                     statusLabel: label, weeklyZone2PlusMinutes: weekly)
    }

    /// Suggested strain range for today, with health-monitor override.
    static func targetStrain(recovery: Int?, monitor: HealthMonitorResult,
                             load: TrainingLoad) -> ClosedRange<Double> {
        if monitor.recommendRest { return 0...25 }
        var range: ClosedRange<Double>
        switch recovery {
        case .some(85...): range = 55...75
        case .some(67...): range = 50...70
        case .some(34...): range = 30...50
        case .some: range = 0...25
        case .none: range = 35...55
        }
        if load.statusLabel == "负荷骤增", (recovery ?? 0) >= 34 {
            range = max(0, range.lowerBound - 10)...max(0, range.upperBound - 10)
        }
        return range
    }

    // MARK: VO2 max estimate (flat outdoor runs, ACSM)

    static func vo2Max(workouts: [WorkoutRecord], restingHr: Double?,
                       profile: UserProfile) -> Double? {
        guard let restingHr, restingHr >= 30,
              restingHr < Double(profile.maxHr) - 20 else { return nil }
        let cutoff = Int64(Date().timeIntervalSince1970) - 60 * 86_400
        let runs = workouts.filter { workout in
            let key = workout.sportKey.lowercased()
            guard workout.start >= cutoff, key.contains("running"),
                  !key.contains("trail"), !key.contains("indoor"),
                  !key.contains("treadmill"), !key.contains("mountain"),
                  workout.durationSec >= 900,
                  let distance = workout.distanceM, distance >= 1500,
                  let avgHr = workout.avgHr else { return false }
            let speed = Double(distance) / (Double(workout.durationSec) / 60)
            guard (90...350).contains(speed) else { return false }
            if let cadence = workout.avgCadence, cadence < 115 { return false }
            let hrr = (Double(avgHr) - restingHr) / (Double(profile.maxHr) - restingHr)
            guard (0.55...0.98).contains(hrr) else { return false }
            if let gain = workout.elevationGainM,
               gain > 30 * Double(distance) / 1000, gain >= 50 { return false }
            return true
        }.sorted { $0.start < $1.start }.suffix(10)

        guard !runs.isEmpty else { return nil }
        var estimate: Double?
        for run in runs {
            let speed = Double(run.distanceM!) / (Double(run.durationSec) / 60)
            let coefficient = speed >= 134 ? 0.200
                : 0.200 + 0.020 * (134 - max(90, speed)) / 44
            let vo2Pace = coefficient * speed + 3.5
            let hrr = (Double(run.avgHr!) - restingHr)
                / (Double(profile.maxHr) - restingHr)
            let value = min(78, max(20, 3.5 + (vo2Pace - 3.5) / hrr))
            if let current = estimate {
                // EWMA α=0.30 with per-run step clamped to ±2.5.
                estimate = current + min(2.5, max(-2.5, 0.30 * (value - current)))
            } else {
                estimate = value
            }
        }
        return estimate.map { ($0 * 10).rounded() / 10 }
    }

    static func median(_ values: [Double]) -> Double {
        guard !values.isEmpty else { return 0 }
        let sorted = values.sorted()
        let mid = sorted.count / 2
        return sorted.count.isMultiple(of: 2)
            ? (sorted[mid - 1] + sorted[mid]) / 2
            : sorted[mid]
    }
}
