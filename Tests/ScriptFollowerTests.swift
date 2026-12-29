import Foundation
import Testing
@testable import Lensline

struct ScriptFollowerTests {
    @Test func testPauseAndPartialResultRevisions() {
        var script = ScriptFollower("Ready set.\nHere we go.")
        script.follow("ready")
        script.follow("ready")
        #expect(script.position == 1)
        script.follow("randy")
        #expect(script.position == 1)
        script.follow("ready set")
        #expect(script.lines.first == "Here we go.")
        script.follow("ready set")
        #expect(script.position == 2)
    }

    @Test func testRepeatedPhrasesAreNotConsumedTwice() {
        var script = ScriptFollower("Go now.\nGo now.\nDone.")
        script.follow("Go now")
        script.follow("Go now")
        #expect(script.position == 2)
        script.follow("Go now go now")
        #expect(script.lines.first == "Done.")
    }

    @Test func testAdLibAndReacquisition() {
        var script = ScriptFollower("First line.\nThe next line is short.")
        script.follow("first line")
        script.follow("first line totally unrelated aside")
        #expect(script.position == 2)
        script.follow("first line totally unrelated aside next")
        #expect(script.position == 2)
        script.follow("first line totally unrelated aside next line")
        #expect(script.position == 5)
    }

    @Test func testRecognitionRestartAndEnd() {
        var script = ScriptFollower("It’s déjà vu.\nWe're done.")
        script.follow("ITS deja vu")
        script.beginUtterance()
        script.follow("we’re done")
        #expect(script.finished)
        #expect(script.lines == ["We're done."])
    }

    @Test func testOneWordAndEmptyScripts() {
        #expect(ScriptFollower("...\n   ").isEmpty)
        var script = ScriptFollower("Go!")
        script.follow("")
        #expect(!script.finished)
        script.follow("go")
        #expect(script.finished)
    }

    @Test func testLayoutAndShorterRevision() {
        var script = ScriptFollower("One two three four five six seven eight nine ten eleven twelve.\nFinish.")
        #expect(script.lines.count == 2)
        #expect(script.lines[0].count <= 31)
        script.follow("one two three")
        script.follow("")
        script.follow("one two three four")
        #expect(script.position == 4)
    }
    @Test func testSegmentResetAfterLongPause() {
        var script = ScriptFollower("First second third fourth fifth sixth seventh.\nAnother line here.")
        script.follow("first second third fourth fifth sixth seventh")
        script.follow("another")
        script.follow("another line")
        #expect(script.position == 9)
        script.follow("another line here")
        #expect(script.finished)
    }

    @Test func testHighlightAcrossLineBreaksAndUnicode() throws {
        var script = ScriptFollower("Hello 👋🏽 there.\nLet’s go.")
        script.follow("hello")
        let first = try #require(script.lines.first)
        let range = try #require(script.activeWord)
        #expect((first as NSString).substring(with: range) == "there.")
        script.follow("hello there")
        let next = try #require(script.activeWord)
        #expect(next.location == 0)
        script.follow("hello there let's go")
        #expect(script.activeWord == nil)
    }
}

extension ScriptFollowerTests {
    @Test func cumulativeColorFollowsPartialSpeech() {
        var script = ScriptFollower("Take a deep breath.\nLet’s go.")
        #expect(script.cue().spoken.isEmpty)
        #expect(script.cue().nextWord == "Take")
        script.follow("take")
        #expect(script.cue().spoken == "Take ")
        #expect(script.cue().remaining == "a deep breath.")
        script.follow("take a deep")
        #expect(script.cue().spoken == "Take a deep ")
        #expect(script.cue().lastWord == "deep")
        #expect(script.cue().nextWord == "breath.")
        let before = script.cue()
        script.follow("take")
        #expect(script.cue() == before)
    }

    @Test func lineBreakRetainsLastSpokenWord() {
        var script = ScriptFollower("Take a breath.\nLet’s go.")
        script.follow("take a breath")
        #expect(script.cue().atBreak)
        #expect(script.cue().spoken == "Take a breath.")
        #expect(script.cue().nextWord == "Let’s")
        script.follow("take a breath lets")
        #expect(script.cue().lastWord == "Let’s")
        #expect(script.cue().remaining == "go.")
        script.follow("take a breath lets go")
        #expect(script.cue().spoken == "Let’s go.")
        #expect(script.cue().nextWord.isEmpty)
        #expect(script.cue(status: "Mic unavailable").status == "Mic unavailable")
    }

    @Test func doNotAdvanceColorHalfwayThroughOnePrintedWord() {
        var script = ScriptFollower("Try on-device speech.")
        script.follow("try on")
        #expect(script.cue().spoken == "Try ")
        script.follow("try on device")
        #expect(script.cue().spoken == "Try on-device ")
    }

    @Test func islandPayloadIsBounded() throws {
        let long = String(repeating: "café", count: 1600)
        let cue = ScriptFollower(long + "\n" + long).cue().compactPayload
        let bytes = try JSONEncoder().encode(cue)
        #expect(bytes.count < 4096)
        #expect(cue.remaining.hasSuffix("…"))
        #expect(try JSONDecoder().decode(PromptCue.self, from: bytes) == cue)
    }

    @Test func routeChangeRetriesAreDelayedAndBounded() {
        var recovery = InputRecovery()
        recovery.schedule(at: 0)
        recovery.schedule(at: 0.3)
        #expect(recovery.retryDue(at: 0.31) == false)
        #expect(recovery.retryDue(at: 0.4) == true)
        #expect(recovery.retryDue(at: 1) == false)
        recovery.schedule(at: 1)
        #expect(recovery.retryDue(at: 2) == true)
        recovery.schedule(at: 2)
        #expect(recovery.retryDue(at: 4) == true)
        recovery.schedule(at: 4)
        #expect(recovery.retryDue(at: 60) == false)
    }

    @Test func cameraInterruptionCancelsPendingRetry() {
        var recovery = InputRecovery()
        recovery.schedule(at: 1)
        recovery.interruptionBegan()
        recovery.schedule(at: 2)
        #expect(recovery.deadline == nil)
        #expect(recovery.retryDue(at: 30) == false)
    }

    @Test func interruptedCueKeepsBothLinesAndResumes() {
        var script = ScriptFollower("Hello there.\nOne more line.")
        script.follow("hello there")
        let cue = script.cue(status: "Mic unavailable").compactPayload
        #expect(cue.micInterrupted)
        #expect(cue.line == "Hello there.")
        #expect(cue.nextWord == "One")
        #expect(cue.secondLine == "One more line.")
        script.beginUtterance()
        script.follow("one more")
        #expect(script.cue().spoken == "One more ")
        #expect(!script.cue().micInterrupted)
    }

    @Test func transientPiPAvailabilityDoesNotStartTheWindow() {
        var gate = PiPStartup()
        #expect(gate.shouldRequest(ready: true, at: 0) == false)
        #expect(gate.shouldRequest(ready: false, at: 0.004) == false)
        #expect(gate.shouldRequest(ready: true, at: 0.1) == false)
        #expect(gate.shouldRequest(ready: true, at: 0.2) == false)
        #expect(!gate.requested)
        #expect(gate.shouldRequest(ready: true, at: 0.25) == true)
    }

    @Test func silentPiPRejectionGetsOnlyOneStableRetry() {
        var gate = PiPStartup()
        #expect(gate.shouldRequest(ready: true, at: 0) == false)
        #expect(gate.shouldRequest(ready: true, at: 0.15) == true)
        #expect(gate.shouldRequest(ready: true, at: 0.9) == false)
        #expect(gate.shouldRequest(ready: false, at: 1.2) == false)
        #expect(gate.shouldRequest(ready: true, at: 1.3) == false)
        #expect(gate.shouldRequest(ready: true, at: 1.5) == true)
        #expect(gate.shouldRequest(ready: true, at: 4) == false)
    }

    @Test func pausedInterruptionStillNeedsActivationOnPlay() {
        var recovery = InputRecovery()
        recovery.interruptionBegan()
        recovery.inputReturned(at: 1)
        #expect(recovery.blocked)
        #expect(recovery.deadline == nil)
        recovery.allowResume()
        #expect(!recovery.blocked)
        #expect(recovery.needsActivation)
        recovery.schedule(at: 2)
        #expect(recovery.retryDue(at: 5) == false)
        recovery.activated()
        #expect(!recovery.needsActivation)
    }

    @Test func recoveredRouteRearmsExhaustedEngineRetries() {
        var recovery = InputRecovery()
        for time in [0.0, 3, 6] {
            recovery.schedule(at: time)
            #expect(recovery.retryDue(at: time + 2) == true)
        }
        recovery.schedule(at: 10)
        #expect(recovery.deadline == nil)
        recovery.inputReturned(at: 15)
        #expect(recovery.retryDue(at: 15) == false)
        #expect(recovery.retryDue(at: 16) == true)
        #expect(recovery.retryDue(at: 17) == false)
    }

    @Test func compactIslandUsesBothSidesWithoutAdvancing() {
        var script = ScriptFollower("I really like this coffee shop.")
        #expect(script.cue().compactWords.leading == "I really")
        #expect(script.cue().compactWords.trailing == "like this")
        #expect(script.position == 0)
        script.follow("I really")
        #expect(script.cue().compactWords.leading == "really")
        #expect(script.cue().compactWords.trailing == "like this")
        #expect(script.cue(status: "Mic unavailable").compactWords.leading.isEmpty)
        #expect(ScriptFollower("Hello").cue().compactWords.trailing == "Hello")
    }
}
