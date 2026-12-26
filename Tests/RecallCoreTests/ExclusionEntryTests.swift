import Testing

@testable import RecallCore

struct ExclusionEntryTests {
    @Test func aHelperOfAListedAppCanStillBeAnEntryOfItsOwn() {
        let helper = ExclusionEntry.app("com.apple.Passwords.MenuBarExtra")
        var list = ExclusionList.defaults
        #expect(list.excludesApp(bundleID: "com.apple.Passwords.MenuBarExtra"))
        #expect(!helper.isCovered(by: list))
        list.bundleIDs.insert("com.apple.passwords.menubarextra")
        #expect(helper.isCovered(by: list))
        #expect(ExclusionEntry.app("com.apple.Passwords").isCovered(by: .defaults))
        #expect(ExclusionEntry.app("com.apple.Passwords.app.demo").isCovered(by: .defaults))
    }

    @Test func generatedASCIIHostsAgreeWithDecoratedEntries() {
        for character in "abcdefghijklmnopqrstuvwxyz0123456789-" {
            for host in ["\(character)", "\(character)0.a-\(character)", "a..\(character).test"] {
                let decorated = " https://user@\(host).:443/path?q#fragment "
                #expect(ExclusionList.normalizedEntry(host) == host)
                #expect(ExclusionList.normalizedEntry(decorated) == host)
            }
        }
    }

    @Test func otherSpellingsKeepTheirNormalization() {
        let cases = [
            ("", ""), (" \t\n", ""), ("...", ""), ("*.", ""), ("/path", ""),
            (".Host.", "host"), ("host.", "host"), (".host", "host"),
            ("*.Example.TEST/path://other", "example.test"),
            ("a@b@Host?query", "host"), ("[::1]:80", "::1"), ("[broken:80", "[broken:80"),
            ("a_b#fragment", "a_b"), ("xn--bcher-kva.test", "xn--bcher-kva.test"),
            ("BÜCHER。TEST．", "xn--bcher-kva.test"), ("bu\u{308}cher｡test", "xn--bcher-kva.test"),
        ]
        for (entry, expected) in cases {
            #expect(ExclusionList.normalizedEntry(entry) == expected)
        }
    }

    @Test func firstMatchingSpellingTracksHostMutations() {
        let decorated = " *.Example.TEST. "
        let plain = "example.test"
        var list = ExclusionList(
            bundleIDs: [],
            hosts: ["", ".", decorated, plain, "sub.example.test"],
            privateWindowMarkers: []
        )
        let url = "https://SUB.example.test:443/path?x=1#top"
        func lookup(_ url: String) -> ExclusionReason? {
            list.exclusionReason(bundleID: "test.browser", windowTitle: "Page", url: url)
        }
        #expect(lookup(url) == .blockedHost(decorated))
        #expect(lookup("https://notexample.test/") == nil)
        list.hosts.swapAt(2, 3)
        #expect(lookup(url) == .blockedHost(plain))
        list.hosts = ["other.test"]
        #expect(lookup(url) == nil)
        #expect(lookup("https://other.test/") == .blockedHost("other.test"))
    }

    @Test func longLabelsAndUnusualCharactersMatchFullNormalization() {
        for length in [63, 64, 255, 256, 257, 4096] {
            let label = String(repeating: "q", count: length)
            let entry = "\(label)..safe-example.test"
            #expect(ExclusionList.normalizedEntry(entry) == entry)
            #expect(ExclusionList.normalizedEntry(" .\(entry). ") == entry)
        }
        for host in ["\u{fffd}.test", "A\u{0001}B.test", "a\u{3002}test", "x\u{ff0e}y.test"] {
            let decorated = "https://\(host).:443/path"
            #expect(ExclusionList.normalizedEntry(host) == ExclusionList.normalizedEntry(decorated))
        }
        #expect(ExclusionList.normalizedEntry("a\u{ff61}test") == "a.test")
        #expect(ExclusionList.normalizedEntry("A\u{0001}B.test") == "a\u{0001}b.test")
    }
}
