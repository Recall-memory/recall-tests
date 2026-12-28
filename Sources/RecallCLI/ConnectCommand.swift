import ArgumentParser
import Foundation
import RecallKit

struct ConnectCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "connect",
        abstract: "Add Recall as an MCP server for Claude Code or Codex."
            + " With --visual, set up screen images for Claude Code, T3 Code or Codex."
    )

    enum Client: String, ExpressibleByArgument {
        case claude, codex, t3
    }

    @Option(help: "Assistant to connect. Its model may receive private Recall results.")
    var client: Client = .claude

    @Flag(
        help: ArgumentHelp(
            "Also add a Claude Code UserPromptSubmit hook that adds up to 3 screen hits to "
                + "a prompt that clearly asks about something you saw. Off unless given."
        )
    )
    var promptHook = false

    @Flag(
        help: ArgumentHelp(
            "Set up Recall's screen image relay for Claude Code, T3 Code or Codex instead. "
                + "It gets pictures only from a range you share in Recall's menu. "
                + "Codex setup is user-wide and includes text history without image review."
        )
    )
    var visual = false

    @Flag(
        help: ArgumentHelp(
            "With --visual, remove the screen image setup and refuse its sessions. "
                + "This also removes Recall's own recall-visual entry from Claude Code, or the "
                + "matching one and its tool settings from Codex. Other entries are left alone."
        )
    )
    var revoke = false

    @Flag(
        help: ArgumentHelp(
            "Replace a different Recall entry that Claude Code already has. "
                + "Without this, Recall shows what is there and leaves that entry alone."
        )
    )
    var replace = false

    @OptionGroup var data: DataOptions

    func validate() throws {
        if replace, client != .claude || revoke {
            throw ValidationError("--replace works only when connecting --client claude.")
        }
        if promptHook, visual {
            throw ValidationError("--prompt-hook does not apply to --visual.")
        }
        if promptHook, client != .claude {
            throw ValidationError("--prompt-hook works only with --client claude.")
        }
        if client == .t3, !visual {
            throw ValidationError("--client t3 works only with --visual.")
        }
        if revoke, !visual {
            throw ValidationError("--revoke works only with --visual.")
        }
    }

    var visualKind: VisualClientKind? {
        guard visual else { return nil }
        switch client {
        case .claude: return .claudeCode
        case .t3: return .t3
        case .codex: return .codex
        }
    }

    func run() throws {
        guard let recall = Self.recall(beside: Bundle.main.executableURL) else {
            print("Could not find this recall's own path.")
            throw ExitCode.failure
        }
        if let kind = visualKind {
            try runVisual(kind, recall: recall)
            return
        }
        if !Self.isInsideApp(recall) {
            let assistant = client == .claude ? "Claude" : "Codex"
            print(
                "Note: \(recall.path) is not the recall inside Recall.app, so \(assistant) may get"
            )
            print("a Keychain prompt. Run Recall.app's own recall to connect that one instead.")
        }
        let path = ProcessInfo.processInfo.environment["PATH"]
        if client == .codex {
            let setup = CodexSetup(recall: recall, dataDirectory: data.directory)
            try setup.connect(path: path)
            print("Recall is configured. Start a new Codex session to use it.")
            return
        }
        try connectClaude(recall: recall)
    }

    func connectClaude(
        recall: URL,
        environment: [String: String] = ProcessInfo.processInfo.environment,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) throws {
        let setup = ClaudeSetup(recall: recall, dataDirectory: data.directory)
        guard let claude = Self.findClaude(path: environment["PATH"]) else {
            print("Claude Code's `claude` command is not on your PATH. Install Claude Code,")
            print("or run this yourself:")
            print(setup.command)
            throw ExitCode.failure
        }
        fflush(stdout)
        let settings = ClaudeSetup.settingsFile(home: home, environment: environment)
        let result = setup.connect(
            using: claude,
            environment: environment,
            mayReplace: mayReplace
        )
        switch result {
        case .different, .unreadable:
            turnOffPromptHook(in: settings)
        case .added, .alreadyConnected, .failed, .restored, .lost:
            break
        }
        try Self.report(result, name: ClaudeSetup.serverName, command: setup.command)
        do {
            try setup.installHook(in: settings, promptHook: promptHook)
            print("Added a SessionStart hook to \(settings.path), so each new session starts")
            print("with a short note of what you were doing.")
            print(Self.promptHookNote(promptHook))
        } catch {
            print("Could not add the hooks to \(settings.path): \(error)")
            print("The MCP tools still work.")
        }
        print("Done. Start a new Claude Code session and ask it what you worked on today.")
        print("Then `recall status --claude` shows whether it asked Recall.")
    }

    func runVisual(
        _ kind: VisualClientKind,
        recall: URL,
        relay: Bool = Self.relayAvailable,
        path: String? = ProcessInfo.processInfo.environment["PATH"],
        environment: [String: String] = ProcessInfo.processInfo.environment,
        signedForImages: () -> Bool = { (try? PeerPolicy.recall()) != nil }
    ) throws {
        let store = VisualRegistrations(dataDirectory: data.directory)
        let codex = CodexSetup(recall: recall, dataDirectory: data.directory)
        if revoke {
            let removed = try store.revoke(kind)
            print(Self.revokeNote(kind, removed: removed != nil))
            switch kind {
            case .t3:
                break
            case .claudeCode:
                let cleanup = VisualLaunch.disconnectClaude(
                    using: Self.findClaude(path: path),
                    recall: recall,
                    dataDirectory: data.directory,
                    environment: environment
                )
                print(Self.claudeCleanupNote(cleanup))
            case .codex:
                print(Self.codexCleanupNote(codex.disconnectVisual(removed, path: path)))
            }
            return
        }
        guard relay else {
            print(Self.unavailableNote)
            throw ExitCode.failure
        }
        guard signedForImages() else {
            print(Self.unsignedNote)
            throw ExitCode.failure
        }
        if !Self.isInsideApp(recall) {
            print("Note: \(recall.path) is not the recall inside Recall.app. Recall refuses")
            print("screen image sessions from any other copy.")
        }
        func registeredLaunch() throws -> VisualLaunch {
            VisualLaunch(
                recall: recall,
                dataDirectory: data.directory,
                registration: try store.register(kind, now: Date())
            )
        }
        func isRecallEntry(_ entry: ClaudeEntry) -> Bool {
            VisualLaunch.isRecallEntry(entry, recall: recall, dataDirectory: data.directory)
        }
        switch kind {
        case .t3:
            let entry = try registeredLaunch().t3Entry
            print("Add this MCP server in T3 Code, scoped to one project:")
            print(entry)
        case .claudeCode:
            let claude = Self.findClaude(path: path)
            if claude != nil, !replace, try store.registration(for: kind) == nil {
                try Self.requireNoEntry(
                    named: VisualLaunch.serverName,
                    environment: environment,
                    except: isRecallEntry
                )
            }
            let launch = try registeredLaunch()
            guard let claude else {
                print("Claude Code's `claude` command is not on your PATH. Run this yourself:")
                print(launch.claudeCommand)
                throw ExitCode.failure
            }
            fflush(stdout)
            try Self.report(
                launch.connectClaude(
                    using: claude,
                    environment: environment,
                    mayReplace: { isRecallEntry($0) || mayReplace($0) }
                ),
                name: VisualLaunch.serverName,
                command: launch.claudeCommand
            )
        case .codex:
            try codex.connectVisual(path: path, now: Date())
        }
        print(Self.visualNote(kind))
    }

    private func mayReplace(_ entry: ClaudeEntry) -> Bool {
        guard replace else { return false }
        print("Replacing the old entry. \(entry.summary) A copy stays next to Claude Code’s")
        print("settings until the new one is confirmed.")
        fflush(stdout)
        return true
    }

    private func turnOffPromptHook(in settings: URL) {
        guard !promptHook else {
            print("The prompt hook wasn’t added.")
            return
        }
        do {
            guard try ClaudeSetup.removePromptHook(in: settings) else { return }
            print("Turned off the Recall prompt hook in \(settings.path).")
        } catch {
            print("Could not check the Recall prompt hook in \(settings.path): \(error)")
        }
    }

    static func requireNoEntry(
        named name: String,
        environment: [String: String],
        except isAllowed: (ClaudeEntry) -> Bool
    ) throws {
        let found: ClaudeConnection
        do {
            guard let entry = try ClaudeEntry.saved(name, environment: environment),
                !isAllowed(entry)
            else { return }
            found = .different(entry)
        } catch {
            found = .unreadable
        }
        try report(found, name: name, command: "")
    }

    static func report(_ result: ClaudeConnection, name: String, command: String) throws {
        print(connectionNote(result, name: name, command: command))
        switch result {
        case .added, .alreadyConnected: return
        case .different, .unreadable: throw ExitCode.failure
        case .failed(let status), .restored(let status, _), .lost(let status, _):
            throw ExitCode(status == 0 ? 1 : status)
        }
    }

    static func connectionNote(_ result: ClaudeConnection, name: String, command: String)
        -> String
    {
        switch result {
        case .added:
            return "Ran: \(command)"
        case .alreadyConnected:
            return "Claude Code already has this \(name) entry, so it was left as it is."
        case .different(let entry):
            return "Claude Code already has a different \(name) entry, so it was left alone. "
                + "\(entry.summary)\nReview it with `claude mcp get \(name)`. "
                + "To replace it, run this again with --replace."
        case .unreadable:
            return "Recall couldn’t read Claude Code’s settings to check for a \(name) entry, "
                + "so it was left alone. Run `claude mcp get \(name)` to see what is wrong."
        case .failed:
            return "Claude Code couldn’t add the \(name) entry. Any message from it is above."
        case .restored(_, let copy):
            guard let copy else {
                return "The \(name) entry couldn’t be replaced, so your old one is still there."
            }
            return "Claude Code’s \(name) entry isn’t the one Recall asked for. "
                + "Your old one is saved in \(copy.path)."
        case .lost(_, let copy):
            return "Recall couldn’t confirm that Claude Code has a \(name) entry now. "
                + "Your old entry is saved in \(copy.path). If it’s missing, put it back with:\n"
                + ClaudeConnection.restoreCommand(name: name, copy: copy)
        }
    }

    static let unsignedNote =
        "This copy can share text, but its signature does not support screen images. "
        + "For images, build Recall with an Apple Development identity and run the command "
        + "inside that app. No setup was changed."

    static let unavailableNote =
        "Screen images aren't available in this copy of Recall yet, so nothing was set up. "
        + "Your other AI app settings are unchanged."

    static func visualNote(_ kind: VisualClientKind) -> String {
        let note =
            "Pictures stay off until you turn on Let AI apps see pictures in Recall. "
            + "\(kind.displayName) then gets them only after you choose Share Pictures of the Last "
            + "10 Minutes in Recall's menu and confirm. They show your whole screen."
        switch kind {
        case .claudeCode, .t3:
            return note
        case .codex:
            return "Start a new Codex session to use it. " + note + " "
                + VisualLaunch.codexTextAccess
        }
    }

    static func revokeNote(_ kind: VisualClientKind, removed: Bool) -> String {
        guard removed else { return "No screen image setup for \(kind.displayName) was found." }
        switch kind {
        case .t3:
            return
                "Removed. Recall now refuses T3 Code screen image sessions, including open sessions. Also remove the \(VisualLaunch.serverName) server from T3 Code's MCP settings."
        case .claudeCode:
            return
                "Removed. Recall now refuses Claude Code screen image sessions, including open sessions."
        case .codex:
            return
                "Removed. Recall now refuses Codex screen image sessions, including open sessions."
        }
    }

    static func codexCleanupNote(_ cleanup: CodexSetup.VisualCleanup) -> String {
        let name = VisualLaunch.serverName
        switch cleanup {
        case .removed:
            return "Removed \(name) from Codex."
        case .notListed:
            return "Codex lists no \(name) server."
        case .leftAlone:
            return "Recall couldn’t confirm removal from Codex. Check `codex mcp get \(name)`. "
                + "Only if it belongs to this setup, run `codex mcp remove \(name)`."
        }
    }

    static var relayAvailable: Bool {
        RecallCommand.configuration.subcommands.contains {
            $0.configuration.commandName == VisualLaunch.subcommand.first
        }
    }

    static func claudeCleanupNote(_ cleanup: ClaudeRemoval) -> String {
        let name = VisualLaunch.serverName
        let removal = "`claude mcp remove --scope user \(name)`"
        switch cleanup {
        case .removed:
            return "Removed \(name) from Claude Code."
        case .notListed:
            return "Claude Code has no \(name) entry for your user."
        case .different(let entry):
            return "Claude Code’s \(name) entry isn’t one this Recall set up, so it was left "
                + "alone. \(entry.summary) Run \(removal) only if you no longer need it."
        case .unreadable:
            return "Recall couldn’t read Claude Code’s settings, so any \(name) entry was left "
                + "alone. Check it with `claude mcp get \(name)`."
        case .failed:
            return "Recall couldn’t remove its \(name) entry from Claude Code. Run \(removal)."
        }
    }

    static func promptHookNote(_ added: Bool) -> String {
        if added {
            return "Added a UserPromptSubmit hook that adds up to 3 screen hits to a prompt "
                + "that clearly asks about something you saw. Run `recall connect` without "
                + "--prompt-hook to remove it."
        }
        return "The Recall prompt hook is off. Add --prompt-hook to turn it on."
    }

    static func findClaude(path: String?) -> URL? {
        ClaudeSetup.findClaude(in: (path ?? "").split(separator: ":").map(String.init))
    }

    static func recall(beside executable: URL?) -> URL? {
        executable.map {
            $0.resolvingSymlinksInPath()
                .deletingLastPathComponent()
                .appendingPathComponent("recall")
        }
    }

    static func isInsideApp(_ recall: URL) -> Bool {
        recall.path.hasSuffix(".app/Contents/MacOS/recall")
    }
}
