import Foundation
import Testing
@testable import MoobilityCore

@Suite struct CaptureGateTests {
    let t0 = Date(timeIntervalSinceReferenceDate: 1_000_000)

    @Test func gateStartsImmediately() {
        var gate = CaptureGate()
        #expect(gate.update(clientCount: 1, at: t0) == true)
    }

    @Test func gateIdleWithNoClients() {
        var gate = CaptureGate()
        #expect(gate.update(clientCount: 0, at: t0) == false)
    }

    @Test func gateIgnoresFlapping() {
        var gate = CaptureGate()
        #expect(gate.update(clientCount: 1, at: t0) == true)
        #expect(gate.update(clientCount: 0, at: t0 + 0.5) == true)
        #expect(gate.update(clientCount: 1, at: t0 + 1.0) == true)
        #expect(gate.update(clientCount: 0, at: t0 + 1.5) == true)
        #expect(gate.update(clientCount: 0, at: t0 + 3.4) == true)   // zero only since 1.5
        #expect(gate.update(clientCount: 0, at: t0 + 3.5) == false)
    }

    @Test func gateStopsAfterDelay() {
        var gate = CaptureGate()
        #expect(gate.update(clientCount: 1, at: t0 - 1) == true)
        #expect(gate.update(clientCount: 0, at: t0) == true)
        #expect(gate.update(clientCount: 0, at: t0 + 1.9) == true)
        #expect(gate.update(clientCount: 0, at: t0 + 2.0) == false)
    }
}

@Suite struct SinkHealthTests {
    let t0 = Date(timeIntervalSinceReferenceDate: 1_000_000)

    @Test func healthFailsAfterOneSecondFull() {
        var health = SinkHealth()
        #expect(health.record(queueFull: true, at: t0) == false)
        #expect(health.record(queueFull: true, at: t0 + 0.99) == false)
        #expect(health.record(queueFull: true, at: t0 + 1.0) == true)
    }

    @Test func healthResetsOnDrain() {
        var health = SinkHealth()
        #expect(health.record(queueFull: true, at: t0) == false)
        #expect(health.record(queueFull: false, at: t0 + 0.5) == false)
        #expect(health.record(queueFull: true, at: t0 + 0.6) == false)
        #expect(health.record(queueFull: true, at: t0 + 1.5) == false)
    }

    @Test func resetClearsFullStreak() {
        var health = SinkHealth()
        _ = health.record(queueFull: true, at: t0)
        health.reset()
        #expect(health.record(queueFull: true, at: t0 + 1.2) == false)
    }
}

@Suite struct CaptureLifecycleTests {
    @Test func preventsOverlappingAsyncConnects() {
        var lc = CaptureLifecycle()
        let first = lc.setWantsCapture(true, needsCamera: true, cameraAuthorized: true)
        #expect(first == [.cancelRetry, .startConnect(generation: 1)])
        #expect(lc.state == .connecting(generation: 1))

        // Second start request while connecting is a no-op.
        let second = lc.startIfPossible(needsCamera: true, cameraAuthorized: true)
        #expect(second.isEmpty)
        #expect(lc.state == .connecting(generation: 1))
    }

    @Test func permissionRevokedDuringConnectDisconnectsStaleSuccess() {
        var lc = CaptureLifecycle()
        _ = lc.setWantsCapture(true, needsCamera: true, cameraAuthorized: true)
        let stopActions = lc.cameraAuthorizationChanged(authorized: false, needsCamera: true)
        #expect(stopActions == [.cancelRetry])
        #expect(lc.state == .idle)

        // When the earlier connect returns success, it must disconnect immediately instead of sending.
        let stale = lc.connectFinished(generation: 1, succeeded: true, hasDevice: true, needsCamera: true, cameraAuthorized: false)
        #expect(stale == [.disconnectSink])
        #expect(lc.state == .idle)
    }

    @Test func clientLossDuringConnectDisconnectsOnCompletion() {
        var lc = CaptureLifecycle()
        _ = lc.setWantsCapture(true, needsCamera: true, cameraAuthorized: true)
        _ = lc.setWantsCapture(false, needsCamera: true, cameraAuthorized: true)
        #expect(lc.state == .idle)
        let actions = lc.connectFinished(generation: 1, succeeded: true, hasDevice: true, needsCamera: true, cameraAuthorized: true)
        #expect(actions == [.disconnectSink])
    }

    @Test func connectFailureSchedulesRetryAndRecovers() {
        var lc = CaptureLifecycle()
        _ = lc.setWantsCapture(true, needsCamera: true, cameraAuthorized: true)
        let fail = lc.connectFinished(generation: 1, succeeded: false, hasDevice: true, needsCamera: true, cameraAuthorized: true)
        #expect(fail == [.scheduleRetry])
        #expect(lc.state == .waitingToRetry)

        let retry = lc.startIfPossible(needsCamera: true, cameraAuthorized: true)
        #expect(retry == [.cancelRetry, .startConnect(generation: 2)])
        let ok = lc.connectFinished(generation: 2, succeeded: true, hasDevice: true, needsCamera: true, cameraAuthorized: true)
        #expect(ok == [.startSending(hasDevice: true, needsCamera: true), .startWatchdog])
        #expect(lc.state == .active(camera: .running))
    }

    @Test func modeChangeToBackgroundOnlyStopsWatchdog() {
        var lc = CaptureLifecycle()
        _ = lc.setWantsCapture(true, needsCamera: true, cameraAuthorized: true)
        _ = lc.connectFinished(generation: 1, succeeded: true, hasDevice: true, needsCamera: true, cameraAuthorized: true)
        let actions = lc.modeChanged(needsCamera: false, hasDevice: false, cameraAuthorized: false)
        #expect(actions == [.cancelRetry, .stopWatchdog])
        #expect(lc.state == .active(camera: .notNeeded))
    }
}

@Suite struct RecordingSessionTests {
    let t0 = Date(timeIntervalSinceReferenceDate: 1_000_000)
    let part = URL(fileURLWithPath: "/tmp/test.mov.part")

    @Test func savingBlocksRestartUntilFinished() {
        var s = RecordingSession()
        let opened = s.open(at: t0)
        #expect(opened)
        let initial = s.beginCountdown(at: t0, canRecord: true)
        #expect(initial == 3)
        let after3 = s.tick(now: t0.addingTimeInterval(3.1), lastFrameAt: t0.addingTimeInterval(3.0), canRecord: true)
        #expect(after3.shouldStartRecording)
        s.beginRecording(at: t0.addingTimeInterval(3.1), partURL: part, base: "Rec")
        #expect(s.isRecording)

        let saving = s.beginSaving()
        #expect(saving?.partURL == part)
        #expect(s.isSaving)
        #expect(!s.canBeginCountdown)
        let blocked = s.beginCountdown(at: t0.addingTimeInterval(4), canRecord: true)
        #expect(blocked == nil)

        s.finishSaving(at: t0.addingTimeInterval(5))
        #expect(!s.isSaving)
        #expect(s.canBeginCountdown)
    }

    @Test func closeDuringRecordingSavesThenCloses() {
        var s = RecordingSession()
        s.open(at: t0)
        s.beginRecording(at: t0, partURL: part, base: "Rec")
        let pending = s.requestClose()
        #expect(pending?.partURL == part)
        #expect(s.isSaving)
        #expect(s.isOpen)
        s.finishSaving(at: t0.addingTimeInterval(1))
        #expect(!s.isOpen)
    }

    @Test func stopsAtMaxLength() {
        var s = RecordingSession()
        s.open(at: t0)
        s.beginRecording(at: t0, partURL: part, base: "Rec")
        let before = s.tick(now: t0.addingTimeInterval(ReplayConstants.maxLength - 1), lastFrameAt: t0.addingTimeInterval(299), canRecord: true)
        #expect(!before.shouldStopRecording)
        let atLimit = s.tick(now: t0.addingTimeInterval(ReplayConstants.maxLength), lastFrameAt: t0.addingTimeInterval(300), canRecord: true)
        #expect(atLimit.shouldStopRecording)
    }
}
