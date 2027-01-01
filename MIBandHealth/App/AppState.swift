import Foundation
import Observation

@MainActor
@Observable
final class AppState {
    enum Phase: Equatable {
        case signedOut
        case captcha(imageData: Data)
        case otp(channels: [MiOTPChannel], active: MiOTPChannel,
                 maskedTarget: String, sent: Bool, captchaImageData: Data?)
        case signedIn
        case demo
    }

    var phase: Phase = .signedOut
    var snapshot = HealthSnapshot()
    var profile = UserProfile() {
        didSet { saveProfile() }
    }
    var isBusy = false
    var isSyncing = false
    var errorMessage: String?
    var statusMessage: String?

    private let auth = MiAuthService()
    private var credentials: MiCredentials?

    var isSignedIn: Bool { phase == .signedIn || phase == .demo }

    init() {
        if let data = UserDefaults.standard.data(forKey: "profile"),
           let saved = try? JSONDecoder().decode(UserProfile.self, from: data) {
            profile = saved
        }
        if let saved = KeychainStore.load() {
            credentials = saved
            phase = .signedIn
            snapshot = SnapshotCache.load() ?? HealthSnapshot()
        }
    }

    private func saveProfile() {
        if let data = try? JSONEncoder().encode(profile) {
            UserDefaults.standard.set(data, forKey: "profile")
        }
    }

    // MARK: Login flow

    func login(username: String, password: String) async {
        await run {
            let outcome = try await auth.login(
                username: username, password: password,
                existingDeviceId: credentials?.deviceId)
            try await handle(outcome)
        }
    }

    func submitCaptcha(_ code: String) async {
        await run {
            let outcome = try await auth.submitCaptcha(code)
            try await handle(outcome)
        }
    }

    func sendOTP(channel: MiOTPChannel? = nil, captchaCode: String? = nil) async {
        await run {
            let outcome = try await auth.sendOTP(channel: channel,
                                                 captchaCode: captchaCode)
            switch outcome {
            case .sent(let channel, let masked):
                if case .otp(let channels, _, _, _, _) = phase {
                    phase = .otp(channels: channels, active: channel,
                                 maskedTarget: masked, sent: true,
                                 captchaImageData: nil)
                }
                statusMessage = "验证码已发送到 \(masked.isEmpty ? channel.displayName : masked)"
            case .captchaRequired(let channel, let masked, let image):
                if case .otp(let channels, _, _, _, _) = phase {
                    phase = .otp(channels: channels, active: channel,
                                 maskedTarget: masked, sent: false,
                                 captchaImageData: image)
                }
                statusMessage = "发送验证码前需要先输入图形验证码"
            }
        }
    }

    func verifyOTP(code: String) async {
        await run {
            let credentials = try await auth.verifyOTP(code: code)
            try await finishLogin(credentials)
        }
    }

    func cancelLogin() {
        Task { await auth.cancelPending() }
        phase = .signedOut
        errorMessage = nil
        statusMessage = nil
    }

    private func handle(_ outcome: MiLoginOutcome) async throws {
        switch outcome {
        case .authenticated(let credentials):
            try await finishLogin(credentials)
        case .captchaRequired(let image):
            phase = .captcha(imageData: image)
            statusMessage = "小米要求输入图形验证码"
        case .otpRequired(let channels, let active, let masked, let sent, let captcha):
            phase = .otp(channels: channels, active: active, maskedTarget: masked,
                         sent: sent, captchaImageData: captcha)
            statusMessage = sent
                ? "验证码已发送到 \(masked.isEmpty ? active.displayName : masked)"
                : "发送验证码前需要先输入图形验证码"
        }
    }

    private func finishLogin(_ newCredentials: MiCredentials) async throws {
        statusMessage = "登录成功，正在探测数据区域…"
        var resolved = newCredentials
        resolved.region = await MiDataClient.discoverRegion(credentials: newCredentials)
        credentials = resolved
        KeychainStore.save(resolved)
        phase = .signedIn
        statusMessage = nil
        await sync()
    }

    func enterDemo() {
        snapshot = DemoData.snapshot(profile: profile)
        phase = .demo
    }

    func logout() {
        credentials = nil
        KeychainStore.delete()
        SnapshotCache.clear()
        snapshot = HealthSnapshot()
        phase = .signedOut
    }

    // MARK: Sync

    func sync() async {
        guard phase == .signedIn, var creds = credentials, !isSyncing else { return }
        isSyncing = true
        defer { isSyncing = false }
        do {
            snapshot = try await fetchSnapshot(credentials: creds)
            SnapshotCache.save(snapshot)
            errorMessage = nil
        } catch MiAuthError.sessionExpired {
            // One silent refresh + retry, then ask the user to sign in again.
            do {
                creds = try await auth.refresh(creds)
                credentials = creds
                KeychainStore.save(creds)
                snapshot = try await fetchSnapshot(credentials: creds)
                SnapshotCache.save(snapshot)
                errorMessage = nil
            } catch {
                errorMessage = "会话已过期，请重新登录"
                phase = .signedOut
            }
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription
                ?? error.localizedDescription
        }
    }

    private func fetchSnapshot(credentials: MiCredentials) async throws -> HealthSnapshot {
        let client = MiDataClient(credentials: credentials)
        let end = Int64(Date().timeIntervalSince1970)
        let start = end - 62 * 86_400

        // Critical streams fail the sync; optional ones degrade gracefully.
        async let heartRateRaw = client.fetchByTimeChunked(
            key: "heart_rate", startSec: start, endSec: end)
        async let sleepRaw = client.fetchByTime(
            key: "sleep", startSec: start, endSec: end)
        async let nightSleepRaw = client.fetchByTime(
            key: "watch_night_sleep", startSec: start, endSec: end)
        async let daySleepRaw = client.fetchByTime(
            key: "watch_daytime_sleep", startSec: start, endSec: end)
        async let stepsRaw = client.fetchByTimeChunked(
            key: "steps", startSec: start - 3600, endSec: end)
        async let restingRaw = client.fetchByTime(
            key: "resting_heart_rate", startSec: start, endSec: end)
        async let restingLatest = client.fetchLatest(
            keys: [("resting_heart_rate", 60)])
        async let spo2Raw = client.fetchByTimeChunked(
            key: "spo2", startSec: start, endSec: end)
        async let stressRaw = client.fetchByTimeChunked(
            key: "stress", startSec: start, endSec: end)
        async let caloriesRaw = client.fetchByTimeChunked(
            key: "calories", startSec: start - 3600, endSec: end)
        async let sportRaw = client.fetchSportRecords(startSec: start, endSec: end)
        async let model = client.fetchWearableModel()

        let heartRate = MiParsers.heartRate(try await heartRateRaw)
        let sleep = MiParsers.sleepSessions(
            try await sleepRaw + nightSleepRaw + daySleepRaw)
        let days = HealthAnalytics.aggregate(
            heartRate: heartRate,
            restingHr: MiParsers.restingHeartRate(
                try await restingRaw + restingLatest),
            sleep: sleep,
            spo2: MiParsers.spo2((try? await spo2Raw) ?? []),
            stress: MiParsers.stress((try? await stressRaw) ?? []),
            steps: MiParsers.hourlyTotals(try await stepsRaw,
                                          fields: ["steps", "step"]),
            calories: MiParsers.hourlyTotals((try? await caloriesRaw) ?? [],
                                             fields: ["calories", "calorie", "cal"]),
            profile: profile)

        let todayStart = Calendar.current.startOfDay(for: Date())
            .timeIntervalSince1970
        let mainSleep = sleep.filter { $0.durationMin >= 180 }
            .max { $0.end < $1.end }
        let deviceModel = (try? await model) ?? nil
        return HealthSnapshot(
            days: days,
            workouts: MiParsers.workouts((try? await sportRaw) ?? []),
            heartRateToday: heartRate.filter {
                Double($0.timestamp) >= todayStart
            },
            sleepStages: mainSleep?.stages ?? [],
            deviceModel: deviceModel,
            region: credentials.region,
            syncedAt: Date(),
            isDemo: false)
    }

    private func run(_ work: () async throws -> Void) async {
        guard !isBusy else { return }
        isBusy = true
        errorMessage = nil
        defer { isBusy = false }
        do {
            try await work()
        } catch {
            errorMessage = (error as? LocalizedError)?.errorDescription
                ?? error.localizedDescription
        }
    }
}
