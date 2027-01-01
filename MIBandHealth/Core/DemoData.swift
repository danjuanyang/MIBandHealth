import Foundation

/// Deterministic 60-day demo dataset so the UI can be explored
/// (and screenshots taken) without a Xiaomi account.
enum DemoData {
    static func snapshot(profile: UserProfile) -> HealthSnapshot {
        var rng = SeededRNG(seed: 42)
        let calendar = Calendar.current
        let today = calendar.startOfDay(for: Date())
        var days: [DaySummary] = []

        for offset in stride(from: 59, through: 0, by: -1) {
            let date = calendar.date(byAdding: .day, value: -offset, to: today)!
            let key = DayKey.string(
                timestamp: Int64(date.timeIntervalSince1970) + 43_200,
                tzOffsetMin: nil)
            let weekend = calendar.isDateInWeekend(date)
            var day = DaySummary(date: key)
            day.restingHr = 56 + rng.nextDouble(in: -2...3)
            day.hrvMs = 62 * exp(rng.nextDouble(in: -0.18...0.18))
            day.sleepMin = Int(440 + rng.nextDouble(in: -45...50))
            day.deepMin = Int(Double(day.sleepMin!) * 0.19)
            day.remMin = Int(Double(day.sleepMin!) * 0.22)
            day.awakeMin = Int(rng.nextDouble(in: 8...28))
            day.lightMin = day.sleepMin! - day.deepMin! - day.remMin!
            day.sleepEfficiency = Int(rng.nextDouble(in: 88...96))
            let wake = Int64(date.timeIntervalSince1970) + 7 * 3600
            day.wakeTime = wake
            day.bedtime = wake - Int64(day.sleepMin! + day.awakeMin!) * 60
            day.spo2Median = rng.nextDouble(in: 95.5...98.5)
            day.breathRate = rng.nextDouble(in: 13.5...15.5)
            day.steps = Int((weekend ? 11_000 : 8_200) + rng.nextDouble(in: -2_500...3_500))
            day.calories = Int(320 + rng.nextDouble(in: -80...220))
            day.stressAvg = rng.nextDouble(in: 32...58)
            day.stressMax = Int(day.stressAvg! + rng.nextDouble(in: 18...32))
            day.trimp = weekend ? rng.nextDouble(in: 55...110)
                                : rng.nextDouble(in: 18...60)
            day.strainPercent = min(100, log(1 + day.trimp / 14) / log(1 + 240.0 / 14) * 100)
            day.zoneMinutes = [Int(rng.nextDouble(in: 18...42)),
                               Int(rng.nextDouble(in: 12...35)),
                               Int(rng.nextDouble(in: 4...22)),
                               Int(rng.nextDouble(in: 0...10)),
                               Int(rng.nextDouble(in: 0...4))]
            days.append(day)
        }
        for index in days.indices {
            days[index].sleepScore = HealthAnalytics.sleepScore(
                day: days[index], prior: index > 0 ? days[index - 1] : nil,
                profile: profile)
        }
        for index in days.indices {
            days[index].recovery = HealthAnalytics.recovery(days: days, index: index)
        }

        let now = Int64(Date().timeIntervalSince1970)
        var hr: [HeartRateSample] = []
        for minute in stride(from: 0, to: 16 * 60, by: 5) {
            let t = now - Int64((16 * 60 - minute) * 60)
            let wave = sin(Double(minute) / 95) * 9
            let bump = (minute > 600 && minute < 660) ? 52.0 : 0
            hr.append(HeartRateSample(
                timestamp: t,
                bpm: Int(64 + wave + bump + rng.nextDouble(in: -3...3))))
        }

        var stages: [SleepStageSegment] = []
        if let main = days.last, let bed = main.bedtime, let wake = main.wakeTime {
            var cursor = bed
            let pattern = [2, 3, 2, 4, 2, 3, 5, 2, 4, 2, 3, 2, 4, 2]
            for stage in pattern where cursor < wake {
                let length = Int64(rng.nextDouble(in: 1_500...3_600))
                stages.append(SleepStageSegment(start: cursor,
                                                end: min(wake, cursor + length),
                                                stage: stage))
                cursor += length
            }
        }

        let workouts = (0..<8).map { i -> WorkoutRecord in
            let start = now - Int64(i * 3 + 1) * 86_400
            return WorkoutRecord(
                start: start, end: start + 2_700,
                sportKey: i.isMultiple(of: 3) ? "outdoor_walking" : "outdoor_running",
                category: "running", durationSec: 2_700,
                distanceM: 7_200, calories: 430, avgHr: 148, maxHr: 172,
                avgPaceSecPerKm: 375, steps: 7_400, avgCadence: 168,
                zonesSec: [240, 600, 1_200, 540, 120], elevationGainM: 38)
        }

        return HealthSnapshot(days: days, workouts: workouts,
                              heartRateToday: hr, sleepStages: stages,
                              deviceModel: "Xiaomi Smart Band 11 NFC",
                              region: .cn, syncedAt: Date(), isDemo: true)
    }
}

struct SeededRNG {
    private var state: UInt64
    init(seed: UInt64) { state = seed &* 2_862_933_555_777_941_757 &+ 3_037_000_493 }
    mutating func nextDouble(in range: ClosedRange<Double>) -> Double {
        state = state &* 6_364_136_223_846_793_005 &+ 1_442_695_040_888_963_407
        let unit = Double(state >> 11) / Double(1 << 53)
        return range.lowerBound + unit * (range.upperBound - range.lowerBound)
    }
}
