import ArgumentParser
import Foundation
import RecallKit
import RecallServer
import Testing

@testable import RecallCLI

@Test func connectKeepsItsDefaultsWithoutVisual() throws {
    let plain = try ConnectCommand.parse([])
    #expect(plain.client == .claude)
    #expect(!plain.visual)
    #expect(plain.visualKind == nil)
    #expect(try ConnectCommand.parse(["--client", "codex"]).visualKind == nil)
    #expect(try ConnectCommand.parse(["--prompt-hook"]).promptHook)
}

@Test func connectVisualSelectsEachClientSeparately() throws {
    #expect(try ConnectCommand.parse(["--client", "t3", "--visual"]).visualKind == .t3)
    #expect(try ConnectCommand.parse(["--client", "codex", "--visual"]).visualKind == .codex)
    #expect(try ConnectCommand.parse(["--visual"]).visualKind == .claudeCode)
    #expect(try ConnectCommand.parse(["--client", "t3", "--visual", "--revoke"]).revoke)

    for refused in [
        ["--client", "t3"],
        ["--revoke"],
        ["--client", "codex", "--revoke"],
        ["--client", "codex", "--visual", "--prompt-hook"],
        ["--visual", "--prompt-hook"],
        ["--client", "t3", "--visual", "--prompt-hook"],
    ] {
        #expect(throws: (any Error).self) { try ConnectCommand.parse(refused) }
    }
}

@Test func connectVisualRefusesThePromptHookWithItsOwnReason() {
    do {
        _ = try ConnectCommand.parse(["--visual", "--prompt-hook"])
        Issue.record("expected a validation error")
    } catch {
        #expect(ConnectCommand.message(for: error).contains("does not apply to --visual"))
    }
}

private func visualFolder() throws -> URL {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent("recall-connect-visual-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    return root
}

private let shippedRecall = URL(fileURLWithPath: "/Applications/Recall.app/Contents/MacOS/recall")

@Test func connectVisualFindsTheShippedRelay() {
    #expect(ConnectCommand.relayAvailable)
}

@Test func connectVisualDefaultPathFollowsRelayAvailability() throws {
    let root = try visualFolder()
    defer { try? FileManager.default.removeItem(at: root) }
    let command = try ConnectCommand.parse(
        ["--client", "t3", "--visual", "--data-dir", root.path]
    )

    if ConnectCommand.relayAvailable {
        try command.runVisual(.t3, recall: shippedRecall, signedForImages: { true })
        #expect(
            try FileManager.default.contentsOfDirectory(atPath: root.path) == ["visual-t3.json"]
        )
    } else {
        #expect(throws: ExitCode.self) {
            try command.runVisual(.t3, recall: shippedRecall, signedForImages: { true })
        }
        #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    }
}

@Test func connectVisualRevokeWorksOnTheDefaultPathWithOrWithoutAnything() throws {
    let root = try visualFolder()
    defer { try? FileManager.default.removeItem(at: root) }
    let revoke = try ConnectCommand.parse(
        ["--client", "t3", "--visual", "--revoke", "--data-dir", root.path]
    )

    try revoke.runVisual(.t3, recall: shippedRecall)
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)

    let store = VisualRegistrations(dataDirectory: root)
    let t3 = try store.register(.t3, now: Date())
    store.recordConnection(registration: t3.id, at: Date())
    try revoke.runVisual(.t3, recall: shippedRecall)
    #expect(store.owner(of: t3.id) == nil)
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
}

@Test func connectVisualUnavailableNoteStaysTruthful() {
    #expect(ConnectCommand.unavailableNote.contains("nothing was set up"))
    #expect(!ConnectCommand.unavailableNote.contains("relay"))
}

@Test func connectVisualSetsNothingUpWithoutTheRelay() throws {
    let root = try visualFolder()
    defer { try? FileManager.default.removeItem(at: root) }
    let command = try ConnectCommand.parse(
        ["--client", "t3", "--visual", "--data-dir", root.path]
    )

    #expect(throws: (any Error).self) {
        try command.runVisual(.t3, recall: shippedRecall, relay: false)
    }
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
}

@Test func connectVisualWithTheRelayWritesOnlyTheT3Selector() throws {
    let root = try visualFolder()
    defer { try? FileManager.default.removeItem(at: root) }
    let command = try ConnectCommand.parse(
        ["--client", "t3", "--visual", "--data-dir", root.path]
    )

    try command.runVisual(.t3, recall: shippedRecall, relay: true, signedForImages: { true })
    try command.runVisual(.t3, recall: shippedRecall, relay: true, signedForImages: { true })

    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path) == ["visual-t3.json"])
    let store = VisualRegistrations(dataDirectory: root)
    let registration = try #require(try store.registration(for: .t3))
    let launch = VisualLaunch(
        recall: shippedRecall,
        dataDirectory: root,
        registration: registration
    )
    #expect(launch.arguments.first == "mcp-visual")
    #expect(!launch.arguments.contains("mcp"))
    #expect(!launch.t3Entry.contains("RECALL_"))
}

@Test func aNewSetupDoesNotGrantAutomaticImages() throws {
    let root = try visualFolder()
    defer { try? FileManager.default.removeItem(at: root) }
    try ConnectCommand.parse(["--client", "t3", "--visual", "--data-dir", root.path])
        .runVisual(.t3, recall: shippedRecall, relay: true, signedForImages: { true })
    let store = VisualRegistrations(dataDirectory: root)
    let registration = try #require(try store.registration(for: .t3))
    #expect(registration.fullAccess == nil)
    #expect(store.owner(of: registration.id) == .t3)
}

@Test func standardMCPStillListsOnlyItsTenTextTools() async throws {
    let root = try visualFolder()
    defer { try? FileManager.default.removeItem(at: root) }
    let server = MCPServer(nothingRecordedIn: root)
    let reply = try #require(
        await server.handle(Data(#"{"jsonrpc":"2.0","id":1,"method":"tools/list"}"#.utf8))
    )
    let json = try #require(try JSONSerialization.jsonObject(with: reply) as? [String: Any])
    let tools = try #require((json["result"] as? [String: Any])?["tools"] as? [[String: Any]])
    let names = tools.compactMap { $0["name"] as? String }

    #expect(names.count == 10)
    #expect(Set(names).count == names.count)
    #expect(
        Set(names) == [
            "search", "ask", "get_timeline", "get_transcript", "get_digest", "get_web_searches",
            "get_recent_activity", "get_current_context", "get_recent_errors", "get_open_threads",
        ]
    )
    #expect(!names.contains("get_screen_image"))
}

@Test func connectVisualNotesStayTruthful() {
    let note = ConnectCommand.visualNote(.t3)
    #expect(note.contains("T3 Code"))
    #expect(!note.contains("pair"))
    #expect(note.contains("Share Pictures of the Last 10 Minutes"))
    #expect(!note.contains("Allow Full Image Access"))
    #expect(ConnectCommand.revokeNote(.t3, removed: true).contains("recall-visual"))
    #expect(
        ConnectCommand.revokeNote(.claudeCode, removed: false).contains("No screen image setup")
    )
}

@Test func connectVisualRevokeRemovesOnlyItsRegistration() throws {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
        .appendingPathComponent("recall-connect-visual-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
    defer { try? FileManager.default.removeItem(at: root) }
    let store = VisualRegistrations(dataDirectory: root)
    let t3 = try store.register(.t3, now: Date())
    let claude = try store.register(.claudeCode, now: Date())
    let command = try ConnectCommand.parse(
        ["--client", "t3", "--visual", "--revoke", "--data-dir", root.path]
    )

    try command.runVisual(.t3, recall: URL(fileURLWithPath: "/nonexistent/recall"))

    #expect(store.owner(of: t3.id) == nil)
    #expect(store.owner(of: claude.id) == .claudeCode)
}

@Test func connectVisualDoesNotCreateARegistrationForAnIneligibleBuild() throws {
    let root = try visualFolder()
    defer { try? FileManager.default.removeItem(at: root) }
    let command = try ConnectCommand.parse(
        ["--client", "t3", "--visual", "--data-dir", root.path]
    )
    #expect(throws: ExitCode.self) {
        try command.runVisual(.t3, recall: shippedRecall, relay: true, signedForImages: { false })
    }
    #expect(try FileManager.default.contentsOfDirectory(atPath: root.path).isEmpty)
    #expect(ConnectCommand.unsignedNote.contains("share text"))
    #expect(ConnectCommand.unsignedNote.contains("Apple Development"))
    let store = VisualRegistrations(dataDirectory: root)
    let stored = try store.register(.t3, now: Date())
    #expect(throws: ExitCode.self) {
        try command.runVisual(.t3, recall: shippedRecall, relay: true, signedForImages: { false })
    }
    #expect(try store.registration(for: .t3) == stored)
    let revoke = try ConnectCommand.parse(
        ["--client", "t3", "--visual", "--revoke", "--data-dir", root.path]
    )
    try revoke.runVisual(
        .t3,
        recall: shippedRecall,
        signedForImages: {
            Issue.record("Removing an obsolete setup must not require signing")
            return false
        }
    )
    #expect(try store.registration(for: .t3) == nil)
}

@Test func connectVisualLeavesADifferentClaudeEntryAndRegistersNothing() throws {
    let root = try visualFolder()
    defer { try? FileManager.default.removeItem(at: root) }
    let home = root.appendingPathComponent("home")
    let data = root.appendingPathComponent("data")
    for folder in [home, data] {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
    }
    let claude = home.appendingPathComponent("claude")
    try Data("#!/bin/sh\ntouch \"$HOME/ran\"\n".utf8).write(to: claude)
    try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: claude.path)
    let config = home.appendingPathComponent(".claude.json")
    let custom = Data(#"{"mcpServers":{"recall-visual":{"command":"/mine","args":[]}}}"#.utf8)
    try custom.write(to: config)
    let command = try ConnectCommand.parse(["--visual", "--data-dir", data.path])

    #expect(throws: ExitCode.self) {
        try command.runVisual(
            .claudeCode,
            recall: shippedRecall,
            relay: true,
            path: home.path,
            environment: ["HOME": home.path],
            signedForImages: { true }
        )
    }

    #expect(try FileManager.default.contentsOfDirectory(atPath: data.path).isEmpty)
    #expect(try Data(contentsOf: config) == custom)
    #expect(!FileManager.default.fileExists(atPath: home.appendingPathComponent("ran").path))
}

@Test func replaceIsOnlyForConnectingClaude() throws {
    #expect(try ConnectCommand.parse(["--replace"]).replace)
    #expect(try ConnectCommand.parse(["--visual", "--replace"]).replace)
    #expect(try !ConnectCommand.parse([]).replace)
    for refused in [
        ["--client", "codex", "--replace"], ["--client", "t3", "--visual", "--replace"],
        ["--visual", "--revoke", "--replace"],
    ] {
        #expect(throws: (any Error).self) { try ConnectCommand.parse(refused) }
    }
}
