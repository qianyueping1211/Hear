import Foundation

/// 直连阿里云百炼 / MaaS `qwen3-asr-flash-realtime` 实时语音识别 WebSocket 客户端。
/// 采用 OpenAI Realtime 兼容协议（`turn_detection: null` 手动提交模式），
/// 直接接入「听见」的端侧断句与 4 大翻译模式，无需自建中转服务器。
enum QwenRealtimeASRClient {
    enum ASRError: LocalizedError {
        case notConfigured
        case invalidURL(String)
        case serverError(String)
        case timeout
        case emptyResult

        var errorDescription: String? {
            switch self {
            case .notConfigured:
                return "请先配置 Qwen3-ASR 地址与 API Key"
            case .invalidURL(let raw):
                return "Qwen3-ASR 地址格式无效：\(raw)"
            case .serverError(let msg):
                return "Qwen3-ASR 服务报错：\(msg)"
            case .timeout:
                return "Qwen3-ASR 识别超时"
            case .emptyResult:
                return "Qwen3-ASR 未返回识别结果"
            }
        }
    }

    static let defaultModel = "qwen3-asr-flash-realtime"
    static let standardDashScopeEndpoint = "wss://dashscope.aliyuncs.com/api-ws/v1/realtime?model=qwen3-asr-flash-realtime"

    /// 规范化用户填写的地址：支持粘贴完整 `wss://...` 或省略 `?model=`，自动把 `https://` 转为 `wss://`。
    static func normalizedURL(_ rawEndpoint: String) throws -> URL {
        var s = rawEndpoint.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { throw ASRError.notConfigured }
        if s.lowercased().hasPrefix("https://") {
            s = "wss://" + s.dropFirst("https://".count)
        } else if s.lowercased().hasPrefix("http://") {
            s = "ws://" + s.dropFirst("http://".count)
        } else if !s.contains("://") {
            s = "wss://" + s
        }
        guard var comps = URLComponents(string: s),
              let scheme = comps.scheme?.lowercased(),
              (scheme == "wss" || scheme == "ws"),
              let host = comps.host, !host.isEmpty else {
            throw ASRError.invalidURL(rawEndpoint)
        }
        if comps.path.isEmpty || comps.path == "/" {
            comps.path = "/api-ws/v1/realtime"
        }
        var items = comps.queryItems ?? []
        if !items.contains(where: { $0.name == "model" }) {
            items.append(URLQueryItem(name: "model", value: defaultModel))
            comps.queryItems = items
        }
        guard let url = comps.url else { throw ASRError.invalidURL(rawEndpoint) }
        return url
    }

    /// 测试连通性与鉴权：建连并发送 `session.update`，收到 `session.created` / `session.updated` 即视为成功。
    static func testConnection(endpoint: String, apiKey: String) async throws -> String {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw ASRError.notConfigured }
        let url = try normalizedURL(endpoint)

        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = 10
        config.timeoutIntervalForResource = 12
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: url)
        request.timeoutInterval = 10
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("realtime=v1", forHTTPHeaderField: "OpenAI-Beta")

        let task = session.webSocketTask(with: request)
        task.resume()
        defer { task.cancel(with: .normalClosure, reason: nil) }

        let sessionUpdate = makeSessionUpdateJSON(language: nil, hotwords: nil)
        try await task.send(.string(sessionUpdate))

        let deadline = ContinuousClock.now.advanced(by: .seconds(10))
        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            let msg = try await receiveWithTimeout(task: task, seconds: 8)
            guard let json = parseJSON(msg),
                  let type = json["type"] as? String else { continue }
            if type == "error" {
                let errMsg = extractErrorMessage(from: json)
                throw ASRError.serverError(errMsg)
            }
            if type == "session.updated" || type == "session.created" {
                return "连接成功（\(url.host ?? "Qwen3-ASR")）"
            }
        }
        throw ASRError.timeout
    }

    /// 将 16kHz Float32 音频发送到 `qwen3-asr-flash-realtime` 并返回 `(lang, text)`。
    static func transcribe(
        samples: [Float],
        endpoint: String,
        apiKey: String,
        candidates: [String],
        fallback: String,
        hotwords: String? = nil,
        preview: Bool = false
    ) async throws -> (lang: String, text: String) {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !key.isEmpty else { throw ASRError.notConfigured }
        guard !samples.isEmpty else { return (fallback, "") }
        let url = try normalizedURL(endpoint)

        let timeoutSec: Double = preview ? 10 : min(30, max(14, Double(samples.count) / 16_000 * 1.5 + 10))
        let config = URLSessionConfiguration.ephemeral
        config.timeoutIntervalForRequest = timeoutSec
        config.timeoutIntervalForResource = timeoutSec + 5
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        var request = URLRequest(url: url)
        request.timeoutInterval = timeoutSec
        request.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        request.setValue("realtime=v1", forHTTPHeaderField: "OpenAI-Beta")

        let task = session.webSocketTask(with: request)
        task.resume()
        defer { task.cancel(with: .normalClosure, reason: nil) }

        // 单语种锁定时传具体语种；多语种/自动模式留空让模型自动判语种
        let forcedLang: String? = (candidates.count == 1) ? normalizeQwenLang(candidates[0]) : nil
        let sessionUpdate = makeSessionUpdateJSON(language: forcedLang, hotwords: preview ? nil : hotwords)
        try await task.send(.string(sessionUpdate))

        // 将 Float32 16kHz 转为 16-bit signed LE PCM 并分块发送
        let pcm = floatToPCM16(samples)
        let chunkSize = 16_000 // 0.5 秒/帧（8000 samples × 2 bytes）
        var offset = 0
        while offset < pcm.count {
            try Task.checkCancellation()
            let end = min(offset + chunkSize, pcm.count)
            let chunk = pcm.subdata(in: offset..<end)
            let payload: [String: Any] = [
                "event_id": "evt_\(UUID().uuidString.prefix(12))",
                "type": "input_audio_buffer.append",
                "audio": chunk.base64EncodedString(),
            ]
            try await task.send(.string(encodeJSON(payload)))
            offset = end
        }

        // 手动提交音频缓冲，请求最终转写
        let commitPayload: [String: Any] = [
            "event_id": "evt_\(UUID().uuidString.prefix(12))",
            "type": "input_audio_buffer.commit",
        ]
        try await task.send(.string(encodeJSON(commitPayload)))

        // 接收转写结果直到 completed 或 error
        let deadline = ContinuousClock.now.advanced(by: .seconds(timeoutSec))
        var latestPartial = ""
        var serverLang: String?

        while ContinuousClock.now < deadline {
            try Task.checkCancellation()
            let remaining = max(1.0, durationSeconds(deadline - ContinuousClock.now))
            let msg: URLSessionWebSocketTask.Message
            do {
                msg = try await receiveWithTimeout(task: task, seconds: remaining)
            } catch {
                if !latestPartial.isEmpty {
                    let lang = resolveLanguage(serverLang: serverLang, text: latestPartial,
                                               candidates: candidates, fallback: fallback)
                    return (lang, latestPartial)
                }
                throw error
            }
            guard let json = parseJSON(msg),
                  let type = json["type"] as? String else { continue }

            if let l = json["language"] as? String, !l.isEmpty {
                serverLang = l
            }

            switch type {
            case "conversation.item.input_audio_transcription.completed", "transcript.completed":
                let transcript = ((json["transcript"] as? String) ?? (json["text"] as? String) ?? latestPartial)
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                let lang = resolveLanguage(serverLang: serverLang, text: transcript,
                                           candidates: candidates, fallback: fallback)
                return (lang, transcript)

            case "conversation.item.input_audio_transcription.text":
                let confirmed = (json["text"] as? String) ?? ""
                let stash = (json["stash"] as? String) ?? ""
                let combined = (confirmed + stash).trimmingCharacters(in: .whitespacesAndNewlines)
                if !combined.isEmpty {
                    latestPartial = combined
                } else if let tr = json["transcript"] as? String, !tr.isEmpty {
                    latestPartial = tr.trimmingCharacters(in: .whitespacesAndNewlines)
                }

            case "conversation.item.input_audio_transcription.failed", "error":
                let errMsg = extractErrorMessage(from: json)
                throw ASRError.serverError(errMsg)

            default:
                continue
            }
        }

        if !latestPartial.isEmpty {
            let lang = resolveLanguage(serverLang: serverLang, text: latestPartial,
                                       candidates: candidates, fallback: fallback)
            return (lang, latestPartial)
        }
        throw ASRError.timeout
    }

    // MARK: - Helpers

    private static func makeSessionUpdateJSON(language: String?, hotwords: String?) -> String {
        var transcription: [String: Any] = [:]
        if let language, !language.isEmpty {
            transcription["language"] = language
        }
        if let hotwords {
            let trimmed = hotwords.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                transcription["corpus"] = ["text": String(trimmed.prefix(1000))]
            }
        }
        let session: [String: Any] = [
            "modalities": ["text"],
            "input_audio_format": "pcm",
            "sample_rate": 16000,
            "turn_detection": NSNull(),
            "input_audio_transcription": transcription,
        ]
        let payload: [String: Any] = [
            "event_id": "evt_\(UUID().uuidString.prefix(12))",
            "type": "session.update",
            "session": session,
        ]
        return encodeJSON(payload)
    }

    private static func encodeJSON(_ obj: [String: Any]) -> String {
        guard let data = try? JSONSerialization.data(withJSONObject: obj),
              let str = String(data: data, encoding: .utf8) else { return "{}" }
        return str
    }

    private static func parseJSON(_ msg: URLSessionWebSocketTask.Message) -> [String: Any]? {
        let data: Data
        switch msg {
        case .string(let s): data = Data(s.utf8)
        case .data(let d): data = d
        @unknown default: return nil
        }
        return (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
    }

    private static func extractErrorMessage(from json: [String: Any]) -> String {
        if let err = json["error"] as? [String: Any] {
            if let m = err["message"] as? String, !m.isEmpty { return m }
            if let c = err["code"] as? String, !c.isEmpty { return c }
        }
        if let m = json["message"] as? String, !m.isEmpty { return m }
        return "未知错误"
    }

    private static func floatToPCM16(_ samples: [Float]) -> Data {
        var data = Data(capacity: samples.count * 2)
        for s in samples {
            let clamped = max(-1.0, min(1.0, s))
            var int16 = Int16(clamped * 32767.0).littleEndian
            withUnsafeBytes(of: &int16) { data.append(contentsOf: $0) }
        }
        return data
    }

    private static func normalizeQwenLang(_ code: String) -> String {
        let low = code.lowercased()
        if low.hasPrefix("zh") { return "zh" }
        if low.hasPrefix("ar") { return "ar" }
        if low.hasPrefix("en") { return "en" }
        if low.hasPrefix("ja") { return "ja" }
        if low.hasPrefix("ko") { return "ko" }
        return String(low.prefix(2))
    }

    private static func resolveLanguage(serverLang: String?, text: String,
                                        candidates: [String], fallback: String) -> String {
        if candidates.count == 1 { return candidates[0] }
        if let s = serverLang, !s.isEmpty {
            let norm = normalizeQwenLang(s)
            if candidates.isEmpty || candidates.contains(norm) { return norm }
            if norm == "ar", let arCand = candidates.first(where: { $0.hasPrefix("ar") }) { return arCand }
        }
        var arCount = 0, hanCount = 0, kanaCount = 0, hangulCount = 0, cyrillicCount = 0, latinCount = 0
        for scalar in text.unicodeScalars {
            let v = scalar.value
            if (0x0600...0x06FF).contains(v) || (0x0750...0x077F).contains(v) || (0x08A0...0x08FF).contains(v) {
                arCount += 1
            } else if (0x3040...0x30FF).contains(v) {
                kanaCount += 1
            } else if (0xAC00...0xD7AF).contains(v) {
                hangulCount += 1
            } else if (0x4E00...0x9FFF).contains(v) {
                hanCount += 1
            } else if (0x0400...0x04FF).contains(v) {
                cyrillicCount += 1
            } else if (0x0041...0x005A).contains(v) || (0x0061...0x007A).contains(v) {
                latinCount += 1
            }
        }
        if arCount > 0 && arCount >= latinCount / 2 {
            return candidates.first(where: { $0.hasPrefix("ar") }) ?? "ar"
        }
        if kanaCount > 0 { return "ja" }
        if hangulCount > 0 { return "ko" }
        if hanCount > 0 && hanCount >= latinCount / 2 { return "zh" }
        if cyrillicCount > 0 { return "ru" }
        if latinCount > 0 { return "en" }
        return fallback
    }

    private static func durationSeconds(_ d: Duration) -> Double {
        let c = d.components
        return Double(c.seconds) + Double(c.attoseconds) / 1e18
    }

    private static func receiveWithTimeout(
        task: URLSessionWebSocketTask,
        seconds: Double
    ) async throws -> URLSessionWebSocketTask.Message {
        try await withThrowingTaskGroup(of: URLSessionWebSocketTask.Message.self) { group in
            group.addTask { try await task.receive() }
            group.addTask {
                try await Task.sleep(for: .seconds(seconds))
                throw ASRError.timeout
            }
            guard let first = try await group.next() else { throw ASRError.timeout }
            group.cancelAll()
            return first
        }
    }
}
