import ArgumentParser
import RecallCore
import RecallStorage

@main
struct RecallCommand: AsyncParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "recall",
        abstract: "Search what you have seen and heard on this Mac.",
        version: RecallVersion.current,
        subcommands: [
            SearchCommand.self,
            ContextCommand.self,
            HookCommand.self,
            IndexCommand.self,
            CaptureCommand.self,
            StatusCommand.self,
            PauseCommand.self,
            ResumeCommand.self,
            CallModeCommand.self,
            DeleteCommand.self,
            ProofCommand.self,
            RetentionCommand.self,
            AudioCommand.self,
            TranscribeCommand.self,
            TranscriptCommand.self,
            PinsCommand.self,
            ConfigCommand.self,
            PermissionsCommand.self,
            LoginItemCommand.self,
            QuitCommand.self,
            ServerCommand.self,
            UICommand.self,
            MCPCommand.self,
            MCPVisualCommand.self,
            ConnectCommand.self,
            VisualCommand.self,
            FeedbackCommand.self,
            FrameCommand.self,
            DebugCommand.self,
            UpdateCommand.self,
            UpdateNowCommand.self,
            UpdateGuardCommand.self,
            VersionCommand.self,
        ]
    )

    static func main() async {
        if let hint = CommandHint.afterFailing(Array(CommandLine.arguments.dropFirst())) {
            exit(withError: ValidationError(hint))
        }
        await main(nil)
    }
}

struct VersionCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "version",
        abstract: "Print the Recall version."
    )

    @Flag(help: .hidden) var schema = false

    func run() {
        print(schema ? String(Schema.latestVersion) : RecallVersion.current)
    }
}
