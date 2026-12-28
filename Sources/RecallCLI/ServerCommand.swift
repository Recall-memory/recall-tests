import ArgumentParser
import Foundation
import RecallCore
import RecallKeychain
import RecallKit
import RecallServer
import RecallStorage

struct ServerCommand: ParsableCommand {
    static let configuration = CommandConfiguration(
        commandName: "server",
        abstract: "Turn the local server on or off, run it here, or find its token.",
        subcommands: [
            OnCommand.self, OffCommand.self, RunCommand.self, TokenCommand.self,
            RotateTokenCommand.self,
        ]
    )

    struct OnCommand: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "on",
            abstract: "Turn on the local server and search page, like the switch in the menu."
        )

        @OptionGroup var data: DataOptions

        func run() throws {
            print(try AppRequests.setServer(enabled: true, dataDirectory: data.directory))
        }
    }

    struct OffCommand: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "off",
            abstract: "Turn off the local server and search page, like the switch in the menu."
        )

        @OptionGroup var data: DataOptions

        func run() throws {
            print(try AppRequests.setServer(enabled: false, dataDirectory: data.directory))
        }
    }

    struct RunCommand: AsyncParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "run",
            abstract: "Run the server in this terminal until you press Control-C."
        )

        @OptionGroup var data: DataOptions

        @Option(help: "Port on 127.0.0.1. Defaults to server.port in config.json, then 3939.")
        var port: Int?

        func run() async throws {
            let config = try ConfigFile.load(dataDirectory: data.directory)
            let chosen = try ServerSetup.port(port, config: config)
            let server = try ServerSetup.server(dataDirectory: data.directory, config: config)
            let tokenPath = ServerToken(dataDirectory: data.directory).fileURL.path
            let signals = ServerSetup.stopOnSignals(server)
            defer { withExtendedLifetime(signals) {} }
            do {
                let bound = try await server.start(port: UInt16(chosen))
                print("Listening on http://\(RecallServer.bindAddress):\(bound)")
                print("Token file: \(tokenPath)")
                print("Control-C stops.")
            } catch {
                FileHandle.standardError.write(Data("\(error)\n".utf8))
                Foundation.exit(1)
            }
            fflush(stdout)
            while true {
                try await Task.sleep(for: .seconds(3_600))
            }
        }
    }

    struct TokenCommand: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "token",
            abstract: "Print the path of the server token file (--show prints the token)."
        )

        @OptionGroup var data: DataOptions

        @Flag(help: "Print the token itself. Anyone who sees it can read your history.")
        var show = false

        func run() throws {
            let token = ServerToken(dataDirectory: data.directory)
            guard show else {
                print(token.fileURL.path)
                return
            }
            print(try token.loadOrCreate())
        }
    }

    struct RotateTokenCommand: ParsableCommand {
        static let configuration = CommandConfiguration(
            commandName: "rotate-token",
            abstract: "Replace the server token with a new random one."
        )

        @OptionGroup var data: DataOptions

        func run() throws {
            let token = ServerToken(dataDirectory: data.directory)
            try token.rotate()
            print("New token saved in \(token.fileURL.path).")
            print("Update any MCP client or script that sends the old one.")
        }
    }
}

enum ServerSetup {
    static let modelQuietLimit: Duration = .seconds(5 * 60)

    static func port(_ flag: Int?, config: RecallConfig) throws -> Int {
        let chosen = flag ?? config.server.resolvedPort
        guard ServerSettings.portRange.contains(chosen) else {
            throw ValidationError("--port must be from 1024 to 65535.")
        }
        return chosen
    }

    static func server(dataDirectory: URL, config: RecallConfig) throws -> HTTPServer {
        let queries = try queries(dataDirectory: dataDirectory)
        return HTTPServer(
            queries: queries,
            dataDirectory: dataDirectory,
            allowedOrigins: config.server.allowedOrigins ?? [],
            claudeHidden: try ConfigFile.load(dataDirectory: dataDirectory).claudeHidden
        )
    }

    static func stopOnSignals(_ server: HTTPServer) -> [any DispatchSourceSignal] {
        [SIGINT, SIGTERM].map { (number: Int32) -> any DispatchSourceSignal in
            signal(number, SIG_IGN)
            let source = DispatchSource.makeSignalSource(signal: number, queue: .global())
            source.setEventHandler {
                Task {
                    server.stop()
                    await server.deleteDecryptedFrames()
                    Foundation.exit(128 + number)
                }
            }
            source.resume()
            return source
        }
    }

    static func queries(dataDirectory: URL) throws -> RecallQueries {
        let opened = try recordedQueries(dataDirectory: dataDirectory, hidingFromClaude: false)
        guard let queries = opened else {
            let missing = MissingHistory(in: dataDirectory)
            throw ValidationError(
                "\(missing.line) Folder: \(dataDirectory.path). \(missing.advice)"
            )
        }
        return queries
    }

    static func recordedQueries(
        dataDirectory: URL,
        keyStore: KeyStore & Sendable = KeychainKeyStore(),
        hidingFromClaude: Bool = true
    ) throws -> RecallQueries? {
        let opened: RecallDatabase?
        if hidingFromClaude {
            opened = try RecallDatabase.openForClaude(in: dataDirectory, keyStore: keyStore)
        } else {
            opened = try RecallDatabase.openExisting(
                in: dataDirectory,
                keyStore: keyStore,
                upgrade: .printing
            )
        }
        guard let database = opened else {
            return nil
        }
        return queries(
            of: database,
            dataDirectory: dataDirectory,
            keyStore: keyStore,
            hidingFromClaude: hidingFromClaude
        )
    }

    static func queries(
        of database: RecallDatabase,
        dataDirectory: URL,
        keyStore: KeyStore & Sendable,
        hidingFromClaude: Bool
    ) -> RecallQueries {
        let queries = RecallQueries(
            database: database,
            searcher: ServiceSearch.installed(
                database: database,
                dataDirectory: dataDirectory,
                quietLimit: modelQuietLimit
            ),
            control: RecordingControl(dataDirectory: dataDirectory),
            dataDirectory: dataDirectory,
            mediaFiles: LazyMediaFiles(dataDirectory: dataDirectory, keyStore: keyStore)
        )
        return hidingFromClaude ? queries.followingClaudeFilter() : queries
    }
}
