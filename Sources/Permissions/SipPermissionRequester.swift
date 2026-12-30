import AppKit
import AVFoundation
import Speech

@MainActor
enum SipPermissionRequester {
    static func checkPermissions(includeSpeechRecognition: Bool, onGranted: @escaping () -> Void = {}) {
        PermissionAssistantWindowController.present(
            steps: steps(includeSpeechRecognition: includeSpeechRecognition), onGranted: onGranted
        )
    }

    static func steps(includeSpeechRecognition: Bool) -> [PermissionStep] {
        let base = "x-apple.systempreferences:com.apple.preference.security?"
        let microphoneURL = base + "Privacy_Microphone"
        let speechURL = base + "Privacy_SpeechRecognition"
        var steps = [PermissionStep(
            title: "Mikrofon", purpose: "Gespräche führen", settingsURLString: microphoneURL,
            isGranted: { AVCaptureDevice.authorizationStatus(for: .audio) == .authorized },
            resetEntry: { try await resetEntry(service: "Microphone") },
            requestAccess: { completion in
                if AVCaptureDevice.authorizationStatus(for: .audio) == .notDetermined {
                    AVCaptureDevice.requestAccess(for: .audio) { _ in
                        Task { @MainActor in completion() }
                    }
                } else {
                    openSettings(microphoneURL)
                    completion()
                }
            }
        )]
        if includeSpeechRecognition {
            steps.append(PermissionStep(
                title: "Spracherkennung", purpose: "Gespräche auf diesem Mac transkribieren", settingsURLString: speechURL,
                isGranted: { SFSpeechRecognizer.authorizationStatus() == .authorized },
                resetEntry: { try await resetEntry(service: "SpeechRecognition") },
                requestAccess: { completion in
                    if SFSpeechRecognizer.authorizationStatus() == .notDetermined {
                        SFSpeechRecognizer.requestAuthorization { _ in
                            Task { @MainActor in completion() }
                        }
                    } else {
                        openSettings(speechURL)
                        completion()
                    }
                }
            ))
        }
        return steps
    }

    private static func openSettings(_ urlString: String) {
        guard let url = URL(string: urlString) else { return }
        NSWorkspace.shared.open(url)
    }

    private struct ResetError: LocalizedError {
        let status: Int32
        var errorDescription: String? { "tccutil exited with status \(status)" }
    }

    private static func resetEntry(service: String) async throws {
        guard let bundleIdentifier = Bundle.main.bundleIdentifier else {
            preconditionFailure("SipTray runs from its app bundle")
        }
        let status = try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Int32, Error>) in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
            process.arguments = ["reset", service, bundleIdentifier]
            process.terminationHandler = { continuation.resume(returning: $0.terminationStatus) }
            do {
                try process.run()
            } catch {
                continuation.resume(throwing: error)
            }
        }
        guard status == 0 else { throw ResetError(status: status) }
    }
}
