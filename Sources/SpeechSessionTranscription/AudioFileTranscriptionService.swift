import Foundation
import Speech
import AVFoundation
import WhisperKit

public enum AudioFileTranscriptionError: LocalizedError, Sendable {
    case noRecognizer
    case onDeviceNotSupported
    case emptyTranscript
    case fileTooLarge
    case invalidOpenAIURL
    case invalidServerResponse
    case openAIError(String)
    case responseParsingFailed

    public var errorDescription: String? {
        switch self {
        case .noRecognizer:
            return "Speech recognizer is not available for this language."
        case .onDeviceNotSupported:
            return "On-device speech recognition is not supported for this audio file."
        case .emptyTranscript:
            return "No speech was detected in the selected audio file."
        case .fileTooLarge:
            return "The selected audio file is too large for OpenAI Whisper. Choose a file under 25 MB."
        case .invalidOpenAIURL:
            return "Whisper: invalid API URL."
        case .invalidServerResponse:
            return "Whisper: invalid response."
        case .openAIError(let message):
            return message
        case .responseParsingFailed:
            return "Whisper: could not parse transcription response."
        }
    }
}

/// Successful sections remain available even when another section cannot be recognized.
public struct PartialAudioTranscriptionError: LocalizedError, Sendable {
    public let transcript: String
    public let reason: String
    public var errorDescription: String? { reason }
}

public struct AudioTranscriptionResume: Sendable {
    let checkpointURL: URL
    let fractionProgress: (@Sendable (Int, Int, Double) async -> Void)?
    let progress: @Sendable (Int, Int) async -> Void

    public init(checkpointURL: URL, fractionProgress: (@Sendable (Int, Int, Double) async -> Void)? = nil,
                progress: @escaping @Sendable (Int, Int) async -> Void) {
        self.checkpointURL = checkpointURL
        self.fractionProgress = fractionProgress
        self.progress = progress
    }
}

public enum AudioFileTranscriptionService {
    private struct SectionCheckpoint: Codable {
        let engine: String
        var text: [Int: String] = [:]
        var rangeStart: Double?
        var completedPrefix: [String]?
    }

    /// File-first, on-device-only recognition in short segments. The original file is never modified.
    public static func transcribeWithAppleSpeech(fileURL: URL, locale: Locale = .current,
                                                resume: AudioTranscriptionResume? = nil) async throws -> String {
        try await transcribeSegments(fileURL: fileURL, maximumDuration: 45, resume: resume, engine: "apple:" + locale.identifier) { url in
            try await transcribeAppleSpeechFromFileOnce(fileURL: url, locale: locale, requiresOnDeviceRecognition: true)
        }
    }

    private static func transcribeSegments(
        fileURL: URL, maximumDuration: Double, resume: AudioTranscriptionResume? = nil, engine: String = "",
        operation: (URL) async throws -> String
    ) async throws -> String {
        let asset = AVURLAsset(url: fileURL)
        let duration = try await asset.load(.duration).seconds
        guard duration.isFinite, duration > 0 else { throw AudioFileTranscriptionError.emptyTranscript }
        // Compress even short recordings: uncompressed CAF can exceed request size limits.
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("Transcription-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        return try await transcribeRanges(duration: duration, maximumDuration: maximumDuration, resume: resume, engine: engine) { start, end, _, _ in
            let url = directory.appendingPathComponent(UUID().uuidString + ".m4a")
            defer { try? FileManager.default.removeItem(at: url) }
            guard let exporter = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetAppleM4A) else {
                throw AudioFileTranscriptionError.openAIError("The saved audio could not be prepared for transcription.")
            }
            exporter.timeRange = CMTimeRange(start: CMTime(seconds: start, preferredTimescale: 600),
                                             duration: CMTime(seconds: end - start, preferredTimescale: 600))
            if #available(iOS 18.0, macOS 15.0, *) {
                try await exporter.export(to: url, as: .m4a)
            } else {
                exporter.outputURL = url; exporter.outputFileType = .m4a
                await exporter.export()
                guard exporter.status == .completed else { throw exporter.error ?? AudioFileTranscriptionError.invalidServerResponse }
            }
            return try await operation(url)
        }
    }

    private static func transcribeRanges(
        duration: Double, maximumDuration: Double, resume: AudioTranscriptionResume?, engine: String,
        legacyMaximumDuration: Double? = nil,
        recognize: (Double, Double, Int, Int) async throws -> String
    ) async throws -> String {
        guard duration.isFinite, duration > 0 else { throw AudioFileTranscriptionError.emptyTranscript }
        let stride = maximumDuration - 2 // Preserve words spanning an export boundary.
        let saved = resume.flatMap { try? Data(contentsOf: $0.checkpointURL) }
            .flatMap { try? JSONDecoder().decode(SectionCheckpoint.self, from: $0) }
        var checkpoint = saved.flatMap { $0.engine == engine ? $0 : nil } ?? SectionCheckpoint(engine: engine)
        if let legacyMaximumDuration, checkpoint.rangeStart == nil {
            // Earlier WhisperKit builds wrote two-minute sections. Keep their completed
            // prefix and use shorter sections from the first unfinished audio onward.
            let oldStride = legacyMaximumDuration - 2
            let oldCount = max(1, Int(ceil((duration - 2) / oldStride)))
            var prefix: [String] = []
            for index in 0..<oldCount {
                guard let text = checkpoint.text[index] else { break }
                prefix.append(text)
            }
            let rangeStart = prefix.count == oldCount ? duration : Double(prefix.count) * oldStride
            checkpoint = SectionCheckpoint(engine: engine, rangeStart: rangeStart, completedPrefix: prefix)
        }
        let offset = checkpoint.rangeStart ?? 0
        let completedPrefix = checkpoint.completedPrefix ?? []
        let count = offset >= duration ? 0 : max(1, Int(ceil((duration - offset - 2) / stride)))
        var segments = completedPrefix.filter { !$0.isEmpty }
        var failures: [String] = []
        do {
            for index in 0..<count {
                try Task.checkCancellation()
                let start = offset + Double(index) * stride
                let end = min(start + maximumDuration, duration)
                if let text = checkpoint.text[index] {
                    if !text.isEmpty { segments.append(text) }
                    continue
                }
                let part = completedPrefix.count + index + 1
                let total = completedPrefix.count + count
                await resume?.progress(part, total)
                // Retry only this section; do not repeat sections already recognized.
                var lastError: Error?
                for attempt in 0..<2 {
                    do {
                        try Task.checkCancellation()
                        let text = try await recognize(start, end, part, total)
                        guard !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                            throw AudioFileTranscriptionError.emptyTranscript
                        }
                        let section = "--- Audio \(Int(start))–\(Int(end)) seconds ---\n\(text)"
                        segments.append(section)
                        checkpoint.text[index] = section
                        lastError = nil
                        break
                    } catch {
                        if error is CancellationError || Task.isCancelled { throw CancellationError() }
                        if resume != nil, case AudioFileTranscriptionError.emptyTranscript = error {
                            checkpoint.text[index] = ""
                            lastError = nil
                            break
                        }
                        lastError = error
                        if attempt == 0 { try await Task.sleep(nanoseconds: 300_000_000) }
                    }
                }
                if let lastError {
                    if resume != nil { throw lastError }
                    failures.append("\(Int(start))–\(Int(end)) seconds: \(lastError.localizedDescription)")
                } else if let resume {
                    #if os(iOS)
                    let protection: Data.WritingOptions = .completeFileProtectionUntilFirstUserAuthentication
                    #else
                    let protection: Data.WritingOptions = []
                    #endif
                    try JSONEncoder().encode(checkpoint).write(to: resume.checkpointURL, options: [.atomic, protection])
                }
            }
        } catch is CancellationError where resume != nil {
            throw CancellationError()
        } catch {
            throw PartialAudioTranscriptionError(transcript: segments.joined(separator: "\n\n"),
                                                 reason: error.localizedDescription)
        }
        let transcript = segments.joined(separator: "\n\n")
        if !failures.isEmpty {
            throw PartialAudioTranscriptionError(transcript: transcript,
                reason: "Some audio sections could not be transcribed after retrying: " + failures.joined(separator: "; "))
        }
        guard !transcript.isEmpty else { throw AudioFileTranscriptionError.emptyTranscript }
        return transcript
    }

    private static func transcribeAppleSpeechFromFileOnce(
        fileURL: URL,
        locale: Locale,
        requiresOnDeviceRecognition: Bool
    ) async throws -> String {
        guard let recognizer = SFSpeechRecognizer(locale: locale) else {
            throw AudioFileTranscriptionError.noRecognizer
        }
        if requiresOnDeviceRecognition {
            guard recognizer.supportsOnDeviceRecognition else {
                throw AudioFileTranscriptionError.onDeviceNotSupported
            }
        }

        let request = SFSpeechURLRecognitionRequest(url: fileURL)
        request.requiresOnDeviceRecognition = requiresOnDeviceRecognition
        request.shouldReportPartialResults = false

        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<String, Error>) in
            var didResume = false
            var task: SFSpeechRecognitionTask?

            func resumeOnce(_ result: Result<String, Error>) {
                guard !didResume else { return }
                didResume = true
                task?.cancel()
                continuation.resume(with: result)
            }

            task = recognizer.recognitionTask(with: request) { result, error in
                if let error {
                    resumeOnce(.failure(error))
                    return
                }

                guard let result else { return }
                guard result.isFinal else { return }

                let text = result.bestTranscription.textWithPauses
                    .trimmingCharacters(in: .whitespacesAndNewlines)
                if text.isEmpty {
                    resumeOnce(.failure(AudioFileTranscriptionError.emptyTranscript))
                } else {
                    resumeOnce(.success(text))
                }
            }
        }
    }

    public static func transcribeWithOpenAIWhisper(
        fileURL: URL,
        apiKey: String
    ) async throws -> String {
        try await transcribeWithOpenAIWhisper(fileURL: fileURL, credentials: .openAI(apiKey: apiKey))
    }

    public static func transcribeWithOpenAIWhisper(
        fileURL: URL,
        credentials: OpenAIWhisperHTTPCredentials,
        resume: AudioTranscriptionResume? = nil
    ) async throws -> String {
        try await transcribeSegments(fileURL: fileURL, maximumDuration: 300, resume: resume, engine: "openai-whisper") { url in
            try await transcribeOpenAIFileOnce(fileURL: url, credentials: credentials)
        }
    }

    private static func transcribeOpenAIFileOnce(fileURL: URL, credentials: OpenAIWhisperHTTPCredentials) async throws -> String {
        let fileSize = try fileURL.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        guard fileSize < 25 * 1024 * 1024 else {
            throw AudioFileTranscriptionError.fileTooLarge
        }
        let audio = try Data(contentsOf: fileURL)

        let boundary = "Boundary-\(UUID().uuidString)"
        var body = Data()
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append(
            "Content-Disposition: form-data; name=\"file\"; filename=\"\(fileURL.lastPathComponent)\"\r\n"
                .data(using: .utf8)!
        )
        body.append("Content-Type: \(contentType(for: fileURL))\r\n\r\n".data(using: .utf8)!)
        body.append(audio)
        body.append("\r\n".data(using: .utf8)!)
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"model\"\r\n\r\n".data(using: .utf8)!)
        body.append("whisper-1\r\n".data(using: .utf8)!)
        body.append("--\(boundary)\r\n".data(using: .utf8)!)
        body.append("Content-Disposition: form-data; name=\"response_format\"\r\n\r\n".data(using: .utf8)!)
        body.append("json\r\n".data(using: .utf8)!)
        body.append("--\(boundary)--\r\n".data(using: .utf8)!)

        let auth = try await credentials.makeAuthorizationHeader()
        var request = URLRequest(url: credentials.endpointURL)
        request.httpMethod = "POST"
        request.setValue(auth, forHTTPHeaderField: "Authorization")
        request.setValue("multipart/form-data; boundary=\(boundary)", forHTTPHeaderField: "Content-Type")
        request.httpBody = body
        request.timeoutInterval = 120

        let config = URLSessionConfiguration.default
        config.timeoutIntervalForRequest = 90
        config.timeoutIntervalForResource = 120
        let (data, response) = try await URLSession(configuration: config).data(for: request)

        guard let http = response as? HTTPURLResponse else {
            throw AudioFileTranscriptionError.invalidServerResponse
        }
        guard (200 ... 299).contains(http.statusCode) else {
            let message = parseOpenAIError(data: data) ?? "Whisper HTTP \(http.statusCode)"
            throw AudioFileTranscriptionError.openAIError(message)
        }
        guard let decoded = try? JSONDecoder().decode(WhisperPlainJSONResponse.self, from: data) else {
            throw AudioFileTranscriptionError.responseParsingFailed
        }
        let text = decoded.text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            throw AudioFileTranscriptionError.emptyTranscript
        }
        return text
    }

    public static func transcribeWithWhisperKit(
        fileURL: URL,
        modelName: String,
        resume: AudioTranscriptionResume? = nil,
        backgroundCompatible: Bool = false
    ) async throws -> String {
        if let resume {
            let file = try AVAudioFile(forReading: fileURL)
            let duration = Double(file.length) / file.fileFormat.sampleRate
            var preparedModel: WhisperKit?
            return try await transcribeRanges(duration: duration, maximumDuration: 30, resume: resume, engine: "whisper:" + modelName,
                                              legacyMaximumDuration: 120) { start, end, part, total in
                let whisperKit: WhisperKit
                if let preparedModel { whisperKit = preparedModel }
                else {
                    whisperKit = try await SharedWhisperKitModel.shared.load(modelName, backgroundCompatible: backgroundCompatible)
                    preparedModel = whisperKit
                }
                try Task.checkCancellation()
                let samples = try AudioProcessor.loadAudioAsFloatArray(fromPath: fileURL.path, startTime: start, endTime: end)
                return try await SharedWhisperKitModel.shared.useDecoder {
                    #if os(iOS)
                    let observer = resume.fractionProgress.map { report in
                        whisperKit.progress.observe(\.fractionCompleted, options: [.new]) { _, change in
                            guard let fraction = change.newValue, fraction > 0 else { return }
                            Task { await report(part, total, fraction) }
                        }
                    }
                    defer { observer?.invalidate() }
                    #endif
                    let results: [TranscriptionResult] = try await whisperKit.transcribe(audioArray: samples)
                    return try whisperText(results)
                }
            }
        }
        let whisperKit = try await SharedWhisperKitModel.shared.load(modelName, backgroundCompatible: backgroundCompatible)
        return try await SharedWhisperKitModel.shared.useDecoder {
            let results: [TranscriptionResult] = try await whisperKit.transcribe(audioPath: fileURL.path)
            return try whisperText(results)
        }
    }

    private static func whisperText(_ results: [TranscriptionResult]) throws -> String {
        let text = results
            .map { $0.textWithPauses }
            .joined(separator: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        guard !text.isEmpty else {
            throw AudioFileTranscriptionError.emptyTranscript
        }
        return text
    }

    private struct WhisperPlainJSONResponse: Decodable {
        let text: String
    }

    private static func parseOpenAIError(data: Data) -> String? {
        struct Body: Decodable {
            struct Err: Decodable { let message: String? }
            let error: Err?
        }
        guard let body = try? JSONDecoder().decode(Body.self, from: data) else { return nil }
        return body.error?.message
    }

    private static func contentType(for fileURL: URL) -> String {
        switch fileURL.pathExtension.lowercased() {
        case "aac":
            return "audio/aac"
        case "aiff", "aif":
            return "audio/aiff"
        case "caf":
            return "audio/x-caf"
        case "m4a", "mp4":
            return "audio/mp4"
        case "mp3":
            return "audio/mpeg"
        case "wav":
            return "audio/wav"
        default:
            return "application/octet-stream"
        }
    }
}

// Insert only whitespace, retaining the recognizer's spelling and punctuation.
extension SFTranscription {
    var textWithPauses: String {
        let text = NSMutableString(string: formattedString)
        let words = segments
        for (previous, next) in zip(words, words.dropFirst()).reversed() {
            guard next.timestamp - previous.timestamp - previous.duration >= 1.5 else { continue }
            let offset = next.substringRange.location
            guard offset > 0, offset < text.length else { continue }
            text.insert("\n\n", at: offset)
        }
        return text as String
    }
}

extension TranscriptionResult {
    var textWithPauses: String {
        var result = text
        var cursor = result.startIndex
        var previousEnd: Float?
        for segment in segments {
            let phrase = segment.text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !phrase.isEmpty,
                  let range = result.range(of: phrase, range: cursor..<result.endIndex) else { continue }
            let end = result.distance(from: result.startIndex, to: range.upperBound)
            if let previousEnd, segment.start - previousEnd >= 1.5 {
                result.insert(contentsOf: "\n\n", at: range.lowerBound)
                cursor = result.index(result.startIndex, offsetBy: end + 2)
            } else {
                cursor = range.upperBound
            }
            previousEnd = segment.end
        }
        return result
    }
}
