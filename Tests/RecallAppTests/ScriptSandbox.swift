import Foundation
import RecallProcessTestSupport
import Testing

struct ScriptSandbox {
    static let repoRoot = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .deletingLastPathComponent()

    static let usualKeychainService = "io.github.harsha0912.recall"
    static let testKeychainService = "io.github.harsha0912.recall.script-tests"

    let root: URL
    var home: URL { root.appendingPathComponent("home") }
    var prefix: URL { root.appendingPathComponent("Applications") }
    var binDir: URL { root.appendingPathComponent("bin") }
    var dataDir: URL { root.appendingPathComponent("data") }
    var fakeApp: URL { root.appendingPathComponent("build/Recall.app") }
    var installedApp: URL { prefix.appendingPathComponent("Recall.app") }
    var link: URL { binDir.appendingPathComponent("recall") }
    var callLog: URL { root.appendingPathComponent("calls.log") }
    private var fakeTools: URL { root.appendingPathComponent("fake-tools") }

    init() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("recall-script-tests-\(UUID().uuidString)")
        try makeFakeApp()
        try addFakeTool(
            "bash-env",
            """
            kill() { return 1; }
            stopped() {
                echo "stopped $*" >> "$FAKE_CALL_LOG"
                echo "stopped $*" >&2
                exit 97
            }
            rm() {
                local word
                for word in "$@"; do
                    case "$word" in
                    -*) ;;
                    */../* | */..) stopped rm "$@" ;;
                    "\(root.path)"/*) ;;
                    *) stopped rm "$@" ;;
                    esac
                done
                [[ -z "${FAKE_FILES_THAT_STAY:-}" ]] || return 1
                command rm "$@"
            }
            rmdir() {
                case "$1" in
                */../* | */..) stopped rmdir "$@" ;;
                "\(root.path)"/*) command rmdir "$@" ;;
                *) stopped rmdir "$@" ;;
                esac
            }
            security() {
                if [[ -z "${FAKE_KEYCHAIN_HAS_USUAL_KEYS:-}" ]]; then
                    case " $* " in
                    *" \(Self.usualKeychainService) "*) stopped security "$@" ;;
                    esac
                fi
                "\(fakeTools.path)/security" "$@"
            }

            """
        )
        try addFakeTool("pgrep", "#!/bin/sh\nexit 1\n")
        try addFakeTool("lsof", "#!/bin/sh\nexit 1\n")
        for name in ["open", "osascript"] {
            try addFakeTool(name, "#!/bin/sh\necho \(name) >> \"$FAKE_CALL_LOG\"\nexit 1\n")
        }
        try addFakeTool(
            "codesign",
            """
            #!/bin/sh
            if [ "$1" = "--verify" ]; then
                [ "$2" = "--deep" ] && [ "$3" = "--strict" ] && [ -f "$4/signature" ] && [ ! -f "$4/invalid" ]
            elif [ -f "$2/signature" ]; then
                cat "$2/signature" >&2
            else
                echo "$2: code object is not signed at all" >&2
                exit 1
            fi
            """
        )
        try writeExecutable(
            fakeTools.appendingPathComponent("security"),
            """
            #!/bin/sh
            echo "security $*" >> "$FAKE_CALL_LOG"
            [ "$1" != find-generic-password ] || exit 44

            """
        )
        try FileManager.default.createDirectory(at: home, withIntermediateDirectories: true)
    }

    func remove() {
        try? FileManager.default.removeItem(at: root)
    }

    func run(
        _ script: String,
        _ arguments: [String],
        keychainService: String? = testKeychainService,
        dataDirectory: String? = nil,
        changing: [String: String?] = [:],
        inTerminal: Bool = false
    ) async throws -> (status: Int32, output: String) {
        let scriptPath = Self.repoRoot.appendingPathComponent("scripts/\(script)").path
        return try await run(
            [scriptPath] + arguments,
            environment(keychainService, dataDirectory, changing),
            inTerminal: inTerminal
        )
    }

    private func environment(
        _ keychainService: String?,
        _ dataDirectory: String?,
        _ changing: [String: String?]
    ) -> [String: String] {
        var environment = [
            "HOME": home.path,
            "BASH_ENV": fakeTools.appendingPathComponent("bash-env").path,
            "PATH": "\(fakeTools.path):/usr/bin:/bin:/usr/sbin:/sbin",
            "RECALL_DATA_DIR": dataDirectory ?? dataDir.path,
            "FAKE_CALL_LOG": callLog.path,
        ]
        environment["RECALL_KEYCHAIN_SERVICE"] = keychainService
        for (name, value) in changing {
            environment[name] = value
        }
        return environment
    }

    func provesItIsMadeUp(
        usualFolder: String,
        keychainService: String?,
        changing: [String: String?]
    ) async throws -> Bool {
        let call = "made-up-call-\(UUID().uuidString)"
        let line = """
            [[ "$(type -t security)" == function && "$(type -P security)" == "$1" ]] || exit 1
            security "$2" || exit 1
            root="$(cd "$3" && pwd -P)" || exit 1
            [[ "$root" == */recall-script-tests-* ]] || exit 1
            for folder in "$HOME" "${RECALL_DATA_DIR:-$HOME/$4}"; do
                folder="$(cd "$folder" && pwd -P)" || exit 1
                [[ "$folder" == "$root"/* ]] || exit 1
            done
            echo proven
            """
        let fake = fakeTools.appendingPathComponent("security").path
        let result = try await run(
            [try saved(line), fake, call, root.path, usualFolder],
            environment(keychainService, nil, changing),
            inTerminal: false
        )
        return result.status == 0 && result.output == "proven\n"
            && calls().contains("security \(call)")
    }

    private func saved(_ line: String) throws -> String {
        let file = root.appendingPathComponent("line-\(UUID().uuidString).sh")
        try writeExecutable(file, line + "\n")
        return file.path
    }

    func takeAwayTheMadeUpKeychain() throws {
        try FileManager.default.removeItem(at: fakeTools.appendingPathComponent("security"))
    }

    func runLine(_ line: String) async throws -> (status: Int32, output: String) {
        let environment = [
            "HOME": home.path,
            "BASH_ENV": fakeTools.appendingPathComponent("bash-env").path,
            "PATH": "\(fakeTools.path):/usr/bin:/bin:/usr/sbin:/sbin",
            "FAKE_CALL_LOG": callLog.path,
        ]
        return try await run([try saved(line)], environment, inTerminal: false)
    }

    private func run(
        _ arguments: [String],
        _ environment: [String: String],
        inTerminal: Bool
    ) async throws -> (status: Int32, output: String) {
        let command = ["/bin/bash"] + arguments
        let words = inTerminal ? ["/usr/bin/script", "-q", "/dev/null"] + command : command
        let result = try await runProcess(
            URL(fileURLWithPath: words[0]),
            Array(words.dropFirst()),
            environment: environment
        )
        return (result.status, result.output)
    }

    func install(_ extra: [String] = []) async throws -> (status: Int32, output: String) {
        try await run(
            "install.sh",
            ["--app", fakeApp.path, "--prefix", prefix.path, "--bin-dir", binDir.path] + extra
        )
    }

    func uninstall(
        _ extra: [String] = [],
        keychainService: String? = testKeychainService,
        dataDirectory: String? = nil,
        changing: [String: String?] = [:],
        inTerminal: Bool = false
    ) async throws -> (status: Int32, output: String) {
        let result = try await run(
            "uninstall.sh",
            ["--prefix", prefix.path, "--bin-dir", binDir.path] + extra,
            keychainService: keychainService,
            dataDirectory: dataDirectory,
            changing: changing,
            inTerminal: inTerminal
        )
        #expect(!calls().contains { $0.hasPrefix("stopped ") }, "\(result.output)")
        return result
    }

    func addFakeTool(_ name: String, _ text: String) throws {
        try writeExecutable(fakeTools.appendingPathComponent(name), text)
    }

    private var keychain: URL { root.appendingPathComponent("keychain") }

    @discardableResult
    func makeHistory(in folder: URL) throws -> URL {
        let files = FileManager.default
        let day = folder.appendingPathComponent("media/audio/2026-01-02")
        try files.createDirectory(at: day, withIntermediateDirectories: true)
        try Data([1]).write(to: day.appendingPathComponent("made-up.m4a.enc"))
        try Data([1]).write(to: folder.appendingPathComponent("recall.db-keys.lock"))
        let database = folder.appendingPathComponent("recall.db")
        try Data([1]).write(to: database)
        return database
    }

    func keepKeychainItems(_ accounts: [String], refusing refused: String = "none") throws {
        try Data(accounts.map { $0 + "\n" }.joined().utf8).write(to: keychain)
        try addFakeTool(
            "security",
            """
            #!/bin/sh
            echo "security $*" >> "$FAKE_CALL_LOG"
            items="\(keychain.path)"
            case "$1" in
            find-generic-password)
                account="$(head -n 1 "$items")"
                [ -n "$account" ] || exit 44
                printf 'attributes:\\n    "acct"<blob>="%s"\\n    "svce"<blob>="%s"\\n' "$account" "$3"
                ;;
            delete-generic-password)
                [ "$5" != "\(refused)" ] || exit 51
                grep -qxF -- "$5" "$items" || exit 44
                grep -vxF -- "$5" "$items" > "$items.new"
                mv "$items.new" "$items"
                ;;
            esac

            """
        )
    }

    func keychainItems() -> [String] {
        let text = (try? String(contentsOf: keychain, encoding: .utf8)) ?? ""
        return text.split(separator: "\n").map(String.init)
    }

    func calls() -> [String] {
        let text = (try? String(contentsOf: callLog, encoding: .utf8)) ?? ""
        return text.split(separator: "\n").map(String.init)
    }

    func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    private func makeFakeApp() throws {
        let macOS = fakeApp.appendingPathComponent("Contents/MacOS")
        try FileManager.default.createDirectory(at: macOS, withIntermediateDirectories: true)
        try PropertyListSerialization.data(
            fromPropertyList: [String: String](),
            format: .xml,
            options: 0
        )
        .write(to: fakeApp.appendingPathComponent("Contents/Info.plist"))
        try writeExecutable(macOS.appendingPathComponent("RecallApp"), "#!/bin/sh\nexit 0\n")
        try writeExecutable(
            macOS.appendingPathComponent("recall"),
            "#!/bin/sh\necho \"recall $*\" >> \"$FAKE_CALL_LOG\"\necho \"fake recall $*\"\n"
        )
    }

    private func writeExecutable(_ url: URL, _ text: String) throws {
        try FileManager.default.createDirectory(
            at: url.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try text.write(to: url, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: url.path)
    }
}
