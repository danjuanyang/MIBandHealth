import Foundation

/// Xiaomi Passport login state machine.
///
/// Ported from miband-pulse `packages/core/src/miclient/auth/`
/// (passport.ts / otp.ts / sts.ts, CC BY-NC-SA 4.0 — see NOTICE.md).
///
/// The pitfalls this implementation is careful about, because each one
/// breaks login in a different silent way:
/// 1. 64-bit `nonce` precision — extracted from raw text, never via JSON.
/// 2. Single-valued auth cookies shadowing each other (see MiCookieJar).
/// 3. `/identity/list` must be called exactly once per OTP session;
///    a second call rotates `identity_session` and kills the sent code.
/// 4. OTP send may demand a graphic captcha (87001), possibly on one
///    channel only — try the other channel before bothering the user.
/// 5. After OTP verification, Xiaomi answers in several shapes; five
///    fallback attempts harvest credentials from whichever shape appears,
///    including the "Xiaomi Account - Tips" HTML interstitial that needs
///    an immediate second GET.
/// 6. STS exchange runs in a fresh cookie jar so account.xiaomi.com
///    cookies can't masquerade as a miothealth serviceToken.
actor MiAuthService {
    private let transport = MiHTTPTransport()
    private var pending: PendingSession?

    private final class PendingSession {
        var jar = MiCookieJar()
        var username = ""
        var passwordHash = ""
        var deviceId = ""
        var meta = Meta(sign: "", qs: "", callback: MiConstants.stsCallback)
        var userId: String?
        var notificationUrl: String?
        var finalNotificationUrl: String?
        var identityContext = ""
        var availableFlags: [Int] = []
        var activeFlag: Int?
        var sentFlag: Int?
        var captchaFlag: Int?
        var ticketSent = false
        var otpSendCount = 0
        var sessionWarmed = false
        var maskedTarget = ""
        var channelTargets: [Int: String] = [:]
        var verifyPageUrl: String?
        var otpCaptchaIck: String?
        var captchaIck: String?
        var createdAt = Date()
    }

    private struct Meta {
        var sign: String
        var qs: String
        var callback: String
    }

    // MARK: - Public API

    func login(username: String, password: String,
               existingDeviceId: String? = nil) async throws -> MiLoginOutcome {
        let session = PendingSession()
        session.username = username.trimmingCharacters(in: .whitespaces)
        session.passwordHash = MiCrypto.md5HexUpper(password)
        session.deviceId = existingDeviceId?.trimmingCharacters(in: .whitespaces)
            .nonEmpty ?? MiCrypto.generateDeviceId()
        session.meta = try await fetchMeta(jar: session.jar, deviceId: session.deviceId)
        pending = session
        return try await submitPassword(session: session, captchaCode: nil)
    }

    func submitCaptcha(_ code: String) async throws -> MiLoginOutcome {
        guard let session = pending else { throw MiAuthError.challengeExpired }
        if let ick = session.captchaIck {
            session.jar.setOverride("ick", ick)
        }
        return try await submitPassword(session: session,
                                        captchaCode: code.trimmingCharacters(in: .whitespaces))
    }

    /// Send (or resend) an OTP. Pass `channel` to force one channel;
    /// omit it to allow fallback across channels. Pass `captchaCode`
    /// after a `.captchaRequired` outcome.
    func sendOTP(channel: MiOTPChannel? = nil,
                 captchaCode: String? = nil) async throws -> MiOTPSendOutcome {
        guard let session = pending, session.notificationUrl != nil else {
            throw MiAuthError.challengeExpired
        }
        let result = try await sendOTPInternal(
            session: session, channel: channel,
            captchaCode: captchaCode, allowFallback: channel == nil && captchaCode == nil)
        if result.sent {
            return .sent(channel: result.channel, maskedTarget: result.maskedTarget)
        }
        return .captchaRequired(channel: result.channel,
                                maskedTarget: result.maskedTarget,
                                imageData: result.captchaImage ?? Data())
    }

    func verifyOTP(code: String) async throws -> MiCredentials {
        guard let session = pending, session.notificationUrl != nil else {
            throw MiAuthError.challengeExpired
        }
        let credentials = try await verifyOTPInternal(session: session, code: code)
        pending = nil
        return credentials
    }

    func cancelPending() { pending = nil }

    /// Refresh short-lived serviceToken/ssecurity from the long-lived passToken.
    func refresh(_ current: MiCredentials) async throws -> MiCredentials {
        guard !current.passToken.isEmpty, !current.userId.isEmpty else {
            throw MiAuthError.sessionExpired("缺少 passToken，无法续期，请重新登录")
        }
        let deviceId = current.deviceId.nonEmpty ?? MiCrypto.generateDeviceId()
        let jar = MiCookieJar()
        jar.set("deviceId", deviceId)
        jar.set("userId", current.userId)
        jar.set("passToken", current.passToken)

        let query = formEncode([
            ("sid", MiConstants.sid), ("_json", "true"),
            ("callback", MiConstants.stsCallback), ("d", deviceId)
        ])
        let res = try await transport.request(
            jar: jar, url: "\(MiConstants.accountDomain)/pass/serviceLogin?\(query)")
        let raw = MiPassportJSON.stripPrefix(res.text)
        let obj = try MiPassportJSON.parse(res, context: "refreshSession")
        let code = MiPassportJSON.code(obj)
        guard code == 0, obj["location"] != nil, obj["ssecurity"] != nil else {
            throw MiAuthError.sessionExpired("会话续期被拒绝（code \(code)），请重新登录")
        }
        var refreshed = try await exchangeAuthObject(
            jar: jar, res: res, obj: obj, rawText: raw,
            deviceId: deviceId, oldPassToken: current.passToken)
        refreshed.region = current.region
        if refreshed.cUserId?.isEmpty != false { refreshed.cUserId = current.cUserId }
        return refreshed
    }

    // MARK: - Password login

    private func fetchMeta(jar: MiCookieJar, deviceId: String) async throws -> Meta {
        jar.set("deviceId", deviceId)
        let url = "\(MiConstants.accountDomain)/pass/serviceLogin"
            + "?sid=\(MiConstants.sid)&_json=true"
        let res = try await transport.request(jar: jar, url: url)
        let obj = try MiPassportJSON.parse(res, context: "serviceLogin")
        return Meta(
            sign: MiPassportJSON.string(obj, "_sign") ?? "",
            qs: MiPassportJSON.string(obj, "qs") ?? "?sid=\(MiConstants.sid)&_json=true",
            callback: MiPassportJSON.string(obj, "callback") ?? MiConstants.stsCallback)
    }

    private func submitPassword(session: PendingSession,
                                captchaCode: String?) async throws -> MiLoginOutcome {
        var fields: [(String, String)] = [
            ("sid", MiConstants.sid),
            ("hash", session.passwordHash),
            ("callback", session.meta.callback),
            ("qs", session.meta.qs),
            ("user", session.username),
            ("_json", "true"),
            ("_locale", "en")
        ]
        if !session.meta.sign.isEmpty { fields.append(("_sign", session.meta.sign)) }
        if let captchaCode, !captchaCode.isEmpty {
            fields.append(("captCode", captchaCode))
        }
        let res = try await transport.request(
            jar: session.jar,
            url: "\(MiConstants.accountDomain)/pass/serviceLoginAuth2",
            method: "POST",
            headers: ["Content-Type": "application/x-www-form-urlencoded"],
            body: formEncode(fields))
        let raw = MiPassportJSON.stripPrefix(res.text)
        let obj = try MiPassportJSON.parse(res, context: "serviceLoginAuth2")
        let code = MiPassportJSON.code(obj)

        if code == 0, obj["location"] != nil, obj["ssecurity"] != nil {
            let credentials = try await exchangeAuthObject(
                jar: session.jar, res: res, obj: obj, rawText: raw,
                deviceId: session.deviceId, oldPassToken: "")
            pending = nil
            return .authenticated(credentials)
        }

        if let captchaUrl = MiPassportJSON.string(obj, "captchaUrl") {
            let absolute = MiPassportJSON.absoluteAccountURL(captchaUrl)
            guard MiPassportJSON.isAllowedXiaomiHost(absolute) else {
                throw MiAuthError.message("图形验证码地址异常，已拦截")
            }
            let img = try await transport.request(jar: session.jar, url: absolute)
            session.captchaIck = img.header("ick") ?? session.jar.find("ick")
            return .captchaRequired(imageData: img.data)
        }

        if let notificationUrl = MiPassportJSON.string(obj, "notificationUrl") {
            session.notificationUrl = MiPassportJSON.absoluteAccountURL(notificationUrl)
            session.userId = MiPassportJSON.string(obj, "userId")
            // Auto-send the first OTP, with channel fallback.
            do {
                let sent = try await sendOTPInternal(
                    session: session, channel: nil, captchaCode: nil, allowFallback: true)
                return .otpRequired(
                    channels: sent.availableChannels, active: sent.channel,
                    maskedTarget: sent.maskedTarget, sent: sent.sent,
                    captchaImageData: sent.captchaImage)
            } catch {
                let flags = session.availableFlags.isEmpty ? [8, 4] : session.availableFlags
                let channels = flags.map(MiOTPChannel.from)
                return .otpRequired(
                    channels: channels, active: channels.first ?? .email,
                    maskedTarget: session.maskedTarget, sent: false,
                    captchaImageData: nil)
            }
        }

        let desc = MiPassportJSON.string(obj, "desc")
            ?? MiPassportJSON.string(obj, "description")
            ?? "小米登录失败（code \(code)）"
        throw MiAuthError.message(desc)
    }

    // MARK: - STS exchange

    private struct STSResult {
        var serviceToken = ""
        var ssecurity = ""
        var region: String?
        var cUserId = ""
        var userId = ""
        var passToken = ""
        var finalUrl = ""
    }

    private func exchangeAuthObject(jar: MiCookieJar, res: MiHTTPResponse,
                                    obj: [String: Any], rawText: String,
                                    deviceId: String,
                                    oldPassToken: String) async throws -> MiCredentials {
        let userId = MiPassportJSON.string(obj, "userId")
            ?? headerOrCookie(res, jar, "userId")
        let ssecurity = MiPassportJSON.string(obj, "ssecurity") ?? ""
        let nonce = MiPassportJSON.rawNonce(rawText)
            ?? MiPassportJSON.string(obj, "nonce") ?? ""
        let location = MiPassportJSON.string(obj, "location") ?? ""

        var passToken = [res.header("passToken"),
                         MiPassportJSON.string(obj, "passToken"),
                         jar.find("passToken"), oldPassToken]
            .compactMap { $0 }
            .first { MiCookieJar.isValidToken($0) } ?? ""
        // Rotated passToken is only accepted if re-pass-token proves it.
        if !oldPassToken.isEmpty,
           let bodyPass = MiPassportJSON.string(obj, "passToken"),
           bodyPass != oldPassToken,
           let rePass = res.header("re-pass-token"),
           rePass.trimmingCharacters(in: .whitespaces).uppercased()
               != MiCrypto.md5HexUpper(oldPassToken) {
            passToken = oldPassToken
        }

        guard !location.isEmpty, !ssecurity.isEmpty else {
            throw MiAuthError.message("小米登录未返回 STS 地址 / ssecurity")
        }
        var stsUrl = MiPassportJSON.absoluteAccountURL(location)
        if !nonce.isEmpty, !stsUrl.contains("clientSign=") {
            let sign = MiCrypto.clientSign(nonce: nonce, ssecurity: ssecurity)
            let sep = stsUrl.contains("?") ? "&" : "?"
            stsUrl += "\(sep)clientSign=\(sign.addingPercentEncoding(withAllowedCharacters: .alphanumerics) ?? sign)"
                + "&_userIdNeedEncrypt=true"
        }

        // Fresh jar for STS: account cookies must not pose as serviceToken.
        let stsJar = MiCookieJar()
        stsJar.set("deviceId", deviceId)
        let sts = try await followSTSRedirects(jar: stsJar, startUrl: stsUrl,
                                               stopOnServiceToken: true)
        guard !sts.serviceToken.isEmpty else {
            throw MiAuthError.message("未能从小米 STS 重定向中取得 serviceToken")
        }
        let resolvedUserId = (userId?.nonEmpty ?? sts.userId)
        guard !resolvedUserId.isEmpty else {
            throw MiAuthError.message("小米登录未返回有效的 userId")
        }
        let cUserId = MiPassportJSON.string(obj, "cUserId")
            ?? MiPassportJSON.string(obj, "encryptedUserId")
            ?? sts.cUserId.nonEmpty
        return MiCredentials(
            userId: resolvedUserId, cUserId: cUserId,
            passToken: passToken.nonEmpty ?? sts.passToken,
            serviceToken: sts.serviceToken, ssecurity: ssecurity,
            deviceId: deviceId, region: MiRegion.normalize(sts.region))
    }

    private func followSTSRedirects(jar: MiCookieJar, startUrl: String,
                                    stopOnServiceToken: Bool) async throws -> STSResult {
        guard MiPassportJSON.isAllowedXiaomiHost(startUrl) else {
            throw MiAuthError.message("STS 地址异常，已拦截")
        }
        var result = STSResult()
        var current = startUrl
        result.region = Self.region(fromUrl: startUrl)
        var tipsRetried = false

        for _ in 0..<12 {
            let res = try await transport.request(jar: jar, url: current)
            if result.region == nil { result.region = Self.region(fromUrl: current) }

            if let pragma = res.header("extension-pragma"),
               let data = pragma.data(using: .utf8),
               let parsed = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
               let ssec = parsed["ssecurity"] as? String, !ssec.isEmpty {
                result.ssecurity = ssec
            }
            if let token = res.header("\(MiConstants.sid)_serviceToken")
                ?? res.header("serviceToken"),
               MiCookieJar.isValidToken(token) {
                result.serviceToken = token.trimmingCharacters(in: .whitespaces)
            }
            if let jarToken = jar.findServiceToken() { result.serviceToken = jarToken }
            result.cUserId = headerOrCookie(res, jar, "cUserId") ?? result.cUserId
            result.userId = headerOrCookie(res, jar, "userId") ?? result.userId
            result.passToken = headerOrCookie(res, jar, "passToken") ?? result.passToken
            result.finalUrl = current

            if (300..<400).contains(res.status), let location = res.header("location") {
                guard let next = URL(string: location, relativeTo: URL(string: current))?
                    .absoluteString else { break }
                guard MiPassportJSON.isAllowedXiaomiHost(next) else {
                    throw MiAuthError.message("STS 重定向到异常域名，已拦截")
                }
                if let r = Self.region(fromUrl: next) { result.region = r }
                if stopOnServiceToken && !result.serviceToken.isEmpty { break }
                current = next
                continue
            }

            // Auth2/end sometimes answers 200 "Xiaomi Account - Tips" first,
            // then the real 302 + extension-pragma on an immediate retry.
            if !stopOnServiceToken && !tipsRetried && res.status == 200
                && res.text.contains("Xiaomi Account - Tips") {
                tipsRetried = true
                continue
            }
            if !stopOnServiceToken && !result.ssecurity.isEmpty
                && result.serviceToken.isEmpty,
               let inline = Self.inlineSTSUrl(in: res.text), inline != current {
                current = inline
                continue
            }
            break
        }
        return result
    }

    private func followRedirects(jar: MiCookieJar, startUrl: String,
                                 maxHops: Int = 6) async throws -> (MiHTTPResponse, String) {
        guard MiPassportJSON.isAllowedXiaomiHost(startUrl) else {
            throw MiAuthError.message("验证地址异常，已拦截")
        }
        var current = startUrl
        var res = try await transport.request(jar: jar, url: current)
        for _ in 0..<maxHops {
            guard (300..<400).contains(res.status),
                  let location = res.header("location"),
                  let next = URL(string: location, relativeTo: URL(string: current))?
                      .absoluteString,
                  MiPassportJSON.isAllowedXiaomiHost(next) else { break }
            current = next
            res = try await transport.request(jar: jar, url: current)
        }
        return (res, current)
    }

    private func headerOrCookie(_ res: MiHTTPResponse, _ jar: MiCookieJar,
                                _ name: String) -> String? {
        if let h = res.header(name)?.trimmingCharacters(in: .whitespaces),
           MiCookieJar.isValidToken(h) { return h }
        return jar.find(name)
    }

    static func region(fromUrl url: String) -> String? {
        guard let parsed = URL(string: url),
              let host = parsed.host?.lowercased() else { return nil }
        let items = URLComponents(url: parsed, resolvingAgainstBaseURL: false)?
            .queryItems ?? []
        // p_idc (actual datacenter) beats p_ur (registration country).
        if let pIdc = items.first(where: { $0.name == "p_idc" })?.value?.lowercased() {
            if pIdc.contains("china") { return "cn" }
            if pIdc.contains("singapore") { return "sg" }
            if pIdc.contains("germany") || pIdc.contains("europe") { return "de" }
            if pIdc.contains("russia") { return "ru" }
            if pIdc.contains("india") { return "i2" }
            if pIdc.contains("oregon") || pIdc.contains("america")
                || pIdc == "us" || pIdc.contains("united states") { return "us" }
        }
        if let pUr = items.first(where: { $0.name == "p_ur" })?.value { return pUr }
        if host == "hlth.io.mi.com" { return "cn" }
        if host.hasSuffix(".hlth.io.mi.com") {
            let prefix = String(host.dropLast(".hlth.io.mi.com".count))
            if MiRegion(rawValue: prefix) != nil { return prefix }
        }
        return nil
    }

    private static func inlineSTSUrl(in text: String) -> String? {
        let pattern = #"https://[a-z0-9.-]*(?:hlth\.io\.mi\.com|sts[^\s"'<>]*)[^\s"'<>]*"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: .caseInsensitive),
              let match = regex.firstMatch(
                in: text, range: NSRange(text.startIndex..., in: text)),
              let range = Range(match.range, in: text) else { return nil }
        let url = String(text[range])
        return MiPassportJSON.isAllowedXiaomiHost(url) ? url : nil
    }

    // MARK: - OTP

    private struct SendResult {
        var channel: MiOTPChannel
        var availableChannels: [MiOTPChannel]
        var maskedTarget: String
        var sent: Bool
        var captchaImage: Data?
    }

    /// Warm the identity session exactly once. Re-calling /identity/list
    /// rotates identity_session and invalidates any code already sent.
    private func warmOTPSession(_ session: PendingSession) async {
        guard let notificationUrl = session.notificationUrl, !session.sessionWarmed
        else { return }
        var finalUrl = notificationUrl
        if let (_, landed) = try? await followRedirects(jar: session.jar,
                                                        startUrl: notificationUrl) {
            finalUrl = landed
        }
        session.finalNotificationUrl = finalUrl

        var listObj: [String: Any]?
        if var comps = URLComponents(string: finalUrl) {
            comps.path = "/identity/list"
            var items = comps.queryItems ?? []
            if !items.contains(where: { $0.name == "sid" }) {
                items.append(URLQueryItem(name: "sid", value: MiConstants.sid))
            }
            if !items.contains(where: { $0.name == "_locale" }) {
                items.append(URLQueryItem(name: "_locale", value: "en_US"))
            }
            comps.queryItems = items
            session.identityContext = items.first(where: { $0.name == "context" })?.value ?? ""
            if let listUrl = comps.url?.absoluteString,
               MiPassportJSON.isAllowedXiaomiHost(listUrl),
               let res = try? await transport.request(
                   jar: session.jar, url: listUrl,
                   headers: ["Referer": finalUrl]) {
                listObj = try? MiPassportJSON.parse(res, context: "identity/list")
            }
        }
        if session.identityContext.isEmpty {
            session.identityContext = URLComponents(string: finalUrl)?
                .queryItems?.first(where: { $0.name == "context" })?.value ?? ""
        }

        let flags = Self.parseOTPFlags(listObj: listObj, notificationUrl: finalUrl,
                                       identifier: session.username)
        session.availableFlags = flags
        if session.activeFlag == nil || !flags.contains(session.activeFlag!) {
            session.activeFlag = flags.first
        }
        if listObj != nil || session.jar.find("identity_session") != nil {
            session.sessionWarmed = true
        }
    }

    private static func parseOTPFlags(listObj: [String: Any]?, notificationUrl: String,
                                      identifier: String) -> [Int] {
        var ordered: [Int] = []
        func push(_ value: Any?) {
            let n: Int?
            if let num = value as? NSNumber { n = num.intValue }
            else if let s = value as? String { n = Int(s) }
            else { n = nil }
            if let n, (n == 4 || n == 8), !ordered.contains(n) { ordered.append(n) }
        }
        if let listObj {
            push(listObj["flag"])
            push(listObj["option"])
            if let options = listObj["options"] as? [Any] { options.forEach(push) }
        }
        if !ordered.isEmpty { return ordered }
        // Empty options (e.g. phone account asked to bind email): SMS first
        // when the URL hints flag=4 or the identifier looks like a phone.
        let hint = URLComponents(string: notificationUrl)?.queryItems?
            .first(where: { $0.name == "flag" || $0.name == "_flag" })?.value
        if hint == "4" || looksLikePhone(identifier) { return [4, 8] }
        return [8, 4]
    }

    private static func looksLikePhone(_ identifier: String) -> Bool {
        let t = identifier.trimmingCharacters(in: .whitespaces)
        guard !t.contains("@") else { return false }
        return t.range(of: #"^\+?[\d][\d\s-]{6,18}$"#, options: .regularExpression) != nil
    }

    private func probeChannel(_ session: PendingSession, flag: Int) async
        -> (ok: Bool, masked: String, unavailable: Bool, code: Int, desc: String) {
        let channel = MiOTPChannel.from(flag: flag)
        let referer = session.finalNotificationUrl ?? session.notificationUrl
            ?? MiConstants.accountDomain
        do {
            let res = try await transport.request(
                jar: session.jar,
                url: "\(MiConstants.accountDomain)/identity/auth/verify\(channel.apiSuffix)"
                    + "?_flag=\(flag)&_json=true",
                headers: ["Referer": referer])
            let obj = try MiPassportJSON.parse(res, context: "verify probe")
            let hasCode = obj["code"] != nil
            let code = hasCode ? MiPassportJSON.code(obj) : 0
            let masked = (flag == 4
                ? MiPassportJSON.string(obj, "maskedPhone") ?? MiPassportJSON.string(obj, "phone")
                : MiPassportJSON.string(obj, "maskedEmail") ?? MiPassportJSON.string(obj, "email"))
                ?? session.channelTargets[flag] ?? ""
            if !masked.isEmpty { session.channelTargets[flag] = masked }
            if hasCode && code != 0 {
                return (false, masked, true, code,
                        MiPassportJSON.string(obj, "desc") ?? "该验证通道不可用（code \(code)）")
            }
            session.verifyPageUrl = Self.verifyPageUrl(referer, flag: flag)
            return (true, masked, false, 0, "")
        } catch {
            session.verifyPageUrl = Self.verifyPageUrl(referer, flag: flag)
            return (true, session.channelTargets[flag] ?? "", false, 0, "")
        }
    }

    private static func verifyPageUrl(_ notificationUrl: String, flag: Int) -> String {
        let suffix = MiOTPChannel.from(flag: flag).apiSuffix
        return notificationUrl
            .replacingOccurrences(of: "/identity/authStart",
                                  with: "/identity/verify\(suffix)")
            .replacingOccurrences(of: "/fe/service/identity/authStart",
                                  with: "/fe/service/identity/verify\(suffix)")
    }

    private enum TicketAttempt {
        case sent(flag: Int, masked: String)
        case needsCaptcha(flag: Int, masked: String, captchaUrl: String?,
                          referer: String, image: Data?)
        case failed(flag: Int, code: Int, desc: String, unavailable: Bool)
    }

    private func sendTicket(_ session: PendingSession, flag: Int,
                            captchaCode: String?,
                            deferCaptchaFetch: Bool) async throws -> TicketAttempt {
        let probe = await probeChannel(session, flag: flag)
        guard probe.ok else {
            return .failed(flag: flag, code: probe.code, desc: probe.desc,
                           unavailable: probe.unavailable)
        }
        let channel = MiOTPChannel.from(flag: flag)
        var query: [(String, String)] = [("_dc", String(Int64(Date().timeIntervalSince1970 * 1000)))]
        if !session.identityContext.isEmpty {
            query += [("sid", MiConstants.sid), ("context", session.identityContext),
                      ("mask", "0"), ("_locale", "en_US")]
        }
        let endpoint = "\(MiConstants.accountDomain)/identity/auth/send\(channel.apiSuffix)Ticket"
            + "?\(formEncode(query))"

        let trimmedCaptcha = captchaCode?.trimmingCharacters(in: .whitespaces) ?? ""
        if !trimmedCaptcha.isEmpty, let ick = session.otpCaptchaIck {
            session.jar.setOverride("ick", ick)
        }
        var fields: [(String, String)] = [
            ("_flag", String(flag)),
            ("retry", String(session.otpSendCount)),
            ("icode", trimmedCaptcha),
            ("_json", "true")
        ]
        if !trimmedCaptcha.isEmpty, let ick = session.jar.find("ick") {
            fields.append(("ick", ick))
        }
        let referer = session.verifyPageUrl ?? session.finalNotificationUrl
            ?? session.notificationUrl ?? MiConstants.accountDomain
        let res = try await transport.request(
            jar: session.jar, url: endpoint, method: "POST",
            headers: ["Content-Type": "application/x-www-form-urlencoded",
                      "Referer": referer, "X-Requested-With": "XMLHttpRequest"],
            body: formEncode(fields))
        let obj = try MiPassportJSON.parse(res, context: "sendTicket")
        let code = MiPassportJSON.code(obj)

        if code == 0 {
            session.otpSendCount += 1
            session.sentFlag = flag
            session.activeFlag = flag
            session.captchaFlag = nil
            session.ticketSent = true
            session.maskedTarget = probe.masked
            session.otpCaptchaIck = nil
            return .sent(flag: flag, masked: probe.masked)
        }
        if code == 87001, let captchaUrl = MiPassportJSON.string(obj, "captchaUrl") {
            let absolute = MiPassportJSON.absoluteAccountURL(captchaUrl)
            guard MiPassportJSON.isAllowedXiaomiHost(absolute) else {
                throw MiAuthError.message("图形验证码地址异常，已拦截")
            }
            if deferCaptchaFetch {
                return .needsCaptcha(flag: flag, masked: probe.masked,
                                     captchaUrl: absolute, referer: referer, image: nil)
            }
            let img = try await transport.request(
                jar: session.jar, url: absolute, headers: ["Referer": referer])
            session.otpCaptchaIck = img.header("ick") ?? session.jar.find("ick")
            session.captchaFlag = flag
            if !session.ticketSent {
                session.activeFlag = flag
                session.maskedTarget = probe.masked
            }
            return .needsCaptcha(flag: flag, masked: probe.masked,
                                 captchaUrl: nil, referer: referer, image: img.data)
        }
        session.otpCaptchaIck = nil
        return .failed(flag: flag, code: code,
                       desc: MiPassportJSON.string(obj, "desc")
                           ?? "发送验证码失败（code \(code)）",
                       unavailable: code == 66108)
    }

    private func sendOTPInternal(session: PendingSession, channel: MiOTPChannel?,
                                 captchaCode: String?,
                                 allowFallback: Bool) async throws -> SendResult {
        await warmOTPSession(session)
        let available = session.availableFlags.isEmpty ? [8, 4] : session.availableFlags
        let candidates: [Int]
        if let channel {
            candidates = [channel.flag]
        } else if allowFallback {
            candidates = available
        } else if captchaCode != nil, let captchaFlag = session.captchaFlag {
            candidates = [captchaFlag]
        } else {
            candidates = [session.activeFlag ?? available[0]]
        }

        var captchaFallback: (flag: Int, masked: String, url: String?,
                              referer: String, image: Data?)?
        var lastError = "发送验证码失败"

        for (index, flag) in candidates.enumerated() {
            let deferFetch = allowFallback
                && (index < candidates.count - 1 || captchaFallback != nil)
            let attempt = try await sendTicket(session, flag: flag,
                                               captchaCode: captchaCode,
                                               deferCaptchaFetch: deferFetch)
            switch attempt {
            case .sent(let flag, let masked):
                let remaining = session.availableFlags.isEmpty ? available : session.availableFlags
                return SendResult(channel: .from(flag: flag),
                                  availableChannels: remaining.map(MiOTPChannel.from),
                                  maskedTarget: masked, sent: true, captchaImage: nil)
            case .needsCaptcha(let flag, let masked, let url, let referer, let image):
                if captchaFallback == nil {
                    captchaFallback = (flag, masked, url, referer, image)
                }
                if !allowFallback { break }
                continue
            case .failed(let flag, let code, let desc, let unavailable):
                lastError = desc
                if (unavailable || code == 66108), session.availableFlags.count > 1 {
                    session.availableFlags.removeAll { $0 == flag }
                }
            }
        }

        if let fallback = captchaFallback {
            var image = fallback.image
            if image == nil, let url = fallback.url {
                let img = try await transport.request(
                    jar: session.jar, url: url, headers: ["Referer": fallback.referer])
                session.otpCaptchaIck = img.header("ick") ?? session.jar.find("ick")
                image = img.data
            }
            session.captchaFlag = fallback.flag
            if !session.ticketSent {
                session.activeFlag = fallback.flag
                session.maskedTarget = fallback.masked
            }
            let remaining = session.availableFlags.isEmpty ? available : session.availableFlags
            return SendResult(channel: .from(flag: fallback.flag),
                              availableChannels: remaining.map(MiOTPChannel.from),
                              maskedTarget: fallback.masked, sent: false,
                              captchaImage: image)
        }
        throw MiAuthError.message(lastError)
    }

    private func verifyOTPInternal(session: PendingSession,
                                   code otpCode: String) async throws -> MiCredentials {
        await warmOTPSession(session)
        guard session.ticketSent,
              let flag = session.sentFlag ?? session.activeFlag
                  ?? session.availableFlags.first else {
            throw MiAuthError.message("尚未发送验证码，请先点「发送验证码」")
        }
        let channel = MiOTPChannel.from(flag: flag)
        var query: [(String, String)] = [("_dc", String(Int64(Date().timeIntervalSince1970 * 1000)))]
        if !session.identityContext.isEmpty {
            query += [("_flag", String(flag)), ("_json", "true"),
                      ("sid", MiConstants.sid), ("context", session.identityContext),
                      ("mask", "0"), ("_locale", "en_US")]
        }
        let endpoint = "\(MiConstants.accountDomain)/identity/auth/verify\(channel.apiSuffix)"
            + "?\(formEncode(query))"
        let trimmed = otpCode.trimmingCharacters(in: .whitespaces)
        var fields: [(String, String)] = [
            ("_flag", String(flag)), ("ticket", trimmed),
            ("trust", "true"), ("_json", "true")
        ]
        if let ick = session.jar.find("ick") { fields.append(("ick", ick)) }
        let referer = session.verifyPageUrl ?? session.finalNotificationUrl
            ?? session.notificationUrl ?? MiConstants.accountDomain
        let res = try await transport.request(
            jar: session.jar, url: endpoint, method: "POST",
            headers: ["Content-Type": "application/x-www-form-urlencoded",
                      "Referer": referer, "X-Requested-With": "XMLHttpRequest"],
            body: formEncode(fields))
        let obj = try MiPassportJSON.parse(res, context: "verifyOTP")
        let code = MiPassportJSON.code(obj)
        guard code == 0 else {
            throw MiAuthError.message(Self.verifyErrorMessage(code: code, obj: obj))
        }

        // Attempt 0: follow location to Auth2/end, harvest pragma + STS.
        var finish: STSResult?
        let finishUrl = MiPassportJSON.string(obj, "location")
            .map(MiPassportJSON.absoluteAccountURL)
            ?? (!session.identityContext.isEmpty
                ? "\(MiConstants.accountDomain)/identity/result/check"
                    + "?sid=\(MiConstants.sid)"
                    + "&context=\(session.identityContext.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? session.identityContext)"
                    + "&_locale=en_US"
                : nil)
        if let finishUrl {
            finish = try? await followSTSRedirects(jar: session.jar, startUrl: finishUrl,
                                                   stopOnServiceToken: false)
        }
        let inlineUserId = MiPassportJSON.string(obj, "userId") ?? ""
        let inlinePass = MiPassportJSON.string(obj, "passToken") ?? ""
        if !inlineUserId.isEmpty, MiCookieJar.isValidToken(inlinePass) {
            session.jar.setOverride("userId", inlineUserId)
            session.jar.setOverride("passToken", inlinePass)
        }
        if let finish, !finish.ssecurity.isEmpty, !finish.serviceToken.isEmpty {
            let userId = [finish.userId, inlineUserId,
                          session.jar.find("userId") ?? "", session.userId ?? ""]
                .first { !$0.isEmpty } ?? ""
            if !userId.isEmpty {
                return MiCredentials(
                    userId: userId,
                    cUserId: finish.cUserId.nonEmpty ?? session.jar.find("cUserId"),
                    passToken: [finish.passToken, inlinePass,
                                session.jar.find("passToken") ?? ""]
                        .first { MiCookieJar.isValidToken($0) } ?? "",
                    serviceToken: finish.serviceToken, ssecurity: finish.ssecurity,
                    deviceId: session.deviceId,
                    region: MiRegion.normalize(finish.region))
            }
        }

        // Attempt 1: loginStep2 trust binding.
        if let step1 = headerOrCookie(res, session.jar, "step1Token"),
           let sign = MiPassportJSON.string(obj, "_sign"),
           let qs = MiPassportJSON.string(obj, "qs"),
           let callback = MiPassportJSON.string(obj, "callback") {
            session.jar.setOverride("deviceId", session.deviceId)
            session.jar.setOverride("step1Token", step1)
            let fields: [(String, String)] = [
                ("user", inlineUserId.nonEmpty ?? session.userId ?? session.username),
                ("code", trimmed), ("_sign", sign), ("qs", qs),
                ("callback", callback), ("trust", "true"),
                ("sid", MiConstants.sid), ("_json", "true"), ("_locale", "en")
            ]
            if let step2 = try? await transport.request(
                jar: session.jar,
                url: "\(MiConstants.accountDomain)/pass/loginStep2",
                method: "POST",
                headers: ["Content-Type": "application/x-www-form-urlencoded"],
                body: formEncode(fields)),
               let step2Obj = try? MiPassportJSON.parse(step2, context: "loginStep2"),
               MiPassportJSON.code(step2Obj) == 0,
               step2Obj["location"] != nil, step2Obj["ssecurity"] != nil,
               let creds = try? await exchangeAuthObject(
                   jar: session.jar, res: step2, obj: step2Obj,
                   rawText: MiPassportJSON.stripPrefix(step2.text),
                   deviceId: session.deviceId, oldPassToken: "") {
                return creds
            }
        }

        // Attempt 2: serviceLogin on the now-trusted jar.
        session.jar.setOverride("deviceId", session.deviceId)
        let slUrl = "\(MiConstants.accountDomain)/pass/serviceLogin"
            + "?sid=\(MiConstants.sid)&_json=true"
            + "&callback=\(MiConstants.stsCallback.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed) ?? MiConstants.stsCallback)"
            + "&d=\(session.deviceId)"
        let slRes = try await transport.request(jar: session.jar, url: slUrl)
        let slObj = try MiPassportJSON.parse(slRes, context: "post-OTP serviceLogin")
        if MiPassportJSON.code(slObj) == 0, slObj["location"] != nil,
           slObj["ssecurity"] != nil {
            return try await exchangeAuthObject(
                jar: session.jar, res: slRes, obj: slObj,
                rawText: MiPassportJSON.stripPrefix(slRes.text),
                deviceId: session.deviceId, oldPassToken: "")
        }

        // Attempt 3: re-run password auth with the fresh meta triplet.
        var authFields: [(String, String)] = [
            ("sid", MiConstants.sid), ("hash", session.passwordHash),
            ("callback", MiPassportJSON.string(slObj, "callback") ?? MiConstants.stsCallback),
            ("qs", MiPassportJSON.string(slObj, "qs") ?? "?sid=\(MiConstants.sid)&_json=true"),
            ("user", session.username), ("_json", "true"), ("_locale", "en")
        ]
        if let sign = MiPassportJSON.string(slObj, "_sign") {
            authFields.append(("_sign", sign))
        }
        let authRes = try await transport.request(
            jar: session.jar,
            url: "\(MiConstants.accountDomain)/pass/serviceLoginAuth2",
            method: "POST",
            headers: ["Content-Type": "application/x-www-form-urlencoded"],
            body: formEncode(authFields))
        let authObj = try MiPassportJSON.parse(authRes, context: "post-OTP serviceLoginAuth2")
        let authCode = MiPassportJSON.code(authObj)
        if authCode == 0, authObj["location"] != nil, authObj["ssecurity"] != nil {
            return try await exchangeAuthObject(
                jar: session.jar, res: authRes, obj: authObj,
                rawText: MiPassportJSON.stripPrefix(authRes.text),
                deviceId: session.deviceId, oldPassToken: "")
        }

        // Attempt 4: passToken cookie + refresh.
        if let passToken = session.jar.find("passToken") {
            let userId = [inlineUserId, session.jar.find("userId") ?? "",
                          session.userId ?? ""].first { !$0.isEmpty } ?? ""
            if !userId.isEmpty {
                return try await refresh(MiCredentials(
                    userId: userId, cUserId: nil, passToken: passToken,
                    serviceToken: "", ssecurity: "",
                    deviceId: session.deviceId, region: .sg))
            }
        }

        if Self.isSecuritySetupUrl(finishUrl) || Self.isSecuritySetupUrl(finish?.finalUrl) {
            throw MiAuthError.bindEmailRequired
        }
        throw MiAuthError.message(
            "验证码已通过，但最终登录返回 code \(authCode)，请重新登录")
    }

    private static func isSecuritySetupUrl(_ url: String?) -> Bool {
        guard let url else { return false }
        return url.range(of: #"/(?:fe/service/setEmail|pass2/userinfo/start|identity/set/security/info)"#,
                         options: [.regularExpression, .caseInsensitive]) != nil
    }

    private static func verifyErrorMessage(code: Int, obj: [String: Any]) -> String {
        let desc = MiPassportJSON.string(obj, "desc")
            ?? MiPassportJSON.string(obj, "description") ?? ""
        switch code {
        case 70014:
            return desc.isEmpty ? "验证码错误或已过期，请核对或重新发送" : "\(desc)（70014）"
        case 2:
            return desc.isEmpty
                ? "验证码被拒或会话失效，请重新发送，或取消后重新登录" : "\(desc)（2）"
        case 87001:
            return "需要先完成图形验证码，请点重新发送（87001）"
        default:
            return desc.isEmpty ? "验证码校验失败（code \(code)）" : desc
        }
    }
}

extension String {
    var nonEmpty: String? {
        let t = trimmingCharacters(in: .whitespaces)
        return t.isEmpty ? nil : t
    }
}
