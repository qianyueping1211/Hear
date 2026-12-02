import Foundation

/// The conversation chooses a route. Engine adapters own the invocation details.
enum SessionSpeechEngine {
    case cloud(CloudClient)
    case qwenRealtime(endpoint: String, apiKey: String, hotwords: String?)
    case openAIASR(baseURL: String, apiKey: String, model: String, hotwords: String?)
    case senseVoice(SenseVoiceRecognizer)

    func recognize(_ samples: [Float], candidates: [String], fallback: String, preview: Bool = false,
                   confirmedSpeech: Bool = false)
        async throws -> (lang: String, text: String, correctionAddress: String?, speakerAddress: String?, observedLanguage: String?) {
        try Task.checkCancellation()
        switch self {
        case .cloud(let client):
            if preview {
                let (lang, text) = try await client.transcribePreview(
                    samples: samples, candidates: candidates, fallback: fallback)
                return (lang, text, nil, nil, lang)
            }
            let result = try await client.transcribe(samples: samples, candidates: candidates, fallback: fallback)
            return (result.lang, result.text, result.correctionAddress, result.speakerAddress, result.lang)
        case .qwenRealtime(let endpoint, let apiKey, let hotwords):
            let result = try await QwenRealtimeASRClient.transcribe(
                samples: samples, endpoint: endpoint, apiKey: apiKey,
                candidates: candidates, fallback: fallback, hotwords: hotwords, preview: preview)
            return (result.lang, result.text, nil, nil, result.lang)
        case .openAIASR(let baseURL, let apiKey, let model, let hotwords):
            let result = try await OpenAIASRClient.transcribe(
                samples: samples, baseURL: baseURL, apiKey: apiKey, model: model,
                candidates: candidates, fallback: fallback, hotwords: hotwords, preview: preview)
            return (result.lang, result.text, nil, nil, result.lang)
        case .senseVoice(let recognizer):
            let result = try await recognizer.recognize(samples, candidates: candidates, fallback: fallback,
                                                        preview: preview, confirmedSpeech: confirmedSpeech)
            return (result.language, result.text, nil, nil, result.observed)
        }
    }
}

enum SessionTextEngine {
    case system(SystemTranslator)
    case cloud(CloudClient)
    case local(LlamaTranslator)

    func translate(text: String, source: Language, target: Language,
                   glossary: String, stage: CloudClient.TranslationStage = .final,
                   onPartial: @escaping @Sendable (String) -> Void) async throws -> String {
        try Task.checkCancellation()
        func prompt() -> String {
            PromptBuilder.build(text: text, from: source, to: target,
                                glossary: PromptBuilder.parseGlossary(glossary))
        }
        switch self {
        case .system(let engine):
            return try await engine.translate(text, from: source, to: target)
        case .cloud(let engine):
            return try await engine.translate(prompt: prompt(), src: source.id, dst: target.id, stage: stage)
        case .local(let engine):
            return try await engine.translate(prompt: prompt(), onUpdate: onPartial)
        }
    }
}
