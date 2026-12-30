import CPJSIP
import Foundation

private final class MemoryPasswordStore: SIPPasswordStore {
    func read() throws -> String? { "test-password" }
    func write(_ password: String) throws {}
}

private let disconnected = Int32(SP_CALL_STATE_DISCONNECTED)
private let early = Int32(SP_CALL_STATE_EARLY)
private let confirmed = Int32(SP_CALL_STATE_CONFIRMED)
private let mediaNone = Int32(SP_MEDIA_STATUS_NONE)
private let mediaActive = Int32(SP_MEDIA_STATUS_ACTIVE)

/// Runs AppState with the real SIP service on top of an in-memory PJSIP.
@MainActor
private final class Phone {
    let service = PJSIPSIPService()
    let state: AppState

    init() throws {
        fake_reset()
        let store = SettingsStore(passwords: MemoryPasswordStore())
        var settings = AppSettings()
        settings.sip.server = "example.test"
        settings.sip.username = "100"
        settings.sip.password = "test-password"
        settings.numberRewritePattern = "^\\+49"
        settings.numberRewriteReplacement = "0"
        try store.save(settings)
        state = AppState(settingsStore: store, sipService: service)
        service.start()
        service.handleRegistrationStateChanged(accID: 0)
    }

    /// Dials and returns the PJSIP call ID.
    func dial(_ number: String) -> Int32 {
        state.setDialedNumber(number)
        state.placeCall()
        return fake_call_count() - 1
    }

    func answer(_ callID: Int32) {
        fake_set_call(callID, confirmed, mediaActive, 200)
        service.handleCallStateChanged(callID: callID)
        service.handleCallMediaState(callID: callID)
    }

    func dialAnswered(_ number: String) -> Int32 {
        let callID = dial(number)
        answer(callID)
        return callID
    }

    func ring() -> Int32 {
        let callID = fake_add_incoming_call()
        service.handleIncomingCall(accID: 0, callID: callID)
        return callID
    }

    func accept(_ callID: Int32) {
        state.acceptIncomingCall()
        service.handleCallStateChanged(callID: callID)
        service.handleCallMediaState(callID: callID)
    }

    func completeHold(_ callID: Int32) {
        fake_complete_hold(callID)
        service.handleCallMediaState(callID: callID)
    }

    func hangUpRemotely(_ callID: Int32, status: Int32 = 200) {
        fake_set_call(callID, disconnected, mediaNone, status)
        service.handleCallStateChanged(callID: callID)
    }
}

@main
struct CallTests {
    @MainActor private static var failures = 0

    @MainActor
    private static func check(_ condition: Bool, _ message: String, line: Int = #line) {
        guard !condition else { return }
        failures += 1
        print("FAILED (line \(line)): \(message)")
    }

    @MainActor
    static func main() throws {
        let support = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].path
        guard let home = ProcessInfo.processInfo.environment["CFFIXED_USER_HOME"], support.hasPrefix(home) else {
            fatalError("Run Scripts/test_calls.sh; the test must not touch the user's SipTray data.")
        }
        try cancelledCallIsNotRedialled()
        try failedCallKeepsRegistration()
        try consultationHoldsAndResumes()
        try conferenceEndsBothCalls()
        try secondIncomingCallKeepsFirst()
        try thirdCallIsRefused()
        guard failures == 0 else { exit(1) }
        print("Call checks passed: cancel, failure, hold and resume, conference, second and third call.")
        exit(0)
    }

    @MainActor
    private static func cancelledCallIsNotRedialled() throws {
        let phone = try Phone()
        let call = phone.dial("123")
        phone.state.end(.primary)
        phone.service.handleCallStateChanged(callID: call)
        check(fake_call_count() == 1, "cancelling while it rings must not dial again")
        check(phone.state.activeCall == nil && phone.state.callError == nil, "a cancelled call is not an error")

        // Early media: the provider plays an announcement before the call is answered.
        let announced = phone.dial("123")
        fake_set_call(announced, early, mediaActive, 183)
        phone.service.handleCallMediaState(callID: announced)
        phone.state.end(.primary)
        phone.service.handleCallStateChanged(callID: announced)
        check(phone.state.connectionStatus == .connected, "cancelling must not change the registration status")
        _ = phone.dial("456")
        check(phone.state.activeCall != nil, "the next call must be possible right away")
    }

    @MainActor
    private static func failedCallKeepsRegistration() throws {
        let phone = try Phone()
        _ = phone.dial("123")
        while phone.state.activeCall != nil, fake_call_count() < 10 {
            phone.hangUpRemotely(fake_call_count() - 1, status: 404)
        }
        check(fake_call_count() == 5, "a rejected call still tries every address variant once")
        check(phone.state.callError != nil, "the failure is reported")
        check(phone.state.connectionStatus == .connected, "a failed call must not change the registration status")
    }

    @MainActor
    private static func consultationHoldsAndResumes() throws {
        let phone = try Phone()
        let first = phone.dialAnswered("123")
        check(fake_hears_microphone(first) == 1, "an answered call hears the microphone")
        let second = phone.dial("+49456")
        check(String(cString: fake_destination(second)) == "sip:0456@example.test", "the number rewrite applies to the consultation")
        phone.completeHold(first)
        phone.answer(second)
        check(phone.state.activeCall?.state == .onHold && phone.state.consultationCall?.state == .active, "first held, second active")
        check(fake_hears_microphone(first) == 0, "the held party must not hear the consultation")
        check(fake_hears_microphone(second) == 1, "the consultation hears the microphone")
        phone.state.end(.consultation)
        phone.service.handleCallStateChanged(callID: second)
        phone.service.handleCallMediaState(callID: first)
        check(fake_is_on_hold(first) == 0 && fake_hears_microphone(first) == 1, "the first call resumes")
        check(phone.state.activeCall?.state == .active, "the resumed call is shown as active")

        // The other side ends the consultation before the hold request was answered.
        let third = phone.dialAnswered("789")
        phone.hangUpRemotely(third)
        phone.completeHold(first)
        phone.service.handleCallMediaState(callID: first)
        check(fake_is_on_hold(first) == 0 && fake_hears_microphone(first) == 1, "a pending hold resumes once it completes")

        fake_fail_calls(1)
        _ = phone.dial("789")
        phone.completeHold(first)
        check(fake_is_on_hold(first) == 0 && phone.state.callError != nil, "a consultation that cannot start resumes the first call")
    }

    @MainActor
    private static func conferenceEndsBothCalls() throws {
        for leaving in [nil, 0, 1] as [Int?] {
            let phone = try Phone()
            let first = phone.dialAnswered("123")
            let second = phone.dial("456")
            phone.completeHold(first)
            phone.answer(second)
            phone.state.mergeConference()
            phone.service.handleCallMediaState(callID: first)
            check(fake_is_on_hold(first) == 0 && fake_conference_connected(first, second) == 1, "both calls join the conference")
            check(phone.state.activeCall?.state == .conference, "the conference is shown")
            if let leaving {
                phone.hangUpRemotely([first, second][leaving])
                check(phone.state.activeCall?.state == .active, "the remaining call is shown after one party left")
            }
            phone.state.end(.primary)
            check(fake_is_connected(first) == 0 && fake_is_connected(second) == 0, "ending hangs up every call")
            check(phone.state.activeCall == nil, "nothing is shown afterwards")
        }
    }

    @MainActor
    private static func secondIncomingCallKeepsFirst() throws {
        let phone = try Phone()
        let first = phone.dialAnswered("123")
        let silenced = phone.ring()
        check(fake_hears_microphone(first) == 1, "ringing must not cut the microphone")
        phone.state.silenceIncomingCall()
        check(fake_hears_microphone(first) == 1 && fake_uses_null_device() == 0, "silencing must not cut the call")
        phone.hangUpRemotely(silenced)

        let second = phone.ring()
        phone.accept(second)
        phone.completeHold(first)
        check(phone.state.activeCall?.state == .onHold && phone.state.consultationCall != nil, "both calls stay visible")
        check(fake_hears_microphone(first) == 0 && fake_hears_microphone(second) == 1, "only the accepted call hears the microphone")
        phone.state.end(.primary)
        phone.service.handleCallStateChanged(callID: first)
        check(phone.state.activeCall?.state == .active && fake_is_connected(second) == 1, "the second call remains")
        phone.state.end(.primary)
        check(fake_is_connected(second) == 0, "the second call can be ended")
    }

    @MainActor
    private static func thirdCallIsRefused() throws {
        let phone = try Phone()
        let first = phone.dialAnswered("123")
        let second = phone.dial("456")
        phone.completeHold(first)
        phone.answer(second)
        let third = phone.ring()
        phone.state.acceptIncomingCall()
        check(phone.state.incomingCall != nil && phone.state.callError != nil, "a third call keeps ringing with an explanation")
        check(phone.state.consultationCall != nil && fake_is_connected(third) == 1, "existing calls stay untouched")
        let count = fake_call_count()
        _ = phone.dial("789")
        check(fake_call_count() == count, "a third call is not dialled")
        phone.state.end(.consultation)
        phone.service.handleCallStateChanged(callID: second)
        phone.accept(third)
        check(phone.state.consultationCall != nil && phone.state.incomingCall == nil, "the waiting call can be accepted afterwards")
    }
}
