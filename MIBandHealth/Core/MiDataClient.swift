import Foundation

/// Encrypted Mi Fitness cloud client.
/// Ported from miband-pulse `packages/core/src/miclient/client.ts`
/// (CC BY-NC-SA 4.0 — see NOTICE.md).
actor MiDataClient {
    private let credentials: MiCredentials
    private let transport = MiHTTPTransport()
    private let timeout: TimeInterval

    init(credentials: MiCredentials, timeout: TimeInterval = 30) {
        self.credentials = credentials
        self.timeout = timeout
    }

    private var healthHost: String { credentials.region.healthHost }

    private var cookieHeader: String {
        let identity = credentials.cUserId?.nonEmpty.map { "cUserId=\($0)" }
            ?? "userId=\(credentials.userId)"
        return [
            "serviceToken=\(credentials.serviceToken)",
            identity,
            "PassportDeviceId=\(credentials.deviceId)",
            "locale=en",
            "auth_key=\(MiConstants.authKey)"
        ].joined(separator: "; ")
    }

    /// One encrypted POST. `payload` must serialize deterministically —
    /// the signature covers the exact plaintext string.
    func encryptedPost(path: String, payloadJSON: String) async throws -> [String: Any] {
        let maxAttempts = timeout > 5 ? 3 : 1
        var lastError: Error?
        for attempt in 1...maxAttempts {
            do {
                return try await encryptedPostOnce(path: path, payloadJSON: payloadJSON)
            } catch {
                lastError = error
                guard attempt < maxAttempts, Self.isRetryable(error) else { throw error }
                let delay = 0.3 * pow(2.0, Double(attempt - 1))
                    + Double.random(in: 0...0.2)
                try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            }
        }
        throw lastError ?? MiAuthError.message("请求失败")
    }

    private func encryptedPostOnce(path: String,
                                   payloadJSON: String) async throws -> [String: Any] {
        let encrypted = try MiCrypto.buildEncryptedRequest(
            path: path, ssecurity: credentials.ssecurity, plaintext: payloadJSON)
        let res = try await transport.request(
            url: "https://\(healthHost)\(path)", method: "POST",
            headers: ["Content-Type": "application/x-www-form-urlencoded",
                      "Cookie": cookieHeader],
            body: formEncode(encrypted.formFields), timeout: timeout)

        if res.status == 401 || res.status == 403 {
            throw MiAuthError.sessionExpired("小米云端拒绝了会话（HTTP \(res.status)）")
        }
        let body = res.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard res.isOK else {
            let transient = [408, 429, 500, 502, 503, 504].contains(res.status)
            throw MiAuthError.message(
                "\(transient ? "Transient " : "")小米云端 HTTP \(res.status)")
        }
        guard !body.isEmpty else {
            throw MiAuthError.message("Transient 小米云端返回空响应")
        }
        // Credential errors sometimes come back as plain JSON on HTTP 200 —
        // never feed those to the RC4 decryptor.
        if body.hasPrefix("{"),
           let data = body.data(using: .utf8),
           let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           obj["code"] != nil {
            try Self.checkCode(obj)
            return obj
        }
        let decrypted: String
        do {
            decrypted = try MiCrypto.decryptResponseText(
                signedNonce: encrypted.signedNonce, responseBase64: body)
        } catch {
            if body.hasPrefix("<") || body.lowercased().contains("login") {
                throw MiAuthError.sessionExpired("小米云端返回登录页，会话已过期")
            }
            throw error
        }
        guard let data = decrypted.data(using: .utf8),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        else {
            throw MiAuthError.sessionExpired("解密后的响应不是有效 JSON，会话可能已过期")
        }
        try Self.checkCode(obj)
        return obj
    }

    private static func checkCode(_ obj: [String: Any]) throws {
        let code = MiPassportJSON.code(obj)
        guard code != 0 else { return }
        let msg = MiPassportJSON.string(obj, "message")
            ?? MiPassportJSON.string(obj, "msg") ?? "Mi error \(code)"
        if code == 401 || code == 403 || code == -1
            || msg.range(of: "auth|token|login|expired",
                         options: [.regularExpression, .caseInsensitive]) != nil {
            throw MiAuthError.sessionExpired(msg)
        }
        throw MiAuthError.message("小米 API 错误（\(code)）：\(msg)")
    }

    private static func isRetryable(_ error: Error) -> Bool {
        if case MiAuthError.sessionExpired = error { return false }
        let text = (error as? LocalizedError)?.errorDescription
            ?? error.localizedDescription
        return text.range(
            of: "timeout|timed out|network|offline|empty response|Transient|HTTP (408|429|500|502|503|504)",
            options: [.regularExpression, .caseInsensitive]) != nil
            || (error as? URLError) != nil
    }

    // MARK: - Endpoints

    func fetchByTime(key: String, startSec: Int64, endSec: Int64,
                     maxPages: Int = 80) async throws -> [MiRawEntry] {
        var all: [MiRawEntry] = []
        var nextKey: String?
        for _ in 0..<maxPages {
            var payload = "{\"key\":\"\(key)\",\"start_time\":\(startSec),"
                + "\"end_time\":\(endSec),\"reverse\":true"
            if let nextKey {
                payload += ",\"next_key\":\"\(Self.jsonEscape(nextKey))\""
            }
            payload += "}"
            let res = try await encryptedPost(
                path: "/app/v1/data/get_fitness_data_by_time", payloadJSON: payload)
            let result = res["result"] as? [String: Any]
            let list = result?["data_list"] as? [[String: Any]] ?? []
            for item in list {
                guard let value = Self.valueString(item["value"]) else { continue }
                all.append(MiRawEntry(
                    key: item["key"] as? String ?? key,
                    time: Self.int64(item["time"]) ?? 0,
                    value: value,
                    sid: item["sid"] as? String,
                    zoneOffsetSec: Self.double(item["zone_offset"])))
            }
            let hasMore = (result?["has_more"] as? NSNumber)?.boolValue ?? false
            let next = result?["next_key"] as? String
            guard hasMore, let next, !next.isEmpty, next != nextKey else { break }
            nextKey = next
        }
        return all
    }

    /// High-volume streams are paged ~2,200 rows at a time; chunking by
    /// day and fetching concurrently is several times faster.
    func fetchByTimeChunked(key: String, startSec: Int64, endSec: Int64,
                            chunkSec: Int64 = 3 * 86_400) async throws -> [MiRawEntry] {
        guard endSec - startSec > chunkSec else {
            return try await fetchByTime(key: key, startSec: startSec, endSec: endSec)
        }
        var chunks: [(Int64, Int64)] = []
        var cursor = endSec
        while cursor > startSec {
            let chunkStart = max(startSec, cursor - chunkSec)
            chunks.append((chunkStart, cursor))
            if chunkStart <= startSec { break }
            cursor = chunkStart
        }
        // Cap concurrency at 4 chunks, mirroring the reference client.
        var out: [MiRawEntry] = []
        var index = 0
        while index < chunks.count {
            let batch = Array(chunks[index..<min(index + 4, chunks.count)])
            index += batch.count
            let client = self
            let rows = try await withThrowingTaskGroup(of: [MiRawEntry].self) { group in
                for (s, e) in batch {
                    group.addTask {
                        try await client.fetchByTime(key: key, startSec: s, endSec: e)
                    }
                }
                var collected: [MiRawEntry] = []
                for try await chunkRows in group { collected += chunkRows }
                return collected
            }
            out += rows
        }
        return out
    }

    func fetchLatest(keys: [(String, Int)]) async throws -> [MiRawEntry] {
        let params = keys.map { "{\"key\":\"\($0.0)\",\"limit\":\($0.1)}" }
            .joined(separator: ",")
        let res = try await encryptedPost(
            path: "/app/v1/data/get_latest_fitness_data",
            payloadJSON: "{\"params\":[\(params)]}")
        var items: [[String: Any]] = []
        if let array = res["result"] as? [[String: Any]] {
            items = array
        } else if let dict = res["result"] as? [String: Any],
                  let list = dict["data_list"] as? [[String: Any]] {
            items = list
        }
        var out: [MiRawEntry] = []
        for item in items {
            if let nested = item["data_list"] as? [[String: Any]] {
                for sub in nested {
                    guard let value = Self.valueString(sub["value"]) else { continue }
                    out.append(MiRawEntry(
                        key: sub["key"] as? String ?? item["key"] as? String ?? "",
                        time: Self.int64(sub["time"]) ?? 0, value: value,
                        sid: sub["sid"] as? String ?? item["sid"] as? String,
                        zoneOffsetSec: Self.double(sub["zone_offset"])
                            ?? Self.double(item["zone_offset"])))
                }
            } else if let value = Self.valueString(item["value"]) {
                out.append(MiRawEntry(
                    key: item["key"] as? String ?? "",
                    time: Self.int64(item["time"]) ?? 0, value: value,
                    sid: item["sid"] as? String,
                    zoneOffsetSec: Self.double(item["zone_offset"])))
            }
        }
        return out
    }

    func fetchSportRecords(startSec: Int64, endSec: Int64) async throws -> [MiRawSport] {
        var all: [MiRawSport] = []
        var nextKey: String?
        for _ in 0..<10 {
            var payload = "{\"start_time\":\(startSec),\"end_time\":\(endSec),\"limit\":50"
            if let nextKey {
                payload += ",\"next_key\":\"\(Self.jsonEscape(nextKey))\""
            }
            payload += "}"
            let res = try await encryptedPost(
                path: "/app/v1/data/get_sport_records_by_time", payloadJSON: payload)
            let result = res["result"] as? [String: Any]
            let list = result?["sport_records"] as? [[String: Any]] ?? []
            for item in list {
                guard let value = Self.valueString(item["value"]) else { continue }
                all.append(MiRawSport(
                    key: item["key"] as? String ?? "workout",
                    category: item["category"] as? String,
                    time: Self.int64(item["time"]) ?? 0, value: value,
                    sid: item["sid"] as? String,
                    zoneOffsetSec: Self.double(item["zone_offset"])))
            }
            let hasMore = (result?["has_more"] as? NSNumber)?.boolValue ?? false
            let next = result?["next_key"] as? String
            guard hasMore, let next, !next.isEmpty, next != nextKey else { break }
            nextKey = next
        }
        return all
    }

    /// Public wearable model slug only — never touches `detail`
    /// (MAC/SN/token) or user aliases.
    func fetchWearableModel() async throws -> String? {
        let res = try await encryptedPost(
            path: "/app/v1/source/get_source_list",
            payloadJSON: "{\"page_size\":20}")
        let list = (res["result"] as? [String: Any])?["list"] as? [[String: Any]] ?? []
        var best: (model: String, score: Double)?
        for entry in list {
            guard let model = entry["model"] as? String,
                  model.range(of: #"^[a-z][a-z0-9]*\.watch\.[a-z0-9]+$"#,
                              options: .regularExpression) != nil else { continue }
            let status = Self.double(entry["status"]) ?? 0
            let updated = Self.double(entry["update_time"]) ?? 0
            let score = (status == 1 ? 1e12 : 0) + updated
            if best == nil || score > best!.score { best = (model, score) }
        }
        return best.map { Self.marketingName(forModel: $0.model) }
    }

    static func marketingName(forModel model: String) -> String {
        // Series codes from the reference project's deviceModels table.
        let series: [(String, String)] = [
            ("q66", "Xiaomi Smart Band 11"), ("o66", "Xiaomi Smart Band 10"),
            ("n66", "Xiaomi Smart Band 9"), ("m66", "Xiaomi Smart Band 8"),
            ("p67", "Xiaomi Smart Band 10 Pro"),
            ("p65", "Redmi Watch 6"), ("o65", "Redmi Watch 5"),
            ("n65", "Redmi Watch 4"), ("m65", "Redmi Watch 3"),
            ("p62", "Xiaomi Watch S5"), ("o62", "Xiaomi Watch S4"),
            ("n62", "Xiaomi Watch S3")
        ]
        let code = model.split(separator: ".").last.map(String.init) ?? model
        for (prefix, name) in series where code.hasPrefix(prefix) {
            return code.contains("nfc") || code.hasSuffix("gln") ? name + " NFC" : name
        }
        return model
    }

    /// Probe all six regional shards; the one with the freshest data wins.
    /// Registration country ≠ data shard for many accounts, so this matters.
    static func discoverRegion(credentials: MiCredentials) async -> MiRegion {
        let now = Int64(Date().timeIntervalSince1970)
        let results = await withTaskGroup(of: (MiRegion, Int64).self) { group in
            for region in MiRegion.allCases {
                group.addTask {
                    var probe = credentials
                    probe.region = region
                    let client = MiDataClient(credentials: probe, timeout: 5)
                    let rows = (try? await client.fetchLatest(
                        keys: [("sleep", 3), ("heart_rate", 3), ("steps", 3)])) ?? []
                    return (region, rows.map(\.time).max() ?? 0)
                }
            }
            var out: [(MiRegion, Int64)] = []
            for await item in group { out.append(item) }
            return out
        }
        let fresh = results.filter { $0.1 > now - 7 * 86_400 }
        if let best = fresh.max(by: { $0.1 < $1.1 }) { return best.0 }
        return credentials.region
    }

    // MARK: - JSON value helpers

    private static func valueString(_ value: Any?) -> String? {
        if let s = value as? String { return s }
        if let value, JSONSerialization.isValidJSONObject(value),
           let data = try? JSONSerialization.data(withJSONObject: value) {
            return String(data: data, encoding: .utf8)
        }
        return nil
    }

    private static func int64(_ value: Any?) -> Int64? {
        if let n = value as? NSNumber { return n.int64Value }
        if let s = value as? String { return Int64(s) }
        return nil
    }

    private static func double(_ value: Any?) -> Double? {
        if let n = value as? NSNumber { return n.doubleValue }
        if let s = value as? String { return Double(s) }
        return nil
    }

    private static func jsonEscape(_ s: String) -> String {
        s.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "\"", with: "\\\"")
    }
}
