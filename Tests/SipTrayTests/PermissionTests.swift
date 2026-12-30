import AppKit

@main
@MainActor
struct PermissionTests {
    static func pump(for duration: TimeInterval = 0.65) {
        let end = Date().addingTimeInterval(duration)
        while Date() < end {
            RunLoop.main.run(until: min(end, Date().addingTimeInterval(0.02)))
        }
    }

    static func main() {
        // Building the steps never asks macOS for consent.
        let required = SipPermissionRequester.steps(includeSpeechRecognition: false)
        precondition(required.map(\.title) == ["Mikrofon"])
        let apple = SipPermissionRequester.steps(includeSpeechRecognition: true)
        precondition(apple.map(\.title) == ["Mikrofon", "Spracherkennung"])
        precondition(apple.allSatisfy {
            $0.requestAccess != nil && $0.resetEntry != nil && !$0.purpose.isEmpty && $0.isGrantedAfterRestart == nil
        })

        let app = NSApplication.shared
        app.setActivationPolicy(.accessory)
        app.finishLaunching()
        var microphoneGranted = false
        var speechGranted = false
        var microphoneRequests = 0
        var speechRequests = 0
        var microphoneReply: (@MainActor @Sendable () -> Void)?
        var speechReply: (@MainActor @Sendable () -> Void)?
        var startupCompletions = 0
        var featureCompletions = 0
        let steps = [
            PermissionStep(title: "Test-Mikrofon", settingsURLString: "",
                           isGranted: { microphoneGranted },
                           requestAccess: { reply in microphoneRequests += 1; microphoneReply = reply }),
            PermissionStep(title: "Test-Spracherkennung", settingsURLString: "",
                           isGranted: { speechGranted },
                           requestAccess: { reply in speechRequests += 1; speechReply = reply })
        ]
        PermissionAssistantWindowController.present(steps: steps, onGranted: { startupCompletions += 1 })
        pump()
        precondition(microphoneRequests == 1 && speechRequests == 0)
        let window = app.windows.first { $0.title == "Berechtigungen erteilen" }!
        precondition(window.isVisible)

        // A denied response stays on this step, without repeat prompts or early completion.
        microphoneReply?()
        pump()
        precondition(microphoneRequests == 1 && speechRequests == 0 && startupCompletions == 0)

        // Dismissing and reopening must retain the startup callback and current sequence.
        window.close()
        PermissionAssistantWindowController.present(steps: [steps[0]], onGranted: { featureCompletions += 1 })
        pump()
        precondition(window.isVisible && microphoneRequests == 2 && speechRequests == 0,
                     "A reopened window asks for the current step again")
        microphoneGranted = true
        microphoneReply?()
        pump()
        precondition(speechRequests == 1 && startupCompletions == 0)

        // macOS can report the grant before its consent completion handler returns.
        speechGranted = true
        pump()
        precondition(startupCompletions == 0 && featureCompletions == 0 && window.isVisible)
        speechReply?()
        pump()
        precondition(startupCompletions == 1 && featureCompletions == 1 && !window.isVisible)
        pump()
        precondition(startupCompletions == 1 && featureCompletions == 1)

        // A new check queries grants again and skips all UI when already authorized.
        PermissionAssistantWindowController.present(steps: steps, onGranted: { featureCompletions += 1 })
        precondition(featureCompletions == 2 && microphoneRequests == 2 && speechRequests == 1)

        checkResetReopensTheConsentDialog(in: app)
        checkSingleAutomaticRestart(in: app)
        print("Permission ordering, denial, dismissal/reopen, async serialization, completion, existing-grant, entry reset and restart checks passed; no macOS permission requests.")
    }

    static func resetButton(in window: NSWindow) -> NSButton {
        func buttons(in view: NSView) -> [NSButton] {
            view.subviews.flatMap { ($0 as? NSButton).map { [$0] } ?? buttons(in: $0) }
        }
        return buttons(in: window.contentView!).first { $0.title == "Schon eingeschaltet, aber hier noch offen?" }!
    }

    /// Simulates an entry of a differently signed copy: macOS asks again once it is removed.
    static func checkResetReopensTheConsentDialog(in app: NSApplication) {
        var granted = false
        var resets = 0
        var requests = 0
        var reply: (@MainActor @Sendable () -> Void)?
        var completions = 0
        PermissionAssistantWindowController.present(steps: [
            PermissionStep(title: "Test-Mikrofon", settingsURLString: "", isGranted: { granted },
                           resetEntry: { resets += 1 },
                           requestAccess: { requests += 1; reply = $0 })
        ], onGranted: { completions += 1 })
        pump()
        let window = app.windows.first { $0.title == "Berechtigungen erteilen" && $0.isVisible }!
        let button = resetButton(in: window)
        precondition(requests == 1 && button.isHidden, "No reset while the system dialog is open")
        reply?()
        pump()
        precondition(!button.isHidden)
        button.performClick(nil)
        pump()
        precondition(resets == 1 && requests == 2 && button.isHidden && completions == 0)
        granted = true
        reply?()
        pump()
        precondition(completions == 1 && !window.isVisible)
    }

    /// The window comes from the shared assistant, so its automatic restart is checked here too.
    static func checkSingleAutomaticRestart(in app: NSApplication) {
        var visibleToNewProcess = false
        var restarts = 0
        var completions = 0
        PermissionAssistantWindowController.present(
            steps: [PermissionStep(title: "Test-Aufnahme", settingsURLString: "", isGranted: { false },
                                   isGrantedAfterRestart: { visibleToNewProcess })],
            onGranted: { completions += 1 }, onRestart: { restarts += 1 }
        )
        pump()
        let window = app.windows.first { $0.title == "Berechtigungen erteilen" && $0.isVisible }!
        precondition(restarts == 0)
        visibleToNewProcess = true
        pump(for: 6)
        precondition(restarts == 1 && completions == 0)
        window.close()
    }
}
