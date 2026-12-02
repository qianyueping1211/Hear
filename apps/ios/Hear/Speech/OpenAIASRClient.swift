import Foundation

/// OpenAI 兼容语音转写客户端（支持自建 vLLM Qwen3-ASR-1.7B、Faster-Whisper、Groq 等 `/v1/audio/transcriptions` 接口）。
/// 自动解析 vLLM `Qwen3-ASR` 返回的 `language <Lang><asr_text>...` 标签并映射为「听见」语种代码。
enum OpenAIASRClient {
    enum ASRError: LocalizedError {
        case notConfigured
        case invalidURL(String)
        case httpError(Int, String)
        case badResponse(String)

        var errorDescription: String? {
            switch self {
            case .notConfigured:
                return "请先填写 Base URL、模型名与 API Key"
            case .invalidURL(let raw):
                return "地址格式无效：\(raw)"
            case .httpError(let code, let body):
                return "服务返回 HTTP \(code)：\(body)"
            case .badResponse(let msg):
                return "识别响应格式异常：\(msg)"
            }
        }
    }

    static let defaultBaseURL = "https://asr.yueping.cc/v1"
    static let defaultModel = "Qwen/Qwen3-ASR-1.7B"

    static func normalizedBaseURL(_ raw: String) throws -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { throw ASRError.notConfigured }
        if !s.contains("://") { s = "https://" + s }
        while s.hasSuffix("/") { s.removeLast() }
        guard let u = URL(string: s), let host = u.host, !host.isEmpty else {
            throw ASRError.invalidURL(raw)
        }
        return s
    }

    /// 测试连通性与鉴权：请求 `GET <baseURL>/models`。
    static func testConnection(baseURL: String, apiKey: String, model: String) async throws -> String {
        let base = try normalizedBaseURL(baseURL)
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: "\(base)/models") else { throw ASRError.invalidURL(baseURL) }

        var req = URLRequest(url: url)
        req.timeoutInterval = 12
        if !key.isEmpty {
            req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            let preview = String(decoding: data.prefix(200), as: UTF8.self)
            throw ASRError.httpError(code, preview)
        }
        let wanted = model.trimmingCharacters(in: .whitespacesAndNewlines)
        if let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
           let list = obj["data"] as? [[String: Any]] {
            let ids = list.compactMap { $0["id"] as? String }
            if !wanted.isEmpty, ids.contains(wanted) {
                return "连接成功，已就绪：\(wanted)"
            }
            if let first = ids.first {
                return "连接成功（服务模型：\(first)）"
            }
        }
        return "连接成功（\(url.host ?? base)）"
    }

    /// 将 16kHz Float32 音频编码为 WAV 并调用 `POST <baseURL>/audio/transcriptions`。
    static func transcribe(
        samples: [Float],
        baseURL: String,
        apiKey: String,
        model: String,
        candidates: [String],
        fallback: String,
        hotwords: String? = nil,
        preview: Bool = false
    ) async throws -> (lang: String, text: String) {
        let base = try normalizedBaseURL(baseURL)
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        let modelName = model.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !modelName.isEmpty else { throw ASRError.notConfigured }
        guard !samples.isEmpty else { return (fallback, "") }
        guard let url = URL(string: "\(base)/audio/transcriptions") else {
            throw ASRError.invalidURL(baseURL)
        }

        let wav = Wav.encode(samples: samples, sampleRate: 16_000)
        let boundary = "HearASR-\(UUID().uuidString)"
        var body = Data()
        func appendField(_ name: String, _ value: String) {
            body.append(Data("--\(boundary)\r\n".utf8))
            body.append(Data("Content-Disposition: form-data; name=\"\(name)\"\r\n\r\n".utf8))
            body.append(Data("\(value)\r\n".utf8))
        }
        appendField("model", modelName)
        if candidates.count == 1 {
            appendField("language", QwenRealtimeASRClient.normalizeQwenLang(candidates[0]))
        }
        if !preview, let hw = hotwords?.trimmingCharacters(in: .whitespacesAndNewlines), !hw.isEmpty {
            appendField("prompt", String(hw.prefix(400)))
        }
        body.append(Data("--\(boundary)\r\n".utf8))
        body.append(Data("Content-Disposition: form-data; name=\"file\"; filename=\"audio.wav\"\r\n".utf8))
        body.append(Data("Content-Type: audio/wav\r\n\r\n".utf8))
        body.append(wav)
        body.append(Data("\r\n--\(boundary)--\r\n".utf8))

        let timeoutSec: Double = preview ? 10 : min(30, max(14, Double(samples.count) / 16_000 * 1.5 + 10))
        var req = URLRequest(url: url)
        req.httpMethod = "POST"
        req.timeoutInterval = timeoutSec
        req.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        if !key.isEmpty {
            req.setValue("Bearer \(key)", forHTTPHeaderField: "Authorization")
        }
        req.httpBody = body

        let (data, resp) = try await URLSession.shared.data(for: req)
        let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(code) else {
            let errText = String(decoding: data.prefix(240), as: UTF8.self)
            throw ASRError.httpError(code, errText)
        }
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawText = obj["text"] as? String else {
            throw ASRError.badResponse(String(decoding: data.prefix(160), as: UTF8.self))
        }
        let (parsedLang, cleanText) = parseQwenOutput(rawText)
        let serverLang = (obj["language"] as? String) ?? parsedLang
        let lang = QwenRealtimeASRClient.resolveLanguage(
            serverLang: serverLang,
            text: cleanText,
            candidates: candidates,
            fallback: fallback
        )
        return (lang, cleanText)
    }

    /// 解析 vLLM Qwen3-ASR 输出的 `language Chinese<asr_text>你好` 格式，提取纯文本与语种代码。
    static func parseQwenOutput(_ raw: String) -> (lang: String?, text: String) {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let range = trimmed.range(of: "<asr_text>") else {
            return (nil, trimmed)
        }
        let prefix = trimmed[..<range.lowerBound].trimmingCharacters(in: .whitespacesAndNewlines)
        let text = trimmed[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        var detected: String?
        if let langRange = prefix.range(of: "language ", options: .caseInsensitive) {
            let name = prefix[langRange.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            detected = mapLanguageName(name)
        }
        return (detected, text)
    }

    private static func mapLanguageName(_ name: String) -> String? {
        switch name {
        case "chinese", "mandarin", "cantonese", "yue", "zh": return "zh"
        case "english", "en": return "en"
        case "arabic", "ar": return "ar"
        case "japanese", "ja": return "ja"
        case "korean", "ko": return "ko"
        case "french", "fr": return "fr"
        case "german", "de": return "de"
        case "spanish", "es": return "es"
        case "russian", "ru": return "ru"
        case "portuguese", "pt": return "pt"
        case "italian", "it": return "it"
        case "thai", "th": return "th"
        case "vietnamese", "vi": return "vi"
        case "indonesian", "id": return "id"
        case "turkish", "tr": return "tr"
        case "none", "": return nil
        default: return String(name.prefix(2))
        }
    }
}
