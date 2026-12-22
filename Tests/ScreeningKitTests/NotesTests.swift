import Foundation
import Testing
@testable import ScreeningKit

@Suite struct NotesTests {
    private func plain(_ notes: [Note]) -> [String] { notes.map { "\($0.time)|\($0.text)|\($0.author)" } }

    @Test func readsWhatThePlayerWrites() {
        let message = "Notes on “The Long Way Home”\n\n0:14.28  The title is too small\n1:02:03.50  Love this cut\n— Anna\n"
        #expect(plain(Note.parse(message)) == ["14.28|The title is too small|Anna", "3723.5|Love this cut|Anna"])
    }

    @Test func readsWhatPeopleType() {
        let message = """
            Hi! Some thoughts:

            > 0:05 - music too loud
            > and it starts too early
            * 1:30: can we lose this shot?
            - 12:01,5 typo in "Barcelone"

            The meeting is at 15:30 tomorrow.
            """
        #expect(plain(Note.parse(message)) == ["5.0|music too loud and it starts too early|", "90.0|can we lose this shot?|",
                                               "721.5|typo in \"Barcelone\" The meeting is at 15:30 tomorrow.|"])
        #expect(Note.parse("Looks great, ship it!").isEmpty)
        #expect(Note.parse("0:75 not a time").isEmpty)
    }

    @Test func twoPeopleKeepTheirOwnNames() {
        let notes = Note.parse("0:01 a\n— Anna\n\nNotes on “x”\n0:02 b\n— Bo")
        #expect(plain(notes) == ["1.0|a|Anna", "2.0|b|Bo"])
    }

    @Test func timecodesCountFrames() {
        #expect(Note.timecode(14.28, rate: 25, start: 1) == "01:00:14:07")
        #expect(Note.timecode(0, rate: 24, start: 0) == "00:00:00:00")
        // One minute of 23.976 film holds 1439 frames, so its last second is one frame short of a minute.
        #expect(Note.timecode(60, rate: 24000 / 1001, start: 1) == "01:00:59:23")
    }

    @Test func markersComeInOrderAndStayOnOneLine() {
        let edl = Note.resolve([Note(time: 2, text: "later | really"), Note(time: 1, text: "first", author: "Bo")], title: "Cut 4", rate: 25)
        #expect(edl == """
            TITLE: Cut 4
            FCM: NON-DROP FRAME

            001  001      V     C        01:00:01:00 01:00:01:01 01:00:01:00 01:00:01:01  
             |C:ResolveColorYellow |M:Bo: first |D:1

            002  001      V     C        01:00:02:00 01:00:02:01 01:00:02:00 01:00:02:01  
             |C:ResolveColorYellow |M:later / really |D:1

            """.replacing("\n", with: "\r\n"))
    }

    @Test func spreadsheetsDontRunNotes() {
        let csv = Note.csv([Note(time: 1, text: "=HYPERLINK(\"x\")", author: "A, B")], rate: 25)
        #expect(csv == "Timecode,Seconds,Note,From\n01:00:01:00,1.00,\"'=HYPERLINK(\"\"x\"\")\",\"A, B\"\n")
    }
}
