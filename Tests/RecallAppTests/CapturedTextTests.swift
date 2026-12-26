import Foundation
import RecallCore
import RecallKit
import RecallStorage
import Testing

@testable import RecallApp

struct CapturedTextTests {
    private let page = """
        Inbox
        Drafts
        Sent
        Archive
        New Message
        Spring schedule
        We moved the opening to Friday so the signs can dry first.
        Bring the blue folder and the spare keys.
        Reply
        Forward
        More
        Mark as Read
        12
        """

    private func shown(_ text: String, _ style: CapturedText.Style) -> [String] {
        CapturedText(text).pieces.filter { $0.style == style }
            .compactMap { $0.source.map { String(text[$0]) } }
    }

    private func visible(_ text: String, _ query: String = "") -> String {
        let matches = SearchMatches(of: SearchRequest(query: query), in: text)
        let view = MatchedText(
            text: text,
            matches: matches,
            current: nil,
            layout: CapturedText(text)
        )
        return String(view.marked().characters)
    }

    @Test func whatYouWereReadingComesBeforeMenusAndButtons() {
        #expect(shown(page, .heading) == ["Spring schedule"])
        #expect(
            shown(page, .body) == [
                "We moved the opening to Friday so the signs can dry first.",
                "Bring the blue folder and the spare keys.",
            ]
        )
        #expect(
            visible(page) == """
                Spring schedule
                We moved the opening to Friday so the signs can dry first.
                Bring the blue folder and the spare keys.

                Also on screen
                Inbox  ·  Drafts  ·  Sent  ·  Archive  ·  New Message
                Reply  ·  Forward  ·  More  ·  Mark as Read  ·  12
                """
        )
    }

    @Test func everyLineIsShownExactlyOnce() {
        let messy = (0..<400).map { index in
            switch index % 11 {
            case 0: "This is line \(index), long enough to read as a sentence."
            case 1: "10:\(10 + index % 50) AM"
            case 2: "👩‍👩‍👧 \(index)"
            case 3: "https://example.com/a/very/long/path/without/any/spaces/\(index)"
            case 4: "\(index)"
            case 5: "これは画面に表示された長い文章の例です\(index)。"
            case 6: "Open Recent Files in New Window \(index)"
            default: "Item \(index)"
            }
        }
        let samples = [
            messy, Array(messy.reversed()), messy.sorted(), Array(messy.prefix(1)),
            Array(messy.prefix(2)), messy.map { "  " + $0 }, messy.flatMap { [$0, ""] },
        ]
        for sample in samples {
            let text = sample.joined(separator: "\n")
            let pieces = CapturedText(text).pieces.compactMap(\.source)
            let found = pieces.flatMap { text[$0].split(whereSeparator: \.isNewline) }
            #expect(
                found.map(String.init).sorted() == sample.filter { !$0.isEmpty }.sorted()
            )
        }
    }

    @Test func textWithNothingToTellApartStaysAsItWas() {
        for text in [
            "Done", "Buy milk\nCall Sam\nPost letter\nWater plants\nBook train", "7\n8\n9",
        ] {
            #expect(visible(text) == text)
        }
        let code =
            "func open() {\n    let door = 1\n    turn(door)\n\n    push()\n}\nRun\nStop\nFile\nEdit"
        #expect(visible(code) == code)
    }

    @Test func paragraphsWithSpaceBetweenThemAreStillText() {
        let menu = ["Inbox", "Drafts", "New Message", "Sent", "Archive", "Junk"]
        let paragraphs = [
            "The river path is ours from six until ten on Saturday.",
            "Please keep the footbridge clear for people walking home.",
            "Take the lanterns with you when the music has finished.",
            "The spare keys are in the blue folder by the door.",
        ]
        let text = (menu + [paragraphs.joined(separator: "\n\n")]).joined(separator: "\n")
        #expect(shown(text, .label) == menu)
        #expect(visible(text).hasPrefix(paragraphs.joined(separator: "\n\n")))
    }

    @Test func aPageOfMenusStaysAsItWas() {
        let text = "File\nEdit\nView\nWindow\nOpen Recent Files in New Window"
        #expect(visible(text) == text)
    }

    @Test func aConversationKeepsItsLinesAndOrder() {
        let chat = """
            Can you bring the ladder over on Saturday morning?
            Lee
            10:32 AM
            Sure thing
            Ash
            10:33 AM
            Thanks
            I will leave the side gate open for you.
            """
        #expect(visible(chat) == chat)
    }

    @Test func aTimeInAMessageListDoesNotBringTheMenusBack() {
        let menu = ["Inbox", "Drafts", "Sent", "Archive", "Junk", "New Message"]
        for stamp in [["Priya Shah", "10:32 AM"], ["Priya Shah 10:32 AM"]] {
            let text =
                (menu + stamp + ["River path", "We moved the opening to Friday so it can dry."])
                .joined(separator: "\n")
            #expect(shown(text, .label) == menu)
            #expect(visible(text).hasPrefix(stamp[0]))
        }
    }

    @Test func shortRepliesAfterATimeStayWithTheConversation() {
        for stamp in ["Sam\n3:01 PM", "Sam 3:01 PM"] {
            let chat = "Can you bring the ladder over on Saturday?\n\(stamp)\nok\nyes\nsounds good"
            #expect(visible(chat) == chat)
        }
    }

    @Test func aListInsideADocumentStaysInItsPlace() throws {
        let list = ["Rope", "Tape", "Lamp", "Chalk", "Nails", "Glue"]
        let text =
            (["Pack these things before we leave the house."] + list
            + ["Then lock the shed and hang up the key."]).joined(separator: "\n")
        let result = visible(text)
        #expect(result.contains(list.joined(separator: CapturedText.separator)))
        #expect(!result.contains(CapturedText.aside))
        let start = try #require(result.range(of: "Rope"))
        let end = try #require(result.range(of: "Then lock"))
        #expect(start.lowerBound < end.lowerBound)
    }

    @Test func aMatchInTheQuietPartIsMarkedAndReachable() throws {
        let matches = SearchMatches(of: SearchRequest(query: "forward"), in: page)
        let view = MatchedText(
            text: page,
            matches: matches,
            current: 0,
            layout: CapturedText(page)
        )
        let result = view.marked()
        let marked = result.runs.filter { $0.backgroundColor != nil }
            .map { String(result[$0.range].characters) }
        #expect(marked == ["Forward"])
        let stop = try #require(matches.stops.first)
        #expect(
            String(view.marked(through: stop.lowerBound).characters).hasSuffix("Reply  ·  Forward")
        )
    }

    @Test func matchesAreVisitedInTheOrderTheyAreShown() {
        let text = page.replacingOccurrences(of: "Drafts", with: "Folder drafts")
        var matches = SearchMatches(of: SearchRequest(query: "folder"), in: text)
        #expect(matches.stops.map { String(text[$0]) } == ["Folder", "folder"])
        matches.follow(CapturedText(text))
        #expect(matches.stops.map { String(text[$0]) } == ["folder", "Folder"])
    }

    @Test func aMatchAcrossTwoLinesIsMarkedInBoth() {
        let text = "Please read the whole message from github\ncom before you go out today."
        let matches = SearchMatches(of: SearchRequest(query: "github.com"), in: text)
        let view = MatchedText(text: text, matches: matches, current: 0, layout: CapturedText(text))
        let result = view.marked()
        let words = result.runs.filter { $0.backgroundColor != nil }
            .map { String(result[$0.range].characters) }
        #expect(words == ["github", "com"])
    }

    @Test func veryLongTextIsLaidOutQuickly() {
        let text = Array(repeating: page, count: 2_000).joined(separator: "\n")
        let clock = ContinuousClock()
        #expect(clock.measure { _ = CapturedText(text) } < .seconds(3))
    }

    @Test func searchRowsSkipMenusAndKeepTheMarkedWords() {
        let start = "Inbox Drafts Sent Archive New Message Spring schedule We moved…"
        #expect(
            CapturedText.snippet(start, in: page)
                == "Spring schedule We moved the opening to Friday so the signs can dry first. Bring the blue folder and the spare keys."
        )
        #expect(
            CapturedText.snippet("…New Message Spring schedule We **moved** the…", in: page)
                .hasPrefix("We **moved** the opening to Friday")
        )
        #expect(
            CapturedText.snippet("…spare keys. Reply **Forward** More…", in: page)
                == "…spare keys. Reply **Forward** More…"
        )
        #expect(CapturedText.snippet("Something else", in: page) == "Something else")
        #expect(CapturedText.snippet("**Done**", in: "Done") == "**Done**")
        let long = String(repeating: "word ", count: 40) + "then the lantern floated away."
        let row = CapturedText.snippet(
            "…the **lantern** floated…",
            in: "Menu\nFile\nEdit\nView\n" + long
        )
        #expect(row.hasPrefix("…") && row.contains("**lantern**"))
        #expect(row.distance(from: row.startIndex, to: row.range(of: "lantern")!.lowerBound) < 40)
    }

    @Test func aRowFoundByMeaningStartsAtThePassageThatMatched() {
        let filler = (1...20).map { "Message \($0) is about the garden and the long summer days." }
        let match = "Ask Bob when the plumber comes to fix the kitchen sink."
        let chat = (["Bob"] + filler + [match, "He said that Tuesday would work best for him."])
            .joined(separator: "\n")
        #expect(
            CapturedText.snippet(match, in: chat)
                == match + " He said that Tuesday would work best for him."
        )
        let long = String(repeating: "word ", count: 60) + "then the lantern floated away."
        #expect(
            CapturedText.snippet("then the lantern floated…", in: "Menu\nFile\nEdit\nView\n" + long)
                == "…then the lantern floated away."
        )
        #expect(CapturedText.snippet("Forward More", in: page) == "Forward More")
    }
}
