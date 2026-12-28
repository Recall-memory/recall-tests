import ArgumentParser
import Foundation
import RecallKit
import Testing

@testable import RecallCLI

private let recall = URL(fileURLWithPath: "/Apps/Recall Test/recall")
private let listCall = ["mcp", "list", "--json"]
private let removeCall = ["mcp", "remove", "recall-visual"]

private let listScript = """
    if [ "$2" = list ]; then
        cat list.json
    elif [ -f fail ]; then
        exit 1
    elif [ "$2" = remove ] && [ -f after-remove.json ]; then
        cp after-remove.json list.json
    fi
    """

private func server(
    _ name: String,
    command: String,
    args: [String],
    enabled: Bool = true,
    type: String = "stdio"
) -> [String: Any] {
    [
        "name": name, "enabled": enabled,
        "transport": ["type": type, "command": command, "args": args],
    ]
}

private var ordinary: [String: Any] {
    server("recall", command: "/Elsewhere/recall", args: ["mcp"])
}

private func relay(_ launch: VisualLaunch, overrides: [String: Any] = [:]) -> [String: Any] {
    var transport: [String: Any] = [
        "type": "stdio", "command": launch.command, "args": launch.arguments,
        "env": NSNull(), "env_vars": [String](), "cwd": NSNull(),
    ]
    transport.merge(overrides) { _, value in value }
    return ["name": "recall-visual", "enabled": true, "transport": transport]
}

private struct Lab {
    let root: URL
    let data: URL
    let bin: URL

    init() throws {
        root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("recall-codex-visual-\(UUID().uuidString)")
        data = root.appendingPathComponent("It's a $test `x`; data")
        bin = root.appendingPathComponent("bin")
        try FileManager.default.createDirectory(at: data, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: bin, withIntermediateDirectories: false)
    }

    var store: VisualRegistrations { VisualRegistrations(dataDirectory: data) }
    var setup: CodexSetup { CodexSetup(recall: recall, dataDirectory: data) }

    func launch(_ registration: VisualRegistration) -> VisualLaunch {
        VisualLaunch(recall: recall, dataDirectory: data, registration: registration)
    }

    func command(_ extra: [String] = []) throws -> ConnectCommand {
        try ConnectCommand.parse(
            ["--client", "codex", "--visual", "--data-dir", data.path] + extra
        )
    }

    func codex(_ script: String = listScript) throws {
        let source = """
            #!/bin/sh
            cd "${0%/*}" || exit 1
            printf '%s\\n' "$@" >> calls
            \(script)
            """
        let executable = bin.appendingPathComponent("codex")
        try source.write(to: executable, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes(
            [.posixPermissions: 0o755],
            ofItemAtPath: executable.path
        )
    }

    func list(_ servers: [[String: Any]], afterRemove: Bool = false) throws {
        let name = afterRemove ? "after-remove.json" : "list.json"
        try JSONSerialization.data(withJSONObject: servers)
            .write(to: bin.appendingPathComponent(name))
    }

    func failing(_ fails: Bool) throws {
        let marker = bin.appendingPathComponent("fail")
        if fails {
            try Data().write(to: marker)
        } else {
            try FileManager.default.removeItem(at: marker)
        }
    }

    var calls: [String] {
        guard
            let text = try? String(
                contentsOf: bin.appendingPathComponent("calls"),
                encoding: .utf8
            )
        else { return [] }
        return Array(text.components(separatedBy: "\n").dropLast())
    }

    var savedFiles: Set<String> {
        Set((try? FileManager.default.contentsOfDirectory(atPath: data.path)) ?? [])
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }
}

enum CodexRelayConflict: CaseIterable, Sendable {
    case disabled, otherCommand, otherRegistration, otherFolder, remote, duplicate, noSelector
    case environment, forwardedNames, workingDirectory, unknownField

    func servers(_ launch: VisualLaunch) -> [[String: Any]] {
        let name = VisualLaunch.serverName
        let args = launch.arguments
        switch self {
        case .disabled:
            return [server(name, command: launch.command, args: args, enabled: false)]
        case .otherCommand:
            return [server(name, command: "/Elsewhere/recall", args: args)]
        case .otherRegistration:
            let other = Array(args.dropLast()) + [UUID().uuidString]
            return [server(name, command: launch.command, args: other)]
        case .otherFolder:
            return [
                server(
                    name,
                    command: launch.command,
                    args: ["mcp-visual", "--data-dir", "/Elsewhere"] + Array(args.suffix(2))
                )
            ]
        case .remote:
            return [server(name, command: launch.command, args: args, type: "streamable_http")]
        case .duplicate:
            return [relay(launch), relay(launch)]
        case .noSelector:
            return [server(name, command: launch.command, args: Array(args.prefix(3)))]
        case .environment:
            return [relay(launch, overrides: ["env": ["EXAMPLE": "enabled"]])]
        case .forwardedNames:
            return [relay(launch, overrides: ["env_vars": ["EXAMPLE"]])]
        case .workingDirectory:
            return [relay(launch, overrides: ["cwd": "/Other"])]
        case .unknownField:
            return [relay(launch, overrides: ["extra": true])]
        }
    }
}

@Test func codexVisualIsItsOwnClient() throws {
    #expect(VisualClientKind.codex.rawValue == "codex")
    #expect(VisualClientKind.codex.displayName == "Codex")
    #expect(try ConnectCommand.parse(["--client", "codex", "--visual"]).visualKind == .codex)
    #expect(try ConnectCommand.parse(["--client", "codex", "--visual", "--revoke"]).revoke)
    #expect(try ConnectCommand.parse(["--client", "codex"]).visualKind == nil)
    #expect(try ConnectCommand.parse(["--visual"]).visualKind == .claudeCode)

    for refused in [
        ["--client", "codex", "--revoke"],
        ["--client", "codex", "--prompt-hook"],
        ["--client", "codex", "--visual", "--prompt-hook"],
    ] {
        #expect(throws: (any Error).self) { try ConnectCommand.parse(refused) }
    }
}

@Test func codexVisualAddsTheRelayWithLiteralArgumentsOnceAndLeavesRecallAlone() throws {
    let lab = try Lab()
    defer { lab.remove() }
    try lab.codex()
    try lab.list([ordinary])
    let command = try lab.command()

    try command.runVisual(
        .codex,
        recall: recall,
        relay: true,
        path: lab.bin.path,
        signedForImages: { true }
    )

    let registration = try #require(try lab.store.registration(for: .codex))
    let launch = lab.launch(registration)
    #expect(
        launch.arguments == [
            "mcp-visual", "--data-dir", lab.data.path, "--registration",
            registration.id.uuidString,
        ]
    )
    let added = listCall + ["mcp", "add", "recall-visual", "--", recall.path] + launch.arguments
    #expect(lab.calls == added)
    #expect(lab.savedFiles == ["visual-codex.json"])

    try lab.list([ordinary, relay(launch)])
    try command.runVisual(
        .codex,
        recall: recall,
        relay: true,
        path: lab.bin.path,
        signedForImages: { true }
    )

    #expect(lab.calls == added + listCall)
    #expect(try lab.store.registration(for: .codex) == registration)
    #expect(lab.savedFiles == ["visual-codex.json"])
}

@Test func codexVisualRetriesAFailedAddWithTheSameRegistration() throws {
    let lab = try Lab()
    defer { lab.remove() }
    try lab.codex()
    try lab.list([])
    try lab.failing(true)

    #expect(throws: ValidationError.self) {
        try lab.setup.connectVisual(path: lab.bin.path, now: Date())
    }
    let registration = try #require(try lab.store.registration(for: .codex))
    try lab.failing(false)
    try lab.setup.connectVisual(path: lab.bin.path, now: Date())

    let add =
        ["mcp", "add", "recall-visual", "--", recall.path] + lab.launch(registration).arguments
    #expect(lab.calls == listCall + add + listCall + add)
    #expect(try lab.store.registration(for: .codex) == registration)
}

@Test(arguments: CodexRelayConflict.allCases)
func codexVisualRefusesAnyOtherRelayEntry(_ conflict: CodexRelayConflict) throws {
    let lab = try Lab()
    defer { lab.remove() }
    try lab.codex()
    let saved = try lab.store.register(.codex, now: Date())
    try lab.list([ordinary] + conflict.servers(lab.launch(saved)))

    #expect(throws: ValidationError.self) {
        try lab.setup.connectVisual(path: lab.bin.path, now: Date())
    }
    #expect(lab.calls == listCall)
    #expect(try lab.store.registration(for: .codex) == saved)
}

@Test func codexVisualRefusesARelayEntryWithoutARegistrationAndSavesNothing() throws {
    let lab = try Lab()
    defer { lab.remove() }
    try lab.codex()
    let stray = try lab.store.register(.codex, now: Date())
    _ = try lab.store.revoke(.codex)
    try lab.list([relay(lab.launch(stray))])

    do {
        try lab.setup.connectVisual(path: lab.bin.path, now: Date())
        Issue.record("expected a refusal")
    } catch {
        let message = ConnectCommand.message(for: error)
        #expect(message.contains("codex mcp get recall-visual"))
        #expect(message.contains("nothing was changed"))
    }
    #expect(lab.calls == listCall)
    #expect(lab.savedFiles.isEmpty)
}

@Test(arguments: [
    "exit 1",
    "echo private-output-marker",
    #"echo '[{"name":"recall-visual","note":"private-output-marker"}]'"#,
    "echo private-output-marker >&2; echo '{}'",
])
func codexVisualRefusesAnUnreadableListWithoutEchoingIt(_ script: String) throws {
    let lab = try Lab()
    defer { lab.remove() }
    try lab.codex(script)

    do {
        try lab.setup.connectVisual(path: lab.bin.path, now: Date())
        Issue.record("expected a refusal")
    } catch {
        #expect(!ConnectCommand.message(for: error).contains("private-output-marker"))
    }
    #expect(lab.calls == listCall)
    #expect(lab.savedFiles.isEmpty)
}

@Test func codexVisualNeedsTheCodexCLIAndSavesNothingWithoutIt() throws {
    let lab = try Lab()
    defer { lab.remove() }

    #expect(throws: ValidationError.self) {
        try lab.setup.connectVisual(path: lab.root.path, now: Date())
    }
    #expect(throws: ValidationError.self) {
        try lab.setup.connectVisual(path: nil, now: Date())
    }
    #expect(lab.savedFiles.isEmpty)
}

@Test func codexVisualSetsNothingUpWithoutTheRelay() throws {
    let lab = try Lab()
    defer { lab.remove() }
    try lab.codex()
    try lab.list([])

    #expect(throws: (any Error).self) {
        try lab.command().runVisual(.codex, recall: recall, relay: false, path: lab.bin.path)
    }
    #expect(lab.calls.isEmpty)
    #expect(lab.savedFiles.isEmpty)
}

@Test func codexRevokeInvalidatesTheRegistrationEvenWithoutCodex() throws {
    let lab = try Lab()
    defer { lab.remove() }
    let codex = try lab.store.register(.codex, now: Date())
    let t3 = try lab.store.register(.t3, now: Date())
    let claude = try lab.store.register(.claudeCode, now: Date())
    lab.store.recordConnection(registration: codex.id, at: Date())

    try lab.command(["--revoke"]).runVisual(.codex, recall: recall, path: lab.root.path)

    #expect(lab.store.owner(of: codex.id) == nil)
    #expect(lab.store.lastConnection(for: .codex) == nil)
    #expect(lab.store.owner(of: t3.id) == .t3)
    #expect(lab.store.owner(of: claude.id) == .claudeCode)
    #expect(lab.savedFiles == ["visual-t3.json", "visual-claude-code.json"])
    #expect(lab.setup.disconnectVisual(codex, path: lab.root.path) == .leftAlone)
    #expect(lab.setup.disconnectVisual(codex, path: nil) == .leftAlone)
}

@Test func codexRevokeRemovesTheRelayEntryOnlyWhenItProvablyMatches() throws {
    let lab = try Lab()
    defer { lab.remove() }
    try lab.codex()
    let codex = try lab.store.register(.codex, now: Date())
    let t3 = try lab.store.register(.t3, now: Date())
    try lab.list([ordinary, relay(lab.launch(codex))])
    try lab.list([ordinary], afterRemove: true)

    try lab.command(["--revoke"]).runVisual(.codex, recall: recall, path: lab.bin.path)

    #expect(lab.calls == listCall + removeCall + listCall)
    #expect(lab.store.owner(of: codex.id) == nil)
    #expect(lab.store.owner(of: t3.id) == .t3)
}

@Test(arguments: CodexRelayConflict.allCases)
func codexRevokeLeavesAnyOtherRelayEntryInPlace(_ conflict: CodexRelayConflict) throws {
    let lab = try Lab()
    defer { lab.remove() }
    try lab.codex()
    let codex = try lab.store.register(.codex, now: Date())
    try lab.list([ordinary] + conflict.servers(lab.launch(codex)))

    try lab.command(["--revoke"]).runVisual(.codex, recall: recall, path: lab.bin.path)

    #expect(lab.calls == listCall)
    #expect(lab.store.owner(of: codex.id) == nil)
}

@Test func codexRevokeReportsWhatItDidWithCodexSettings() throws {
    let lab = try Lab()
    defer { lab.remove() }
    try lab.codex()
    let codex = try lab.store.register(.codex, now: Date())
    _ = try lab.store.revoke(.codex)

    try lab.list([ordinary])
    #expect(lab.setup.disconnectVisual(codex, path: lab.bin.path) == .notListed)
    try lab.list([ordinary, relay(lab.launch(codex))])
    #expect(lab.setup.disconnectVisual(nil, path: lab.bin.path) == .leftAlone)
    try lab.failing(true)
    #expect(lab.setup.disconnectVisual(codex, path: lab.bin.path) == .leftAlone)
    try lab.failing(false)
    #expect(lab.setup.disconnectVisual(codex, path: lab.bin.path) == .leftAlone)
    try lab.list([ordinary], afterRemove: true)
    #expect(lab.setup.disconnectVisual(codex, path: lab.bin.path) == .removed)
    let removal = listCall + removeCall + listCall
    #expect(lab.calls == listCall + listCall + listCall + removeCall + removal + removal)
}

@Test func codexVisualNotesExplainTextAccessReviewAndCleanup() {
    let note = ConnectCommand.visualNote(.codex)
    #expect(note.contains("Codex"))
    #expect(note.contains("text tools"))
    #expect(note.contains("transcripts"))
    #expect(!note.contains("pair"))
    #expect(note.contains("Share Pictures of the Last 10 Minutes"))
    #expect(!note.contains("Allow Full Image Access"))
    #expect(!ConnectCommand.visualNote(.t3).contains("text tools"))
    #expect(ConnectCommand.revokeNote(.codex, removed: true).contains("Codex screen image"))
    #expect(ConnectCommand.revokeNote(.codex, removed: false).contains("No screen image setup"))

    let leftAlone = ConnectCommand.codexCleanupNote(.leftAlone)
    #expect(leftAlone.contains("codex mcp get recall-visual"))
    #expect(leftAlone.contains("codex mcp remove recall-visual"))
    #expect(ConnectCommand.codexCleanupNote(.removed).contains("Removed recall-visual"))
    #expect(!ConnectCommand.codexCleanupNote(.notListed).contains("codex mcp remove"))
}

@Test func codexVisualUnsignedSetupDoesNotTouchTheClientOrData() throws {
    let lab = try Lab()
    defer { lab.remove() }
    try lab.codex()
    try lab.list([ordinary])
    #expect(throws: ExitCode.self) {
        try lab.command().runVisual(
            .codex,
            recall: recall,
            relay: true,
            path: lab.bin.path,
            signedForImages: { false }
        )
    }
    #expect(lab.calls.isEmpty)
    #expect(lab.savedFiles.isEmpty)
}
