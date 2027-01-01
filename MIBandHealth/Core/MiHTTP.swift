import Foundation

/// Minimal HTTP layer for Xiaomi Passport / Mi Fitness cloud.
///
/// Why not plain URLSession defaults:
/// 1. Redirects must be followed manually, hop by hop, so `Location`,
///    `Set-Cookie` and `extension-pragma` can be harvested at each step.
/// 2. System cookie storage must stay out of the way — Xiaomi's auth
///    cookies need the single-valued override semantics in `MiCookieJar`.
/// 3. Response bodies are read as raw text/Data. Passport JSON carries a
///    64-bit `nonce` that must never pass through a JSON number.
struct MiHTTPResponse: Sendable {
    var status: Int
    var headers: [String: String] // lowercased keys
    var setCookies: [String]
    var data: Data

    var text: String { String(data: data, encoding: .utf8) ?? "" }
    var isOK: Bool { (200..<300).contains(status) }
    func header(_ name: String) -> String? { headers[name.lowercased()] }
}

enum MiConstants {
    static let sid = "miothealth"
    static let stsCallback = "https://sts-hlth.io.mi.com/healthapp/sts"
    static let accountDomain = "https://account.xiaomi.com"
    static let userAgent =
        "APP/com.xiaomi.miwatch.pro APPV/3.49.1 iosPassportSDK/4.2.64 iOS/18.7.8 " +
        "MK/aVBob25lMTQsMw== DEVT/aVBob25l DEVS/aU9T BRA/QXBwbGU= L/en_US miHSTS"
    static let authKey = "rwelJuWBFJxmbMKD"
}

final class MiHTTPTransport: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    private var session: URLSession!

    override init() {
        super.init()
        let config = URLSessionConfiguration.ephemeral
        config.httpShouldHandleCookies = false
        config.httpCookieAcceptPolicy = .never
        config.httpCookieStorage = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        config.urlCache = nil
        config.timeoutIntervalForRequest = 30
        session = URLSession(configuration: config, delegate: self, delegateQueue: nil)
    }

    // Manual redirects: never let URLSession follow them for us.
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func request(url: String, method: String = "GET",
                 headers: [String: String] = [:], body: String? = nil,
                 timeout: TimeInterval = 30) async throws -> MiHTTPResponse {
        guard let parsed = URL(string: url) else {
            throw MiAuthError.message("无效的请求地址")
        }
        var req = URLRequest(url: parsed)
        req.httpMethod = method
        req.timeoutInterval = timeout
        req.cachePolicy = .reloadIgnoringLocalCacheData
        if headers.keys.allSatisfy({ $0.lowercased() != "user-agent" }) {
            req.setValue(MiConstants.userAgent, forHTTPHeaderField: "User-Agent")
        }
        for (k, v) in headers { req.setValue(v, forHTTPHeaderField: k) }
        if let body { req.httpBody = Data(body.utf8) }

        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse else {
            throw MiAuthError.message("服务器返回了非 HTTP 响应")
        }
        var headerMap: [String: String] = [:]
        for (k, v) in http.allHeaderFields {
            if let key = k as? String, let value = v as? String {
                headerMap[key.lowercased()] = value
            }
        }
        let setCookies = MiCookieJar.splitSetCookieHeaders(
            http.value(forHTTPHeaderField: "Set-Cookie"))
        return MiHTTPResponse(status: http.statusCode, headers: headerMap,
                              setCookies: setCookies, data: data)
    }
}

func formEncode(_ fields: [(String, String)]) -> String {
    var comps = URLComponents()
    comps.queryItems = fields.map { URLQueryItem(name: $0.0, value: $0.1) }
    // URLComponents leaves "+" unescaped in values; form encoding needs %2B.
    return (comps.percentEncodedQuery ?? "")
        .replacingOccurrences(of: "+", with: "%2B")
}

// MARK: - Cookie jar

/// Port of miband-pulse `SimpleCookieJar`.
///
/// The critical behaviour: Xiaomi issues auth cookies first as host-only
/// on `account.xiaomi.com`, then again on `.xiaomi.com`. RFC 6265 sorting
/// would send the stale host-only value and OTP verification would fail
/// forever with `code 2`. For the six single-valued auth cookies, a new
/// value therefore evicts every older same-name entry under *.xiaomi.com.
final class MiCookieJar: @unchecked Sendable {
    private struct Entry {
        var name: String
        var value: String
        var domain: String
        var hostOnly: Bool
        var seq: Int
    }

    private var cookies: [String: Entry] = [:]
    private var nextSeq = 1
    private let lock = NSLock()

    private static let singleValued: Set<String> = [
        "identity_session", "ick", "step1Token", "passToken", "userId", "cUserId"
    ]

    private func key(domain: String, hostOnly: Bool, name: String) -> String {
        "\(domain)|\(hostOnly ? "H" : "D")|\(name)"
    }

    static func normalizeDomain(_ domain: String) -> String {
        var d = domain.trimmingCharacters(in: .whitespaces).lowercased()
        if d.hasPrefix(".") { d.removeFirst() }
        return d
    }

    static func isValidToken(_ value: String?) -> Bool {
        let v = (value ?? "").trimmingCharacters(in: .whitespaces)
        return !v.isEmpty && v.uppercased() != "EXPIRED"
    }

    private static func clean(_ value: String) -> String {
        var v = value.trimmingCharacters(in: .whitespaces)
        if v.hasPrefix("\"") && v.hasSuffix("\"") && v.count >= 2 {
            v = String(v.dropFirst().dropLast())
        }
        return v
    }

    func set(_ name: String, _ value: String, domain: String = ".xiaomi.com",
             hostOnly: Bool = false) {
        lock.lock(); defer { lock.unlock() }
        let clean = Self.clean(value)
        let norm = Self.normalizeDomain(domain)
        guard Self.isValidToken(clean) else {
            cookies.removeValue(forKey: key(domain: norm, hostOnly: hostOnly, name: name))
            return
        }
        cookies[key(domain: norm, hostOnly: hostOnly, name: name)] =
            Entry(name: name, value: clean, domain: norm, hostOnly: hostOnly, seq: nextSeq)
        nextSeq += 1
    }

    func setOverride(_ name: String, _ value: String, domain: String = ".xiaomi.com") {
        let norm = Self.normalizeDomain(domain)
        lock.lock()
        cookies = cookies.filter { _, e in
            !(e.name == name && (e.domain == norm || e.domain.hasSuffix("." + norm)))
        }
        lock.unlock()
        set(name, value, domain: domain, hostOnly: false)
    }

    func ingest(setCookieHeaders: [String], requestHost: String) {
        lock.lock(); defer { lock.unlock() }
        let reqHost = Self.normalizeDomain(requestHost)
        for raw in Self.splitSetCookieHeaders(setCookieHeaders.joined(separator: ", ")) {
            let parts = raw.split(separator: ";").map {
                $0.trimmingCharacters(in: .whitespaces)
            }
            guard let first = parts.first, let eq = first.firstIndex(of: "="),
                  eq > first.startIndex else { continue }
            let name = String(first[..<eq]).trimmingCharacters(in: .whitespaces)
            let value = Self.clean(String(first[first.index(after: eq)...]))

            var domain = reqHost
            var hostOnly = true
            var rejected = false
            var expired = !Self.isValidToken(value)

            func trusted(_ d: String) -> Bool {
                d == "xiaomi.com" || d.hasSuffix(".xiaomi.com")
                    || d == "mi.com" || d.hasSuffix(".mi.com")
            }
            for attr in parts.dropFirst() {
                let lower = attr.lowercased()
                if lower.hasPrefix("domain=") {
                    let specified = Self.normalizeDomain(String(attr.dropFirst(7)))
                    if !specified.isEmpty {
                        let direct = reqHost == specified || reqHost.hasSuffix("." + specified)
                        // STS issues serviceToken with Domain=.hlth.io.mi.com from
                        // sts-hlth.io.mi.com — allow sibling cookies only when both
                        // sides are Xiaomi/Mi hosts.
                        let sibling = trusted(reqHost) && trusted(specified)
                        if direct || sibling {
                            domain = specified
                            hostOnly = false
                        } else {
                            rejected = true
                        }
                    }
                } else if lower.hasPrefix("max-age=") {
                    if let age = Int(attr.dropFirst(8).trimmingCharacters(in: .whitespaces)),
                       age <= 0 { expired = true }
                } else if lower.hasPrefix("expires=") {
                    let rawDate = String(attr.dropFirst(8)).trimmingCharacters(in: .whitespaces)
                    let fmt = DateFormatter()
                    fmt.locale = Locale(identifier: "en_US_POSIX")
                    fmt.timeZone = TimeZone(secondsFromGMT: 0)
                    fmt.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
                    if let date = fmt.date(from: rawDate), date <= Date() { expired = true }
                }
            }
            if rejected { continue }

            let isSingle = Self.singleValued.contains(name)
                && (domain == "xiaomi.com" || domain.hasSuffix(".xiaomi.com"))
            if expired {
                if isSingle && !hostOnly {
                    cookies = cookies.filter { _, e in
                        !(e.name == name && (e.domain == domain || e.domain.hasSuffix("." + domain)))
                    }
                } else {
                    cookies.removeValue(forKey: key(domain: domain, hostOnly: hostOnly, name: name))
                }
            } else {
                if isSingle {
                    cookies = cookies.filter { _, e in
                        !(e.name == name
                          && (e.domain == "xiaomi.com" || e.domain.hasSuffix(".xiaomi.com")))
                    }
                }
                cookies[key(domain: domain, hostOnly: hostOnly, name: name)] =
                    Entry(name: name, value: value, domain: domain,
                          hostOnly: hostOnly, seq: nextSeq)
                nextSeq += 1
            }
        }
    }

    func header(forHost host: String) -> String {
        lock.lock(); defer { lock.unlock() }
        let h = Self.normalizeDomain(host)
        let candidates = cookies.values
            .filter { e in
                e.hostOnly ? h == e.domain
                    : (h == e.domain || h.hasSuffix("." + e.domain))
            }
            .sorted { a, b in
                if a.domain.count != b.domain.count { return a.domain.count < b.domain.count }
                if a.hostOnly != b.hostOnly { return !a.hostOnly && b.hostOnly }
                return a.seq < b.seq
            }
        var matched: [String: String] = [:]
        var order: [String] = []
        for c in candidates {
            if matched[c.name] == nil { order.append(c.name) }
            matched[c.name] = c.value
        }
        return order.map { "\($0)=\(matched[$0]!)" }.joined(separator: "; ")
    }

    func find(_ name: String) -> String? {
        lock.lock(); defer { lock.unlock() }
        return cookies.values
            .filter { $0.name == name && Self.isValidToken($0.value) }
            .max { $0.seq < $1.seq }?.value
    }

    func findServiceToken() -> String? {
        if let t = find("\(MiConstants.sid)_serviceToken") { return t }
        lock.lock(); defer { lock.unlock() }
        return cookies.values
            .filter {
                $0.name == "serviceToken" && Self.isValidToken($0.value)
                    && ($0.domain == "mi.com" || $0.domain.hasSuffix(".mi.com"))
            }
            .max { $0.seq < $1.seq }?.value
    }

    /// Splits a combined Set-Cookie header, preserving commas inside
    /// `Expires=Wed, 21 Oct 2015 07:28:00 GMT`.
    static func splitSetCookieHeaders(_ raw: String?) -> [String] {
        guard let raw, !raw.isEmpty else { return [] }
        let chars = Array(raw)
        var out: [String] = []
        var pos = 0

        func skipWS() {
            while pos < chars.count && chars[pos] == " " { pos += 1 }
        }
        while pos < chars.count {
            var start = pos
            var separatorFound = false
            while pos < chars.count {
                skipWS()
                guard pos < chars.count else { break }
                if chars[pos] == "," {
                    let lastComma = pos
                    pos += 1
                    skipWS()
                    let nextStart = pos
                    while pos < chars.count
                            && chars[pos] != "=" && chars[pos] != ";" && chars[pos] != "," {
                        pos += 1
                    }
                    if pos < chars.count && chars[pos] == "=" {
                        separatorFound = true
                        pos = nextStart
                        let part = String(chars[start..<lastComma])
                            .trimmingCharacters(in: .whitespaces)
                        if !part.isEmpty { out.append(part) }
                        start = pos
                    } else {
                        pos = lastComma + 1
                    }
                } else {
                    pos += 1
                }
            }
            if !separatorFound || pos >= chars.count {
                let tail = String(chars[start...]).trimmingCharacters(in: .whitespaces)
                if !tail.isEmpty { out.append(tail) }
            }
        }
        return out
    }
}

extension MiHTTPTransport {
    /// Request through a cookie jar: attaches jar cookies, ingests Set-Cookie.
    func request(jar: MiCookieJar, url: String, method: String = "GET",
                 headers: [String: String] = [:], body: String? = nil,
                 timeout: TimeInterval = 30) async throws -> MiHTTPResponse {
        var merged = headers
        if let host = URL(string: url)?.host {
            let cookie = jar.header(forHost: host)
            if !cookie.isEmpty { merged["Cookie"] = cookie }
        }
        let res = try await request(url: url, method: method, headers: merged,
                                    body: body, timeout: timeout)
        if let host = URL(string: url)?.host {
            jar.ingest(setCookieHeaders: res.setCookies, requestHost: host)
        }
        return res
    }
}

// MARK: - Passport JSON helpers

enum MiPassportJSON {
    static let prefix = "&&&START&&&"

    static func stripPrefix(_ text: String) -> String {
        var t = text.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.hasPrefix(prefix) {
            t = String(t.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return t
    }

    static func parse(_ res: MiHTTPResponse, context: String) throws -> [String: Any] {
        let raw = stripPrefix(res.text)
        guard let data = raw.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data),
              let dict = obj as? [String: Any] else {
            throw MiAuthError.message(
                "小米 Passport 在 \(context) 返回了意外响应（HTTP \(res.status)）")
        }
        return dict
    }

    /// Extract the raw 64-bit nonce string BEFORE JSON parsing rounds it.
    static func rawNonce(_ rawText: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: #""nonce"\s*:\s*"?(-?\d+)"?"#),
              let match = regex.firstMatch(
                in: rawText, range: NSRange(rawText.startIndex..., in: rawText)),
              let range = Range(match.range(at: 1), in: rawText) else { return nil }
        return String(rawText[range])
    }

    static func string(_ obj: [String: Any], _ key: String) -> String? {
        if let s = obj[key] as? String, !s.isEmpty { return s }
        if let n = obj[key] as? NSNumber { return n.stringValue }
        return nil
    }

    static func code(_ obj: [String: Any]) -> Int {
        if let n = obj["code"] as? NSNumber { return n.intValue }
        if let s = obj["code"] as? String, let n = Int(s) { return n }
        return -1
    }

    static func absoluteAccountURL(_ url: String) -> String {
        if url.hasPrefix("http://") || url.hasPrefix("https://") { return url }
        return MiConstants.accountDomain + (url.hasPrefix("/") ? "" : "/") + url
    }

    static func isAllowedXiaomiHost(_ url: String) -> Bool {
        guard let parsed = URL(string: url), parsed.scheme == "https",
              let host = parsed.host?.lowercased() else { return false }
        return host == "xiaomi.com" || host.hasSuffix(".xiaomi.com")
            || host == "mi.com" || host.hasSuffix(".mi.com")
    }
}
