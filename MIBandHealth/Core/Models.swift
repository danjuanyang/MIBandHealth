import Foundation

// MARK: - Xiaomi account

enum MiRegion: String, Codable, CaseIterable, Sendable {
    case cn, sg, us, de, ru, i2

    var healthHost: String {
        self == .cn ? "hlth.io.mi.com" : "\(rawValue).hlth.io.mi.com"
    }

    var displayName: String {
        switch self {
        case .cn: return "中国大陆"
        case .sg: return "新加坡 / 港澳台"
        case .us: return "美国"
        case .de: return "欧洲"
        case .ru: return "俄罗斯"
        case .i2: return "印度"
        }
    }

    static func normalize(_ code: String?) -> MiRegion {
        let c = (code ?? "").trimmingCharacters(in: .whitespaces).lowercased()
        if let direct = MiRegion(rawValue: c) { return direct }
        let map: [String: MiRegion] = [
            "tw": .sg, "hk": .sg, "mo": .sg, "my": .sg, "id": .sg, "th": .sg,
            "vn": .sg, "ph": .sg, "jp": .sg, "kr": .sg, "au": .sg, "nz": .sg,
            "ca": .us, "mx": .us, "br": .us,
            "gb": .de, "uk": .de, "fr": .de, "es": .de, "it": .de, "nl": .de,
            "pl": .de, "at": .de, "be": .de, "ch": .de, "cz": .de, "dk": .de,
            "fi": .de, "gr": .de, "hu": .de, "ie": .de, "no": .de, "pt": .de,
            "ro": .de, "se": .de, "sk": .de,
            "in": .i2
        ]
        return map[c] ?? .sg
    }
}

struct MiCredentials: Codable, Sendable, Equatable {
    var userId: String
    var cUserId: String?
    var passToken: String
    var serviceToken: String
    var ssecurity: String
    var deviceId: String
    var region: MiRegion
}

enum MiOTPChannel: String, Codable, CaseIterable, Sendable, Identifiable {
    case email, phone
    var id: String { rawValue }
    var flag: Int { self == .phone ? 4 : 8 }
    var apiSuffix: String { self == .phone ? "Phone" : "Email" }
    var displayName: String { self == .phone ? "短信" : "邮箱" }
    static func from(flag: Int) -> MiOTPChannel { flag == 4 ? .phone : .email }
}

enum MiLoginOutcome: Sendable {
    case authenticated(MiCredentials)
    /// Graphic captcha must be solved, then `submitCaptcha` called.
    case captchaRequired(imageData: Data)
    /// OTP flow started. `sent` is false when a graphic captcha gates sending.
    case otpRequired(channels: [MiOTPChannel], active: MiOTPChannel,
                     maskedTarget: String, sent: Bool, captchaImageData: Data?)
}

enum MiOTPSendOutcome: Sendable {
    case sent(channel: MiOTPChannel, maskedTarget: String)
    case captchaRequired(channel: MiOTPChannel, maskedTarget: String, imageData: Data)
}

enum MiAuthError: LocalizedError, Sendable {
    case message(String)
    case sessionExpired(String)
    case bindEmailRequired
    case challengeExpired

    var errorDescription: String? {
        switch self {
        case .message(let m), .sessionExpired(let m): return m
        case .bindEmailRequired:
            return "小米要求先完成账号安全设置（如绑定安全邮箱）。请先在 account.xiaomi.com 登录并完成提示，再回来登录。"
        case .challengeExpired:
            return "验证会话已过期，请重新登录。"
        }
    }
}

// MARK: - Raw cloud records

struct MiRawEntry: Sendable {
    var key: String
    var time: Int64
    var value: String
    var sid: String?
    var zoneOffsetSec: Double?
}

struct MiRawSport: Sendable {
    var key: String
    var category: String?
    var time: Int64
    var value: String
    var sid: String?
    var zoneOffsetSec: Double?
}

// MARK: - Domain samples

struct HeartRateSample: Codable, Sendable, Identifiable {
    var timestamp: Int64
    var bpm: Int
    var id: Int64 { timestamp }
}

struct SleepStageSegment: Codable, Sendable {
    var start: Int64
    var end: Int64
    var stage: Int // 2 light, 3 deep, 4 REM, 5 awake
}

struct SleepSession: Codable, Sendable, Identifiable {
    var start: Int64
    var end: Int64
    var inBedStart: Int64
    var inBedEnd: Int64
    var durationMin: Int
    var deepMin: Int
    var lightMin: Int
    var remMin: Int
    var awakeMin: Int
    var efficiency: Int
    var stages: [SleepStageSegment]
    var avgHrvMs: Double?
    var avgHr: Int?
    var breathRate: Double?
    var tzOffsetMin: Int?
    var id: Int64 { start }
}

struct WorkoutRecord: Codable, Sendable, Identifiable {
    var start: Int64
    var end: Int64
    var sportKey: String
    var category: String
    var durationSec: Int
    var distanceM: Int?
    var calories: Int?
    var avgHr: Int?
    var maxHr: Int?
    var avgPaceSecPerKm: Int?
    var steps: Int?
    var avgCadence: Int?
    var zonesSec: [Int] // warmup, fatBurn, aerobic, anaerobic, extreme
    var elevationGainM: Double?
    var id: Int64 { start }

    var displayName: String {
        let k = sportKey.lowercased()
        if k.contains("running") { return "跑步" }
        if k.contains("walking") { return "健走" }
        if k.contains("riding") || k.contains("cycling") { return "骑行" }
        if k.contains("swimming") { return "游泳" }
        if k.contains("hiking") { return "徒步" }
        if k.contains("yoga") { return "瑜伽" }
        if k.contains("elliptical") { return "椭圆机" }
        if k.contains("rowing") { return "划船" }
        if k.contains("badminton") { return "羽毛球" }
        if k.contains("free") { return "自由训练" }
        return category
    }
    var symbol: String {
        let k = sportKey.lowercased()
        if k.contains("running") { return "figure.run" }
        if k.contains("walking") { return "figure.walk" }
        if k.contains("riding") || k.contains("cycling") { return "bicycle" }
        if k.contains("swimming") { return "figure.pool.swim" }
        if k.contains("hiking") { return "figure.hiking" }
        if k.contains("yoga") { return "figure.yoga" }
        return "figure.mixed.cardio"
    }
}

// MARK: - Per-day aggregate + computed scores

struct DaySummary: Codable, Sendable, Identifiable {
    var date: String // yyyy-MM-dd (event-local)
    var restingHr: Double?
    var hrvMs: Double?
    var sleepMin: Int?
    var sleepScore: Int?
    var deepMin: Int?
    var remMin: Int?
    var lightMin: Int?
    var awakeMin: Int?
    var sleepEfficiency: Int?
    var bedtime: Int64?
    var wakeTime: Int64?
    var napMin: Int = 0
    var spo2Median: Double?
    var breathRate: Double?
    var steps: Int = 0
    var calories: Int = 0
    var stressAvg: Double?
    var stressMax: Int?
    var trimp: Double = 0
    var strainPercent: Double = 0
    var zoneMinutes: [Int] = [0, 0, 0, 0, 0]
    var recovery: Int?
    var id: String { date }

    var strainIndex: Double { (strainPercent / 100 * 21 * 10).rounded() / 10 }
}

struct HealthSnapshot: Codable, Sendable {
    var days: [DaySummary] = []
    var workouts: [WorkoutRecord] = []
    var heartRateToday: [HeartRateSample] = []
    var sleepStages: [SleepStageSegment] = []
    var deviceModel: String?
    var region: MiRegion = .cn
    var syncedAt: Date?
    var isDemo: Bool = false

    var today: DaySummary? { days.last }
}

struct UserProfile: Codable, Sendable {
    var age: Int = 30
    var sex: Sex = .unspecified
    var sleepNeedMin: Int = 450
    var customMaxHr: Int?

    enum Sex: String, Codable, CaseIterable, Sendable {
        case male, female, unspecified
        var displayName: String {
            switch self {
            case .male: return "男"
            case .female: return "女"
            case .unspecified: return "未指定"
            }
        }
        /// Banister TRIMP coefficients.
        var banister: (a: Double, k: Double) {
            switch self {
            case .male: return (0.64, 1.92)
            case .female: return (0.86, 1.67)
            case .unspecified: return (0.75, 1.80)
            }
        }
    }

    var maxHr: Int {
        if let customMaxHr, (120...230).contains(customMaxHr) { return customMaxHr }
        let age = min(100, max(12, age))
        return Int((208 - 0.7 * Double(age)).rounded())
    }
}
