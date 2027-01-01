import XCTest
@testable import MIBandHealth

final class MIBandHealthTests: XCTestCase {

    // MARK: Crypto vectors

    func testMD5Upper() {
        XCTAssertEqual(MiCrypto.md5HexUpper("password"),
                       "5F4DCC3B5AA765D61D8327DEB882CF99")
    }

    func testClientSignUsesRawNonceString() {
        XCTAssertEqual(
            MiCrypto.clientSign(nonce: "1077953830783154176",
                                ssecurity: "test-ssecurity"),
            "DkhtcSHW113qGFXgG8XxItKTmi8=")
    }

    func testSkippedRC4Vector() throws {
        var rc4 = SkippedRC4(key: Data("Key".utf8))
        let cipher = rc4.process(Data("Plaintext".utf8))
        XCTAssertEqual(cipher.map { String(format: "%02x", $0) }.joined(),
                       "9ae466368e7ea8f2f5")
        var decryptor = SkippedRC4(key: Data("Key".utf8))
        XCTAssertEqual(String(data: decryptor.process(cipher), encoding: .utf8),
                       "Plaintext")
    }

    func testEncryptedRequestRoundTrip() throws {
        let ssecurity = Data(repeating: 7, count: 16).base64EncodedString()
        let request = try MiCrypto.buildEncryptedRequest(
            path: "/app/v1/data/get_fitness_data_by_time",
            ssecurity: ssecurity,
            plaintext: "{\"key\":\"sleep\"}")
        let decrypted = try MiCrypto.decryptResponseText(
            signedNonce: request.signedNonce, responseBase64: request.data)
        XCTAssertEqual(decrypted, "{\"key\":\"sleep\"}")
    }

    func testRawNonceExtraction() {
        let raw = "{\"code\":0,\"nonce\":1077953830783154176,\"ssecurity\":\"x\"}"
        XCTAssertEqual(MiPassportJSON.rawNonce(raw), "1077953830783154176")
    }

    func testSetCookieSplittingKeepsExpiresComma() {
        let combined = "a=1; Expires=Wed, 21 Oct 2099 07:28:00 GMT; Path=/, b=2; Path=/"
        XCTAssertEqual(MiCookieJar.splitSetCookieHeaders(combined).count, 2)
    }

    func testSingleValuedCookieEvictsHostOnlyShadow() {
        let jar = MiCookieJar()
        jar.ingest(setCookieHeaders: ["identity_session=old; Path=/"],
                   requestHost: "account.xiaomi.com")
        jar.ingest(setCookieHeaders: ["identity_session=new; Domain=.xiaomi.com; Path=/"],
                   requestHost: "account.xiaomi.com")
        XCTAssertEqual(jar.header(forHost: "account.xiaomi.com"),
                       "identity_session=new")
    }

    // MARK: Parsers

    func testSleepDurationTrap() {
        let entry = MiRawEntry(
            key: "sleep", time: 1_700_000_000,
            value: """
            {"bedtime":1700000000,"wake_up_time":1700028800,"duration":420,
             "sleep_duration":480,"sleep_deep_duration":80,
             "sleep_light_duration":240,"sleep_rem_duration":100,
             "sleep_awake_duration":20,"avg_hrv":55.5,"avg_breath":14.2,
             "timezone":32}
            """,
            sid: "123", zoneOffsetSec: 28_800)
        let sessions = MiParsers.sleepSessions([entry])
        XCTAssertEqual(sessions.count, 1)
        XCTAssertEqual(sessions.first?.durationMin, 420)
        XCTAssertEqual(sessions.first?.avgHrvMs, 55.5)
        XCTAssertEqual(sessions.first?.breathRate, 14.2)
        XCTAssertEqual(sessions.first?.tzOffsetMin, 480)
    }

    func testPhoneStreamDetection() {
        XCTAssertTrue(MiParsers.isPhoneStream("hlth.gen_123"))
        XCTAssertTrue(MiParsers.isPhoneStream("xiaomiwear_app"))
        XCTAssertFalse(MiParsers.isPhoneStream("900123456"))
    }

    func testRegionFromSTSUrl() {
        XCTAssertEqual(
            MiAuthService.region(
                fromUrl: "https://sts-hlth.io.mi.com/healthapp/sts?p_idc=Singapore&p_ur=cn"),
            "sg")
        XCTAssertEqual(
            MiAuthService.region(fromUrl: "https://hlth.io.mi.com/app/v1/x"),
            "cn")
    }

    // MARK: Analytics

    func testRecoveryNeutralWithoutBaseline() {
        var day = DaySummary(date: "2027-01-01")
        day.hrvMs = 60
        day.restingHr = 55
        day.sleepScore = 80
        let score = HealthAnalytics.recovery(days: [day], index: 0)
        // 70*0.45 + 70*0.30 + 80*0.25 = 72.5 → 73 (rounded) or 72.
        XCTAssertNotNil(score)
        XCTAssertTrue((72...73).contains(score!))
    }

    func testStrainLogCompression() {
        let samples = (0..<60).map {
            HeartRateSample(timestamp: Int64($0 * 60), bpm: 150)
        }
        let result = HealthAnalytics.strain(
            samples: samples, restingHr: 55, profile: UserProfile())
        XCTAssertGreaterThan(result.trimp, 0)
        XCTAssertTrue((0...100).contains(result.percent))
        XCTAssertGreaterThan(result.zoneMinutes.reduce(0, +), 0)
    }

    func testSleepScoreCapForShortSleep() {
        var day = DaySummary(date: "2027-01-01")
        day.sleepMin = 300
        day.deepMin = 60
        day.remMin = 70
        day.lightMin = 170
        day.sleepEfficiency = 98
        let score = HealthAnalytics.sleepScore(day: day, prior: nil,
                                               profile: UserProfile())
        XCTAssertNotNil(score)
        XCTAssertLessThan(score!, 70)
    }
}
