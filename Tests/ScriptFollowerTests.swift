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
