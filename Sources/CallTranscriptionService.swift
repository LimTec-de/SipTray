import AVFoundation
import Foundation
import Speech

enum AppleRecordingTranscription {
    // Keep each legacy Speech request below its documented one-minute limit.
    static func transcribe(
        _ url: URL,
        recognize: (URL) async throws -> [CallTranscriptionService.TranscriptSegment]
    ) async throws -> [CallTranscriptionService.TranscriptSegment] {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = try AVAudioFile(forReading: url, commonFormat: .pcmFormatFloat32, interleaved: false)
        let format = file.processingFormat
        let capacity = AVAudioFrameCount(format.sampleRate * 50)
        guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: capacity),
              let scratch = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 8192) else {
            throw CallTranscriptionService.RecognitionFailure.unreadableRecording
        }
        var result: [CallTranscriptionService.TranscriptSegment] = []
        while file.framePosition < file.length {
            try Task.checkCancellation()
            let offset = Double(file.framePosition) / format.sampleRate
            buffer.frameLength = 0
            while buffer.frameLength < capacity && file.framePosition < file.length {
                try file.read(into: scratch, frameCount: min(scratch.frameCapacity, capacity - buffer.frameLength))
                guard scratch.frameLength > 0 else {
                    throw CallTranscriptionService.RecognitionFailure.unreadableRecording
                }
                for channel in 0..<Int(format.channelCount) {
                    buffer.floatChannelData![channel].advanced(by: Int(buffer.frameLength))
                        .update(from: scratch.floatChannelData![channel], count: Int(scratch.frameLength))
                }
                buffer.frameLength += scratch.frameLength
            }
            // Digital silence needs no recognition; preserve the original timeline.
            if let channels = buffer.floatChannelData,
               (0..<Int(format.channelCount)).allSatisfy({ channel in
                   (0..<Int(buffer.frameLength)).allSatisfy { channels[channel][$0] == 0 }
               }) { continue }
            let chunk = directory.appendingPathComponent("chunk.wav")
            do {
                let output = try AVAudioFile(forWriting: chunk, settings: format.settings)
                try output.write(from: buffer)
            }
            let segments = try await recognize(chunk)
            result += segments.map {
                .init(speaker: $0.speaker, timestamp: offset + $0.timestamp, duration: $0.duration, text: $0.text)
            }
            try FileManager.default.removeItem(at: chunk)
        }
        return result
    }
}

final class CallTranscriptionService: @unchecked Sendable {
    enum RecognitionFailure: LocalizedError {
        case disabled, unreadableRecording, notAuthorized, unavailable, onDeviceUnavailable, timedOut
        case recognition(domain: String, code: Int)

        var errorDescription: String? {
            switch self {
            case .disabled: return "Transkription ist deaktiviert."
            case .unreadableRecording: return "Die Audiospur fehlt oder ist nicht lesbar."
            case .notAuthorized: return "Spracherkennung ist nicht freigegeben. Bitte Berechtigungen in den Einstellungen prüfen."
            case .unavailable: return "Die deutsche Apple-Spracherkennung ist derzeit nicht verfügbar."
            case .onDeviceUnavailable: return "Lokale deutsche Spracherkennung ist auf diesem Mac nicht verfügbar. Es wird kein Audio an Apple gesendet."
            case .timedOut: return "Die lokale Spracherkennung hat nach 180 Sekunden kein endgültiges Ergebnis geliefert."
            case let .recognition(domain, code):
                return "Spracherkennung abgebrochen (\(domain), Code \(code))."
            }
        }
    }

    enum TranscriptSpeaker: String {
        case local
        case remote

        var title: String {
            switch self {
            case .local:
                return "Du"
            case .remote:
                return "Gegenseite"
            }
        }
    }

    struct TranscriptSegment {
        let speaker: TranscriptSpeaker
        let timestamp: TimeInterval
        let duration: TimeInterval
        let text: String
    }

    private let directoryURL: URL
    private var activeRecognizers: [String: SFSpeechRecognizer] = [:]
    private var activeTasks: [String: SFSpeechRecognitionTask] = [:]
    private var timeoutWorkItems: [String: DispatchWorkItem] = [:]

    var authorizationStatus: SFSpeechRecognizerAuthorizationStatus {
        SFSpeechRecognizer.authorizationStatus()
    }

    init() {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        let directory = appSupport.appendingPathComponent("SipTray", isDirectory: true)
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        directoryURL = directory.appendingPathComponent("Transcripts", isDirectory: true)
        try? FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
        cleanupStaleArtifacts(olderThanDays: 7)
    }

    func recordingURL(for callID: UUID) -> URL {
        directoryURL.appendingPathComponent("\(callID.uuidString).wav")
    }

    var recordingsDirectoryURL: URL {
        directoryURL
    }

    func recordingURL(for callID: UUID, speaker: TranscriptSpeaker) -> URL {
        directoryURL.appendingPathComponent("\(callID.uuidString)-\(speaker.rawValue).wav")
    }

    func prepareRecordingFile(_ fileURL: URL) -> URL? {
        waitForRecordingToStabilize(fileURL)
        let preparedURL = preparedRecordingURL(for: fileURL)
        for _ in 0..<8 {
            if createPlayableRecordingCopy(from: fileURL, to: preparedURL), isPlayableRecording(preparedURL) {
                return preparedURL
            }
            Thread.sleep(forTimeInterval: 0.35)
        }
        return isPlayableRecording(preparedURL) ? preparedURL : nil
    }

    func audioOnsetOffset(for fileURL: URL) -> TimeInterval {
        guard let audioFile = try? AVAudioFile(forReading: fileURL) else { return 0 }
        let format = audioFile.processingFormat
        let frameCapacity: AVAudioFrameCount = 2048
        let threshold: Float = 0.015
        var scannedFrames: AVAudioFramePosition = 0

        while true {
            guard let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frameCapacity) else { break }
            do {
                try audioFile.read(into: buffer)
            } catch {
                break
            }

            let frameLength = Int(buffer.frameLength)
            if frameLength == 0 {
                break
            }

            if let offset = firstFrameAboveThreshold(in: buffer, threshold: threshold) {
                return Double(scannedFrames + AVAudioFramePosition(offset)) / format.sampleRate
            }

            scannedFrames += AVAudioFramePosition(frameLength)
        }

        return 0
    }

    func stopIfNeeded(for callID: UUID, enabled: Bool, completion: @escaping (String?) -> Void) {
        _ = callID
        _ = enabled
        completion(nil)
    }

    func transcribeIfNeeded(fileURL: URL, enabled: Bool, completion: @escaping (String?) -> Void) {
        transcribeSegmentsIfNeeded(fileURL: fileURL, speaker: .remote, enabled: enabled) { result in
            let text = (try? result.get())?
                .map(\.text)
                .joined(separator: " ")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            completion(text?.isEmpty == false ? text : nil)
        }
    }

    func transcribeSegmentsIfNeeded(
        fileURL: URL,
        speaker: TranscriptSpeaker,
        enabled: Bool,
        completion: @escaping (Result<[TranscriptSegment], RecognitionFailure>) -> Void
    ) {
        guard enabled else {
            completion(.failure(.disabled))
            return
        }

        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            completion(.failure(.unreadableRecording))
            return
        }

        guard isPlayableRecording(fileURL) else {
            completion(.failure(.unreadableRecording))
            return
        }

        let proceed: () -> Void = {
            let taskKey = fileURL.path
            guard let recognizer = SFSpeechRecognizer(locale: Locale(identifier: "de_DE")), recognizer.isAvailable else {
                completion(.failure(.unavailable))
                return
            }
            guard recognizer.supportsOnDeviceRecognition else {
                completion(.failure(.onDeviceUnavailable))
                return
            }

            let request = Self.recognitionRequest(for: fileURL)
            self.activeRecognizers[taskKey] = recognizer

            var didComplete = false
            self.timeoutWorkItems[taskKey]?.cancel()
            let timeoutWorkItem = DispatchWorkItem { [weak self] in
                guard let self else { return }
                guard !didComplete else { return }
                didComplete = true
                self.activeTasks[taskKey]?.cancel()
                self.activeTasks.removeValue(forKey: taskKey)
                self.activeRecognizers.removeValue(forKey: taskKey)
                self.timeoutWorkItems.removeValue(forKey: taskKey)
                completion(.failure(.timedOut))
            }
            self.timeoutWorkItems[taskKey] = timeoutWorkItem
            DispatchQueue.main.asyncAfter(deadline: .now() + 180, execute: timeoutWorkItem)

            let task = recognizer.recognitionTask(with: request) { [weak self] result, error in
                DispatchQueue.main.async {
                    guard let self else { return }
                    guard !didComplete else { return }

                    if let result, result.isFinal {
                        didComplete = true
                        self.timeoutWorkItems[taskKey]?.cancel()
                        self.timeoutWorkItems.removeValue(forKey: taskKey)
                        self.activeTasks.removeValue(forKey: taskKey)
                        self.activeRecognizers.removeValue(forKey: taskKey)
                        let finalSegments = Self.convertSegments(result.bestTranscription.segments, speaker: speaker)
                        completion(.success(finalSegments))
                        return
                    }

                    if let error = error as NSError? {
                        didComplete = true
                        self.timeoutWorkItems[taskKey]?.cancel()
                        self.timeoutWorkItems.removeValue(forKey: taskKey)
                        self.activeTasks.removeValue(forKey: taskKey)
                        self.activeRecognizers.removeValue(forKey: taskKey)
                        // Preserve diagnostic codes, not userInfo or file paths from system errors.
                        completion(Self.recognitionErrorResult(error))
                    }
                }
            }
            self.activeTasks[taskKey]?.cancel()
            self.activeTasks[taskKey] = task
        }

        // Consent is requested by the shared assistant before transcription starts.
        guard authorizationStatus == .authorized else {
            completion(.failure(.notAuthorized))
            return
        }
        proceed()
    }

    static func recognitionRequest(for fileURL: URL) -> SFSpeechURLRecognitionRequest {
        let request = SFSpeechURLRecognitionRequest(url: fileURL)
        request.requiresOnDeviceRecognition = true
        request.shouldReportPartialResults = false
        return request
    }

    static func recognitionErrorResult(_ error: NSError) -> Result<[TranscriptSegment], RecognitionFailure> {
        // Apple reports an empty recognition via an error, including for background noise.
        if error.domain == "kAFAssistantErrorDomain", error.code == 1110 {
            return .success([])
        }
        return .failure(.recognition(domain: error.domain, code: error.code))
    }

    func mergeTranscript(local: String?, remote: String?) -> String? {
        let localText = local?.trimmingCharacters(in: .whitespacesAndNewlines)
        let remoteText = remote?.trimmingCharacters(in: .whitespacesAndNewlines)
        if let remoteText, !remoteText.isEmpty {
            return remoteText
        }
        return localText?.isEmpty == false ? localText : nil
    }

    static func mergeSegments(local: [TranscriptSegment], remote: [TranscriptSegment]) -> String? {
        let segments = (local + remote).filter {
            !$0.text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
        }.enumerated().sorted {
            if $0.element.timestamp == $1.element.timestamp { return $0.offset < $1.offset }
            return $0.element.timestamp < $1.element.timestamp
        }.map(\.element)
        guard !segments.isEmpty else { return nil }
        var lines: [String] = []
        var speaker: TranscriptSpeaker?
        for segment in segments {
            if speaker == segment.speaker {
                lines[lines.count - 1] += " " + segment.text
            } else {
                lines.append("\(segment.speaker.title): \(segment.text)")
                speaker = segment.speaker
            }
        }
        return lines.joined(separator: "\n")
    }

    func cleanupRecordingArtifacts(rawFileURLs: [URL?], preparedFileURLs: [URL?]) {
        let urls = (rawFileURLs + preparedFileURLs).compactMap { $0 }
        for url in urls {
            try? FileManager.default.removeItem(at: url)
        }
    }

    func cleanupStaleArtifacts(olderThanDays days: Int) {
        let cutoff = Date().addingTimeInterval(TimeInterval(-days * 24 * 60 * 60))
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: directoryURL,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        for fileURL in files {
            guard fileURL.pathExtension.lowercased() == "wav" else { continue }
            let modifiedAt = (try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantFuture
            guard modifiedAt < cutoff else { continue }
            try? FileManager.default.removeItem(at: fileURL)
        }
    }

    private func waitForRecordingToStabilize(_ fileURL: URL) {
        var lastSize: UInt64?
        var stableIterations = 0

        for _ in 0..<12 {
            let size = (try? FileManager.default.attributesOfItem(atPath: fileURL.path)[.size] as? NSNumber)?.uint64Value
            if size == lastSize, size != nil {
                stableIterations += 1
            } else {
                stableIterations = 0
                lastSize = size
            }

            if stableIterations >= 2 {
                return
            }
            Thread.sleep(forTimeInterval: 0.25)
        }
    }

    private func isPlayableRecording(_ fileURL: URL) -> Bool {
        do {
            _ = try AVAudioFile(forReading: fileURL)
            return true
        } catch {
            return false
        }
    }

    private func preparedRecordingURL(for fileURL: URL) -> URL {
        fileURL.deletingPathExtension().appendingPathExtension("prepared.wav")
    }

    private func createPlayableRecordingCopy(from sourceURL: URL, to destinationURL: URL) -> Bool {
        guard var data = try? Data(contentsOf: sourceURL), data.count >= 44 else { return false }
        guard String(data: data[0..<4], encoding: .ascii) == "RIFF" else { return false }
        guard String(data: data[8..<12], encoding: .ascii) == "WAVE" else { return false }
        guard String(data: data[36..<40], encoding: .ascii) == "data" else { return false }

        let riffSize = UInt32(max(data.count - 8, 0))
        let dataSize = UInt32(max(data.count - 44, 0))

        writeLittleEndian(riffSize, to: &data, at: 4)
        writeLittleEndian(dataSize, to: &data, at: 40)
        do {
            try data.write(to: destinationURL, options: .atomic)
            return true
        } catch {
            return false
        }
    }

    private func writeLittleEndian(_ value: UInt32, to data: inout Data, at offset: Int) {
        let littleEndian = value.littleEndian
        data[offset + 0] = UInt8(truncatingIfNeeded: littleEndian >> 0)
        data[offset + 1] = UInt8(truncatingIfNeeded: littleEndian >> 8)
        data[offset + 2] = UInt8(truncatingIfNeeded: littleEndian >> 16)
        data[offset + 3] = UInt8(truncatingIfNeeded: littleEndian >> 24)
    }

    private static func convertSegments(
        _ segments: [SFTranscriptionSegment],
        speaker: TranscriptSpeaker
    ) -> [TranscriptSegment] {
        segments.compactMap { segment in
            let text = segment.substring.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { return nil }
            return TranscriptSegment(
                speaker: speaker,
                timestamp: segment.timestamp,
                duration: segment.duration,
                text: text
            )
        }
    }

    private func firstFrameAboveThreshold(in buffer: AVAudioPCMBuffer, threshold: Float) -> Int? {
        guard let channelData = buffer.floatChannelData else { return nil }
        let channelCount = Int(buffer.format.channelCount)
        let frameLength = Int(buffer.frameLength)
        guard channelCount > 0, frameLength > 0 else { return nil }

        for frame in 0..<frameLength {
            var maxValue: Float = 0
            for channel in 0..<channelCount {
                maxValue = max(maxValue, abs(channelData[channel][frame]))
            }
            if maxValue >= threshold {
                return frame
            }
        }
        return nil
    }
}
