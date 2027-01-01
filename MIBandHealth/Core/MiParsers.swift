import Foundation

/// Parsers for Mi Fitness cloud payloads.
/// Field semantics ported from miband-pulse `parsers.ts` + API wiki
/// (CC BY-NC-SA 4.0 — see NOTICE.md). Traps handled here:
/// - `sleep_duration` is the user's *target*, `duration` is actual sleep.
/// - `avg_breath` is the Band 11 respiratory-rate field name.
/// - Phone-mirror streams (`hlth.gen_*`, `*.phone`, …) must not double-count.
/// - zone_offset is seconds; `timezone`/`tz` is 15-minute ticks.
enum MiParsers {

    static func jsonObject(_ text: String) -> [String: Any]? {
        guard let data = text.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    static func num(_ obj: [String: Any], _ keys: String...) -> Double? {
        for key in keys {
            if let n = obj[key] as? NSNumber { return n.doubleValue }
            if let s = obj[key] as? String, let n = Double(s) { return n }
        }
        return nil
    }

    static func isPhoneStream(_ sid: String?) -> Bool {
        guard let sid else { return false }
        let lower = sid.trimmingCharacters(in: .whitespaces).lowercased()
        return lower.hasPrefix("hlth.gen_")
            || lower.hasPrefix("mihlth.xiaomi.fitness.")
            || lower == "xiaomiwear_app"
            || lower == "xiaomiwear_app_manually"
            || lower.hasSuffix(".phone")
            || lower.hasSuffix(".app")
            || lower.hasSuffix(".manually")
    }

    static func tzOffsetMin(obj: [String: Any], envelopeZoneOffsetSec: Double?) -> Int? {
        func fromSec(_ raw: Double?) -> Int? {
            guard let raw, raw >= -43_200, raw <= 50_400,
                  raw.truncatingRemainder(dividingBy: 900) == 0 else { return nil }
            return Int(raw / 60)
        }
        func fromTicks(_ raw: Double?) -> Int? {
            guard let raw, raw == raw.rounded(), raw >= -48, raw <= 56 else { return nil }
            return Int(raw) * 15
        }
        let candidates = [fromSec(envelopeZoneOffsetSec),
                          fromSec(num(obj, "zone_offset", "zoneOffset")),
                          fromTicks(num(obj, "timezone", "tz"))].compactMap { $0 }
        // Prefer a valid non-zero offset over the firmware default-zero bug.
        return candidates.first { $0 != 0 } ?? candidates.first
    }

    // MARK: Heart rate

    static func heartRate(_ entries: [MiRawEntry]) -> [HeartRateSample] {
        var map: [Int64: HeartRateSample] = [:]
        for entry in entries {
            guard let obj = jsonObject(entry.value),
                  let bpm = num(obj, "bpm", "hr"), (25...240).contains(bpm)
            else { continue }
            let ts = Int64(num(obj, "time") ?? Double(entry.time))
            guard ts > 0 else { continue }
            map[ts] = HeartRateSample(timestamp: ts, bpm: Int(bpm.rounded()))
        }
        return map.values.sorted { $0.timestamp < $1.timestamp }
    }

    /// date (yyyy-MM-dd, event-local) -> bpm, wearable preferred over phone.
    static func restingHeartRate(_ entries: [MiRawEntry]) -> [String: Double] {
        var byDate: [String: (bpm: Double, phone: Bool, ts: Int64)] = [:]
        for entry in entries {
            guard let obj = jsonObject(entry.value),
                  let bpm = num(obj, "bpm", "hr"), (30...130).contains(bpm)
            else { continue }
            let ts = Int64(num(obj, "date_time", "time") ?? Double(entry.time))
            guard ts > 0 else { continue }
            let offset = tzOffsetMin(obj: obj, envelopeZoneOffsetSec: entry.zoneOffsetSec)
            let date = DayKey.string(timestamp: ts, tzOffsetMin: offset)
            let phone = isPhoneStream(entry.sid)
            if let existing = byDate[date] {
                let replace = (existing.phone && !phone)
                    || (existing.phone == phone && ts >= existing.ts)
                if !replace { continue }
            }
            byDate[date] = (bpm.rounded(), phone, ts)
        }
        return byDate.mapValues(\.bpm)
    }

    // MARK: Sleep

    static func sleepSessions(_ entries: [MiRawEntry]) -> [SleepSession] {
        let sleepKeys: Set<String> = ["sleep", "watch_night_sleep", "watch_daytime_sleep"]
        var wearable: [SleepSession] = []
        var phone: [SleepSession] = []

        for entry in entries where sleepKeys.contains(entry.key) {
            guard let obj = jsonObject(entry.value) else { continue }
            var stages: [SleepStageSegment] = []
            for item in obj["items"] as? [[String: Any]] ?? [] {
                guard let start = num(item, "start_time", "startTime"),
                      let end = num(item, "end_time", "endTime"),
                      let state = num(item, "state", "stage"),
                      start > 0, end > start else { continue }
                stages.append(SleepStageSegment(start: Int64(start), end: Int64(end),
                                                stage: Int(state.rounded())))
            }
            stages.sort { $0.start < $1.start }
            // Fill ≥60s gaps as awake.
            var filled: [SleepStageSegment] = []
            for (index, stage) in stages.enumerated() {
                if index > 0, stage.start - stages[index - 1].end >= 60 {
                    filled.append(SleepStageSegment(start: stages[index - 1].end,
                                                    end: stage.start, stage: 5))
                }
                filled.append(stage)
            }
            stages = filled

            guard let rawStart = num(obj, "bedtime", "start_time") ?? Optional(Double(entry.time)),
                  let rawEnd = num(obj, "wake_up_time", "end_time") ?? Optional(Double(entry.time)),
                  rawStart > 0, rawEnd > rawStart else { continue }
            let start = Int64(rawStart), end = Int64(rawEnd)

            let bedTs = num(obj, "bed_timestamp")
            let inBedStart = bedTs.flatMap {
                ($0 > 0 && Int64($0) <= start && start - Int64($0) <= 12 * 3600)
                    ? Int64($0) : nil
            } ?? start
            let outBedTs = num(obj, "out_bed_timestamp")
            let inBedEnd = outBedTs.flatMap {
                (Int64($0) >= end && Int64($0) - end <= 12 * 3600) ? Int64($0) : nil
            } ?? end

            func stageMin(_ code: Int) -> Int {
                Int((stages.filter { $0.stage == code }
                    .reduce(0.0) { $0 + Double($1.end - $1.start) / 60 }).rounded())
            }
            func duration(_ key: String, _ code: Int) -> Int {
                if let v = num(obj, key), v >= 0 { return Int(v.rounded()) }
                return stageMin(code)
            }
            let deep = duration("sleep_deep_duration", 3)
            let light = duration("sleep_light_duration", 2)
            let rem = duration("sleep_rem_duration", 4)
            let awake = duration("sleep_awake_duration", 5)

            // `duration` = actual asleep minutes. `sleep_duration` is the
            // user's target (e.g. 480) — never use it as actual sleep.
            let reported = num(obj, "duration").flatMap { $0 > 0 ? Int($0.rounded()) : nil }
            let totalAsleep = reported ?? (deep + light + rem > 0
                ? deep + light + rem
                : max(0, Int((end - start) / 60) - awake))

            let inBedMin = max(totalAsleep, Int((inBedEnd - inBedStart) / 60))
            let efficiency: Int
            if let eff = num(obj, "sleep_efficiency"), (1...100).contains(eff) {
                efficiency = Int(eff.rounded())
            } else {
                efficiency = inBedMin > 0
                    ? min(100, Int((Double(totalAsleep) / Double(inBedMin) * 100).rounded()))
                    : 0
            }

            func hrv(_ keys: String...) -> Double? {
                guard let v = num(obj, keys[0], keys.count > 1 ? keys[1] : keys[0]),
                      (5...300).contains(v) else { return nil }
                return (v * 10).rounded() / 10
            }
            let avgHr = num(obj, "avg_hr", "avgHr").flatMap {
                (25...220).contains($0) ? Int($0.rounded()) : nil
            }
            // Band 11 reports respiratory rate as `avg_breath`.
            let breath = num(obj, "avg_breath", "avg_breath_rate", "breath_rate",
                             "respiratory_rate", "avg_respiratory_rate").flatMap {
                (6...40).contains($0) ? ($0 * 10).rounded() / 10 : nil
            }

            let session = SleepSession(
                start: start, end: end, inBedStart: inBedStart, inBedEnd: inBedEnd,
                durationMin: totalAsleep, deepMin: deep, lightMin: light,
                remMin: rem, awakeMin: awake, efficiency: efficiency,
                stages: stages, avgHrvMs: hrv("avg_hrv", "avgHrv"),
                avgHr: avgHr, breathRate: breath,
                tzOffsetMin: tzOffsetMin(obj: obj,
                                         envelopeZoneOffsetSec: entry.zoneOffsetSec))
            if isPhoneStream(entry.sid) { phone.append(session) }
            else { wearable.append(session) }
        }

        var merged = dedupeSleep(wearable)
        // Phone mirrors only survive when no wearable session covers them;
        // otherwise they donate missing signals to the wearable record.
        var survivingPhone: [SleepSession] = []
        for p in phone {
            let span = max(1, p.end - p.start)
            var covered: Int64 = 0
            var overlapping: [Int] = []
            for (index, w) in merged.enumerated() {
                let overlap = min(p.end, w.end) - max(p.start, w.start)
                if overlap > 0 || abs(p.start - w.start) <= 300 {
                    covered += max(0, overlap)
                    overlapping.append(index)
                }
            }
            if !overlapping.isEmpty
                && (Double(covered) / Double(span) >= 0.5
                    || overlapping.contains { abs(p.start - merged[$0].start) <= 300 }) {
                for index in overlapping {
                    if merged[index].avgHrvMs == nil { merged[index].avgHrvMs = p.avgHrvMs }
                    if merged[index].avgHr == nil { merged[index].avgHr = p.avgHr }
                    if merged[index].breathRate == nil {
                        merged[index].breathRate = p.breathRate
                    }
                    if merged[index].stages.isEmpty, overlapping.count == 1 {
                        merged[index].stages = p.stages
                    }
                }
            } else {
                survivingPhone.append(p)
            }
        }
        return (merged + dedupeSleep(survivingPhone)).sorted { $0.start < $1.start }
    }

    /// Merge overlapping duplicates (sleep vs watch_night_sleep), keeping
    /// the richer record and donating missing signals from the other.
    private static func dedupeSleep(_ sessions: [SleepSession]) -> [SleepSession] {
        var out: [SleepSession] = []
        for session in sessions.sorted(by: { $0.start < $1.start }) {
            if let index = out.firstIndex(where: { existing in
                let overlap = min(existing.end, session.end)
                    - max(existing.start, session.start)
                let shorter = min(existing.end - existing.start,
                                  session.end - session.start)
                return (shorter > 0 && Double(overlap) / Double(shorter) >= 0.5)
                    || abs(existing.start - session.start) <= 300
            }) {
                var keep = richness(out[index]) >= richness(session) ? out[index] : session
                let donor = richness(out[index]) >= richness(session) ? session : out[index]
                if keep.avgHrvMs == nil { keep.avgHrvMs = donor.avgHrvMs }
                if keep.avgHr == nil { keep.avgHr = donor.avgHr }
                if keep.breathRate == nil { keep.breathRate = donor.breathRate }
                if keep.stages.isEmpty { keep.stages = donor.stages }
                keep.start = min(keep.start, donor.start)
                keep.end = max(keep.end, donor.end)
                out[index] = keep
            } else {
                out.append(session)
            }
        }
        return out
    }

    private static func richness(_ s: SleepSession) -> Int {
        (s.avgHrvMs != nil ? 2 : 0) + (s.stages.isEmpty ? 0 : 2)
            + (s.deepMin + s.remMin > 0 ? 1 : 0) + (s.breathRate != nil ? 1 : 0)
    }

    // MARK: SpO2 / stress / hourly steps & calories

    static func spo2(_ entries: [MiRawEntry]) -> [(timestamp: Int64, value: Int)] {
        var map: [Int64: Int] = [:]
        for entry in entries {
            guard let obj = jsonObject(entry.value),
                  let value = num(obj, "spo2", "value"), (70...100).contains(value)
            else { continue }
            let ts = Int64(num(obj, "time") ?? Double(entry.time))
            if ts > 0 { map[ts] = Int(value.rounded()) }
        }
        return map.map { (timestamp: $0.key, value: $0.value) }
            .sorted { $0.timestamp < $1.timestamp }
    }

    static func stress(_ entries: [MiRawEntry]) -> [(timestamp: Int64, value: Int)] {
        var map: [Int64: (value: Int, phone: Bool)] = [:]
        for entry in entries {
            guard let obj = jsonObject(entry.value),
                  let value = num(obj, "stress", "value", "score"),
                  (1...100).contains(value) else { continue } // rejects 0/255 sentinels
            let ts = Int64(num(obj, "time") ?? Double(entry.time))
            guard ts > 0 else { continue }
            let phone = isPhoneStream(entry.sid)
            if let existing = map[ts], !(existing.phone && !phone) && existing.phone != phone {
                continue
            }
            map[ts] = (Int(value.rounded()), phone)
        }
        return map.map { (timestamp: $0.key, value: $0.value.value) }
            .sorted { $0.timestamp < $1.timestamp }
    }

    /// Hourly aggregation partitioned by source: wearable stream wins,
    /// phone mirror is fallback only, so steps never double-count.
    static func hourlyTotals(_ entries: [MiRawEntry], fields: [String])
        -> [(timestamp: Int64, total: Int, tzOffsetMin: Int?)] {
        struct Row { var t: Int64; var value: Int; var phone: Bool
                     var sid: String; var offset: Int? }
        var rows: [Row] = []
        for entry in entries {
            guard let obj = jsonObject(entry.value) else { continue }
            var value: Double?
            for field in fields { if let v = num(obj, field) { value = v; break } }
            guard let value, value >= 0 else { continue }
            let ts = Int64(num(obj, "time") ?? Double(entry.time))
            guard ts > 0 else { continue }
            rows.append(Row(t: ts, value: Int(value.rounded()),
                            phone: isPhoneStream(entry.sid),
                            sid: entry.sid ?? "",
                            offset: tzOffsetMin(obj: obj,
                                                envelopeZoneOffsetSec: entry.zoneOffsetSec)))
        }
        // bucket -> (wearable sid -> ts -> max, phone sid -> ts -> max, offset)
        var buckets: [Int64: (wearable: [String: [Int64: Int]],
                              phone: [String: [Int64: Int]], offset: Int?)] = [:]
        for row in rows {
            let hour = DayKey.floorToLocalHour(timestamp: row.t, tzOffsetMin: row.offset)
            var bucket = buckets[hour] ?? ([:], [:], row.offset)
            if bucket.offset == nil || (bucket.offset == 0 && row.offset != 0) {
                bucket.offset = row.offset
            }
            if row.phone {
                var stream = bucket.phone[row.sid] ?? [:]
                stream[row.t] = max(stream[row.t] ?? 0, row.value)
                bucket.phone[row.sid] = stream
            } else {
                var stream = bucket.wearable[row.sid] ?? [:]
                stream[row.t] = max(stream[row.t] ?? 0, row.value)
                bucket.wearable[row.sid] = stream
            }
            buckets[hour] = bucket
        }
        return buckets.map { hour, bucket in
            let wearableBest = bucket.wearable.values
                .map { $0.values.reduce(0, +) }.max() ?? 0
            let phoneBest = bucket.phone.values
                .map { $0.values.reduce(0, +) }.max() ?? 0
            return (timestamp: hour,
                    total: wearableBest > 0 ? wearableBest : phoneBest,
                    tzOffsetMin: bucket.offset)
        }.sorted { $0.timestamp < $1.timestamp }
    }

    // MARK: Workouts

    static func workouts(_ raw: [MiRawSport]) -> [WorkoutRecord] {
        var byKey: [String: WorkoutRecord] = [:]
        for item in raw {
            guard let obj = jsonObject(item.value),
                  let startRaw = num(obj, "start_time", "time") ?? Optional(Double(item.time)),
                  startRaw > 0 else { continue }
            let start = Int64(startRaw)
            let endRaw = num(obj, "end_time")
            let durationRaw = num(obj, "duration")
            let duration = durationRaw.flatMap { $0 > 0 ? Int($0.rounded()) : nil }
                ?? endRaw.flatMap { Int64($0) > start ? Int(Int64($0) - start) : nil }
                ?? 0
            guard duration > 0 else { continue }
            let end = endRaw.flatMap { Int64($0) > start ? Int64($0) : nil }
                ?? start + Int64(duration)

            func intField(_ keys: String..., range: ClosedRange<Double>? = nil) -> Int? {
                for key in keys {
                    if let v = num(obj, key), v > 0,
                       range?.contains(v) ?? true {
                        return Int(v.rounded())
                    }
                }
                return nil
            }
            let record = WorkoutRecord(
                start: start, end: end,
                sportKey: item.key, category: item.category ?? item.key,
                durationSec: duration,
                distanceM: intField("distance"),
                calories: intField("calories"),
                avgHr: intField("avg_hrm", "avg_hr", range: 25...240),
                maxHr: intField("max_hrm", "max_hr", range: 25...240),
                avgPaceSecPerKm: intField("avg_pace"),
                steps: intField("steps"),
                avgCadence: intField("avg_cadence"),
                zonesSec: ["hrm_warm_up_duration", "hrm_fat_burning_duration",
                           "hrm_aerobic_duration", "hrm_anaerobic_duration",
                           "hrm_extreme_duration"].map {
                    max(0, Int((num(obj, $0) ?? 0).rounded()))
                },
                elevationGainM: num(obj, "rise_height", "elevation_gain",
                                    "total_ascent", "ascent").flatMap {
                    (0...10_000).contains($0) ? ($0 * 10).rounded() / 10 : nil
                })
            let key = "\(start):\(record.sportKey)"
            if let existing = byKey[key] {
                let score: (WorkoutRecord) -> Int = {
                    ($0.distanceM != nil ? 1 : 0) + ($0.avgHr != nil ? 1 : 0)
                        + ($0.zonesSec.reduce(0, +) > 0 ? 1 : 0)
                }
                if score(record) <= score(existing) { continue }
            }
            byKey[key] = record
        }
        // Drop near-duplicate mirrors (same start ±5s, overlapping).
        var out: [WorkoutRecord] = []
        for record in byKey.values.sorted(by: { $0.start < $1.start }) {
            if out.contains(where: {
                abs($0.start - record.start) <= 5
                    && min($0.end, record.end) > max($0.start, record.start)
            }) { continue }
            out.append(record)
        }
        return out
    }
}

// MARK: - Event-local day keys

enum DayKey {
    static func string(timestamp: Int64, tzOffsetMin: Int?) -> String {
        let offset = tzOffsetMin ?? TimeZone.current.secondsFromGMT() / 60
        let shifted = Date(timeIntervalSince1970: TimeInterval(timestamp + Int64(offset * 60)))
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        let c = calendar.dateComponents([.year, .month, .day], from: shifted)
        return String(format: "%04d-%02d-%02d", c.year ?? 0, c.month ?? 0, c.day ?? 0)
    }

    static func floorToLocalHour(timestamp: Int64, tzOffsetMin: Int?) -> Int64 {
        let offsetSec = Int64((tzOffsetMin ?? TimeZone.current.secondsFromGMT() / 60) * 60)
        let local = timestamp + offsetSec
        return (local / 3600) * 3600 - offsetSec
    }

    static func today(tzOffsetMin: Int? = nil) -> String {
        string(timestamp: Int64(Date().timeIntervalSince1970), tzOffsetMin: tzOffsetMin)
    }
}
