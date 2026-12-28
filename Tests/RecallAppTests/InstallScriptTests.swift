import Foundation
import RecallProcessTestSupport
import Testing

private let scripts = ["install.sh", "uninstall.sh", "lib/app-process.sh", "build-app.sh"]

private let shellcheck = ["/opt/homebrew/bin/shellcheck", "/usr/local/bin/shellcheck"]
    .first { FileManager.default.isExecutableFile(atPath: $0) }

private let isGitHubsMac =
    ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true"
    && ProcessInfo.processInfo.environment["RUNNER_ENVIRONMENT"] == "github-hosted"

private func runTool(_ path: String, _ arguments: [String]) async throws -> Int32 {
    let result = try await runProcess(
        URL(fileURLWithPath: path),
        arguments,
        folder: ScriptSandbox.repoRoot
    )
    if !result.output.isEmpty { print(result.output) }
    return result.status
}

@Test(arguments: scripts)
func scriptHasValidBashSyntax(script: String) async throws {
    #expect(try await runTool("/bin/bash", ["-n", "scripts/\(script)"]) == 0)
}

@Test(.enabled(if: shellcheck != nil, "shellcheck is not installed"))
func scriptsPassShellcheck() async throws {
    let paths = scripts.map { "scripts/\($0)" }
    #expect(try await runTool(shellcheck ?? "", ["-x"] + paths) == 0)
}

@Test func installRejectsVerificationBuildBeforeProbingOrReplacing() async throws {
    let sandbox = try ScriptSandbox()
    defer { sandbox.remove() }
    try PropertyListSerialization.data(
        fromPropertyList: ["RecallVerificationOnly": true],
        format: .binary,
        options: 0
    ).write(to: sandbox.fakeApp.appendingPathComponent("Contents/Info.plist"))
    try sandbox.addFakeTool("pgrep", "#!/bin/sh\necho probe >> \"$FAKE_CALL_LOG\"\nexit 1\n")
    let result = try await sandbox.install(["--force", "--allow-signature-downgrade"])
    #expect(result.status != 0)
    #expect(result.output.contains("verification-only"))
    #expect(sandbox.calls().isEmpty)
    #expect(!sandbox.exists(sandbox.installedApp))
}

@Test(arguments: [
    "upgrade", "force", "running", "cli", "unknown", "team", "older", "same", "marked", "invalid",
    "link", "alias", "mapped", "warning", "schema", "appRequirement", "cliRequirement",
    "cliSignature", "sameSchema", "recover", "recoverReversed", "recoverShort", "recoverWrong",
    "recoverOlder", "recoverNewer", "recoverActive", "recoverMarked", "recoverForce",
    "recoverLaunch", "recoverMixed", "recoverSame",
])
func attendedUpgradePreservesTheStoppedSignedInstall(scenario: String) async throws {
    let sandbox = try ScriptSandbox()
    defer { sandbox.remove() }
    try sandbox.addFakeTool(
        "codesign",
        """
        #!/bin/sh
        for target do :; done
        bundle="${target%/Contents/MacOS/recall}"
        if [ "$1" = "--verify" ]; then
            [ "$2" = "--deep" ] && [ "$3" = "--strict" ] && [ ! -f "$bundle/invalid" ] || exit 1
            [ "$target" = "$bundle" ] || [ ! -f "$bundle/cliSignature" ] || exit 1
            exit 0
        fi
        cat "$bundle/signature" >&2 || exit 1
        echo "Identifier=io.github.harsha0912.recall" >&2
        requirement=appRequirement
        if [ "$target" != "$bundle" ]; then requirement=cliRequirement; fi
        if [ -f "$bundle/$requirement" ]; then requirement=changed; fi
        echo "designated => $requirement" >&2
        """
    )
    try sandbox.addFakeTool("lsof", "#!/bin/sh\nexit 1\n")
    let recovery = scenario.hasPrefix("recover")
    func stamp(_ schema: Int, _ revision: String, _ team: String) throws {
        var fields: [String: Any] = [
            "CFBundleIdentifier": "io.github.harsha0912.recall",
            "RecallRevision": String(repeating: revision, count: 40),
            "RecallSchemaVersion": schema,
        ]
        if scenario == "schema" && revision == "b" { fields["RecallSchemaVersion"] = "3" }
        if scenario == "marked" && revision == "b" {
            fields["RecallVerificationRevision"] = fields["RecallRevision"]
        }
        if scenario == "recoverMarked" && revision == "b" {
            fields["RecallVerificationOnly"] = true
        }
        try PropertyListSerialization.data(fromPropertyList: fields, format: .binary, options: 0)
            .write(to: sandbox.fakeApp.appendingPathComponent("Contents/Info.plist"))
        try Data("Authority=Test\nTeamIdentifier=\(team)\n".utf8)
            .write(to: sandbox.fakeApp.appendingPathComponent("signature"))
    }
    try stamp(2, "a", "AAAAAAAAAA")
    try #require(try await sandbox.install().status == 0)
    let marker = sandbox.installedApp.appendingPathComponent("original")
    try Data().write(to: marker)
    let schema: Int
    switch scenario {
    case "older", "recoverOlder": schema = 1
    case "recoverNewer": schema = 3
    default: schema = recovery || scenario == "sameSchema" ? 2 : 3
    }
    try stamp(
        schema,
        scenario == "same" || scenario == "recoverSame" ? "a" : "b",
        scenario == "team" ? "BBBBBBBBBB" : "AAAAAAAAAA"
    )
    switch scenario {
    case "alias":
        try sandbox.addFakeTool("pgrep", "#!/bin/sh\n[ \"$1\" = -u ] || exit 1\necho 999999901\n")
    case "mapped", "recoverActive":
        try sandbox.addFakeTool(
            "lsof",
            "#!/bin/sh\ncase \"$*\" in *MacOS/RecallApp*MacOS/recall) echo p999999901 ;; *) exit 1 ;; esac\n"
        )
    case "warning": try sandbox.addFakeTool("lsof", "#!/bin/sh\necho uncertain >&2\nexit 1\n")
    case "appRequirement", "cliRequirement", "cliSignature":
        try Data().write(to: sandbox.fakeApp.appendingPathComponent(scenario))
    case "running": try sandbox.addFakeTool("pgrep", "#!/bin/sh\necho 999999901\n")
    case "cli":
        try sandbox.addFakeTool(
            "pgrep",
            "#!/bin/sh\ncase \"$*\" in *MacOS/recall*) echo 999999901 ;; *) exit 1 ;; esac\n"
        )
    case "unknown": try sandbox.addFakeTool("pgrep", "#!/bin/sh\nexit 2\n")
    case "invalid": try Data().write(to: sandbox.installedApp.appendingPathComponent("invalid"))
    case "link": try FileManager.default.removeItem(at: sandbox.link)
    default: break
    }
    var options = ["--attended-upgrade"]
    if scenario == "sameSchema" { options = [] }
    if scenario == "force" { options = ["--force"] }
    if recovery {
        let current = String(repeating: "a", count: 40)
        let standby = String(repeating: "b", count: 40)
        options = ["--attended-recovery", current, standby]
        switch scenario {
        case "recoverReversed": options.swapAt(1, 2)
        case "recoverShort": options[1] = String(current.prefix(8))
        case "recoverWrong": options[2] = String(repeating: "c", count: 40)
        case "recoverSame": options[2] = current
        case "recoverForce": options.append("--force")
        case "recoverLaunch": options.append("--launch")
        case "recoverMixed": options.append("--attended-upgrade")
        default: break
        }
    }
    let result = try await sandbox.install(options)
    if scenario == "sameSchema" {
        #expect(result.status == 0)
        #expect(sandbox.calls() == ["recall permissions", "recall permissions"])
        return
    }
    #expect(sandbox.calls() == ["recall permissions"])
    if scenario == "upgrade" || scenario == "recover" {
        try #require(result.status == 0, "\(result.output)")
        #expect(!sandbox.exists(marker))
        let contents = try FileManager.default.contentsOfDirectory(atPath: sandbox.prefix.path)
        let stage = try #require(contents.first { $0.hasPrefix(".recall-install.") })
        #expect(sandbox.exists(sandbox.prefix.appendingPathComponent(stage + "/previous/original")))
        #expect(sandbox.exists(sandbox.link))
        #expect(result.output.contains(recovery ? "displaced bundle" : "pre-migration"))
        #expect(result.output.contains("No launch requested"))
    } else {
        #expect(result.status != 0)
        #expect(sandbox.exists(marker))
    }
}

@Test func installCopiesTheAppLinksTheCommandAndCanRunTwice() async throws {
    let sandbox = try ScriptSandbox()
    defer { sandbox.remove() }

    let first = try await sandbox.install()
    #expect(first.status == 0, "\(first.output)")
    #expect(sandbox.exists(sandbox.installedApp.appendingPathComponent("Contents/MacOS/recall")))
    let target = try FileManager.default.destinationOfSymbolicLink(atPath: sandbox.link.path)
    #expect(target == sandbox.installedApp.path + "/Contents/MacOS/recall")
    let warning = try #require(first.output.range(of: "WARNING"))
    let installing = try #require(first.output.range(of: "==> Installing"))
    #expect(warning.lowerBound < installing.lowerBound)
    #expect(first.output.contains("unsigned"))
    #expect(!first.output.contains("Your permissions stay"))
    #expect(first.output.contains("Add \(sandbox.binDir.path) to your PATH"))
    #expect(first.output.contains("fake recall permissions"))

    let second = try await sandbox.install()
    #expect(second.status == 0, "\(second.output)")
    #expect(!sandbox.exists(sandbox.prefix.appendingPathComponent("Recall.app.new")))
}

@Test(arguments: ["ad hoc", "unsigned"])
func installRequiresExplicitConsentToDowngradeASignedApp(kind: String) async throws {
    let sandbox = try ScriptSandbox()
    defer { sandbox.remove() }
    let signature = sandbox.fakeApp.appendingPathComponent("signature")
    try "Authority=Apple Development: Test".write(to: signature, atomically: true, encoding: .utf8)
    let first = try await sandbox.install()
    try #require(first.status == 0)
    #expect(!first.output.contains("WARNING"))

    if kind == "ad hoc" {
        try "Signature=adhoc".write(to: signature, atomically: true, encoding: .utf8)
    } else {
        try FileManager.default.removeItem(at: signature)
    }
    try sandbox.addFakeTool(
        "pgrep",
        """
        #!/bin/sh
        if [ "$1" = -u ]; then
            echo checked-user >> "$FAKE_CALL_LOG"
        else
            echo checked-copy >> "$FAKE_CALL_LOG"
        fi
        exit 1
        """
    )
    let refused = try await sandbox.install(["--force"])
    #expect(refused.status != 0)
    #expect(refused.output.contains(kind))
    #expect(refused.output.contains("--allow-signature-downgrade"))
    #expect(sandbox.calls() == ["recall permissions"])
    let installed = sandbox.installedApp.appendingPathComponent("signature")
    #expect(
        try String(contentsOf: installed, encoding: .utf8) == "Authority=Apple Development: Test"
    )

    let accepted = try await sandbox.install(["--allow-signature-downgrade"])
    #expect(accepted.status == 0, "\(accepted.output)")
    #expect(accepted.output.contains("WARNING"))
    #expect(
        sandbox.calls() == [
            "recall permissions", "checked-user", "checked-copy", "recall permissions",
        ]
    )
}

@Test(arguments: [true, false])
func installStopsWhenTheSignatureCannotBeDetermined(incoming: Bool) async throws {
    let sandbox = try ScriptSandbox()
    defer { sandbox.remove() }
    try #require(try await sandbox.install().status == 0)
    let original = sandbox.installedApp.appendingPathComponent("original")
    try Data().write(to: original)
    let app = incoming ? sandbox.fakeApp : sandbox.installedApp
    try "unrecognized".write(
        to: app.appendingPathComponent("signature"),
        atomically: true,
        encoding: .utf8
    )
    let result = try await sandbox.install(["--force", "--allow-signature-downgrade"])
    #expect(result.status != 0)
    #expect(result.output.contains("could not determine"))
    #expect(sandbox.exists(original))
}

@Test(arguments: ["ditto", "ln"])
func failedInstallKeepsThePreviousApp(tool: String) async throws {
    let sandbox = try ScriptSandbox()
    defer { sandbox.remove() }
    try #require(try await sandbox.install().status == 0)
    let original = sandbox.installedApp.appendingPathComponent("original")
    try Data().write(to: original)
    try sandbox.addFakeTool(tool, "#!/bin/sh\nexit 1\n")
    let result = try await sandbox.install()
    #expect(result.status != 0)
    #expect(sandbox.exists(original))
    #expect(sandbox.exists(sandbox.link))
}

@Test(arguments: ["adhoc", "invalid"])
func installChecksTheStagedSignatureBeforeQuitting(change: String) async throws {
    let sandbox = try ScriptSandbox()
    defer { sandbox.remove() }
    let signature = sandbox.fakeApp.appendingPathComponent("signature")
    try "Authority=Apple Development: Test".write(to: signature, atomically: true, encoding: .utf8)
    try #require(try await sandbox.install().status == 0)
    let original = sandbox.installedApp.appendingPathComponent("original")
    try Data().write(to: original)
    try sandbox.addFakeTool(
        "ditto",
        """
        #!/bin/sh
        cp -R "$1" "$2" || exit 1
        if [ "\(change)" = "adhoc" ]; then
            echo Signature=adhoc > "$2/signature"
        else
            touch "$2/invalid"
        fi
        """
    )
    try sandbox.addFakeTool("pgrep", "#!/bin/sh\necho probe >> \"$FAKE_CALL_LOG\"\nexit 1\n")
    let result = try await sandbox.install(["--force"])
    #expect(result.status != 0)
    let reason = change == "adhoc" ? "--allow-signature-downgrade" : "signature verification failed"
    #expect(result.output.contains(reason))
    #expect(sandbox.exists(original))
    #expect(sandbox.calls() == ["recall permissions"])
}

@Test func failedInstallRemovesFreshAppAndKeepsExistingCommandLink() async throws {
    let sandbox = try ScriptSandbox()
    defer { sandbox.remove() }
    try FileManager.default.createDirectory(at: sandbox.binDir, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(
        atPath: sandbox.link.path,
        withDestinationPath: "other"
    )
    try sandbox.addFakeTool("ln", "#!/bin/sh\nexit 1\n")
    let result = try await sandbox.install()
    #expect(result.status != 0)
    #expect(!sandbox.exists(sandbox.installedApp))
    #expect(try FileManager.default.destinationOfSymbolicLink(atPath: sandbox.link.path) == "other")
}

@Test func failedInstallRestoresAndReopensTheRunningAppSymlink() async throws {
    let sandbox = try ScriptSandbox()
    defer { sandbox.remove() }
    try FileManager.default.createDirectory(at: sandbox.prefix, withIntermediateDirectories: true)
    let target = "../build/Recall.app"
    try FileManager.default.createSymbolicLink(
        atPath: sandbox.installedApp.path,
        withDestinationPath: target
    )
    try sandbox.addFakeTool("pgrep", appRunsUntilAskedToQuit)
    try sandbox.addFakeTool("osascript", terminatesRecall)
    try sandbox.addFakeTool("ln", "#!/bin/sh\nexit 1\n")
    try sandbox.addFakeTool(
        "open",
        """
        #!/bin/sh
        [ -L "$2" ] && [ -d "$2" ] && echo restored >> "$FAKE_CALL_LOG"
        """
    )
    let result = try await sandbox.install(["--force"])
    #expect(result.status != 0)
    #expect(
        try FileManager.default.destinationOfSymbolicLink(atPath: sandbox.installedApp.path)
            == target
    )
    #expect(sandbox.calls() == [askedToQuit, "restored"])
}

@Test(arguments: ["install", "link"], [true, false])
func installReopensDespiteCleanupFailure(stage: String, failLink: Bool) async throws {
    let sandbox = try ScriptSandbox()
    defer { sandbox.remove() }
    try #require(try await sandbox.install().status == 0)
    let original = sandbox.installedApp.appendingPathComponent("original")
    try Data().write(to: original)
    try sandbox.addFakeTool("pgrep", appRunsUntilAskedToQuit)
    try sandbox.addFakeTool("osascript", terminatesRecall)
    try sandbox.addFakeTool(
        "open",
        """
        #!/bin/sh
        [ -d "$2" ] || exit 1
        if [ -f "$2/original" ]; then
            echo original >> "$FAKE_CALL_LOG"
        else
            echo replacement >> "$FAKE_CALL_LOG"
        fi
        """
    )
    try sandbox.addFakeTool(
        "rm",
        """
        #!/bin/sh
        case "$*" in
            *.recall-\(stage).*) exit 19 ;;
        esac
        exec /bin/rm "$@"
        """
    )
    if failLink {
        try sandbox.addFakeTool("ln", "#!/bin/sh\nexit 17\n")
    }
    let result = try await sandbox.install(["--force"])
    #expect(result.status == (failLink ? 17 : 0))
    #expect(result.output.contains("warning: could not remove"))
    #expect(result.output.contains(".recall-\(stage)."))
    #expect(sandbox.exists(original) == failLink)
    let expected = failLink ? ["original"] : ["replacement", "recall permissions"]
    #expect(sandbox.calls() == ["recall permissions", askedToQuit] + expected)
}

private let askedToQuit = "terminate 999999901"
private let checkedRecall = "check 999999901"
private let askedThisCopy = "recall quit --app-only --app-pid 999999901"
private let quitWasAsked = "grep -qE '^(terminate|recall quit)' \"$FAKE_CALL_LOG\""
private let appRunsUntilAskedToQuit = "#!/bin/sh\n\(quitWasAsked) && exit 1\necho 999999901\n"
private let appKeepsRunning = """
    #!/bin/sh
    case "$*" in *RecallApp*) echo 999999901 ;; *) exit 1 ;; esac
    """
private let anotherRecallRuns = """
    #!/bin/sh
    \(quitWasAsked) && exit 1
    case "$*" in *"-x RecallApp"*) echo 999999904 ;; esac
    echo 999999901
    """
private let terminatesRecall = """
    #!/bin/sh
    echo "${8:-terminate} $5" >> "$FAKE_CALL_LOG"
    case "$6" in */Recall.app/Contents/MacOS/RecallApp) ;; *) echo other; exit 0 ;; esac
    [ "$7" = io.github.harsha0912.recall ] || { echo other; exit 0; }
    [ "$8" = check ] && echo ours || echo asked
    """

private func stampSchema(_ app: URL) throws {
    try PropertyListSerialization.data(
        fromPropertyList: ["RecallSchemaVersion": 17],
        format: .xml,
        options: 0
    )
    .write(to: app.appendingPathComponent("Contents/Info.plist"))
}

@Test(arguments: [
    "running", "stopped", "refused", "notRecall", "otherUser", "unmatchedApp", "busyHelper",
    "helperCloses", "helperStuck", "uncertain", "sameSchemaHelper", "sameSchemaRunning",
    "unrelated", "missing", "foreignLink", "fileLink", "downgrade", "invalid", "force", "attended",
    "forceRefused", "askedThisCopy", "olderCommand", "signedNotRecall", "linkedCommand",
    "thisCopyKeepsRunning", "anotherRecallRuns",
])
func updateAsksOnlyItsOwnRecallToQuitAndReopensOnlyTheCopyItReplaced(
    scenario: String
) async throws {
    let sandbox = try ScriptSandbox()
    defer { sandbox.remove() }
    let signature = sandbox.fakeApp.appendingPathComponent("signature")
    if scenario == "downgrade" || scenario == "invalid" {
        try "Authority=Apple Development: Test".write(
            to: signature,
            atomically: true,
            encoding: .utf8
        )
    }
    if scenario.hasPrefix("sameSchema") {
        try stampSchema(sandbox.fakeApp)
    }
    let signedCopy = [
        "askedThisCopy", "olderCommand", "signedNotRecall", "linkedCommand", "thisCopyKeepsRunning",
        "anotherRecallRuns",
    ]
    if signedCopy.contains(scenario) {
        try "Signature=adhoc".write(to: signature, atomically: true, encoding: .utf8)
    }
    let marker = sandbox.installedApp.appendingPathComponent("original")
    if scenario != "missing" {
        try #require(try await sandbox.install().status == 0)
        try Data().write(to: marker)
    }
    let first = scenario == "missing" ? [] : ["recall permissions"]
    try sandbox.addFakeTool("bash-env", "kill() { echo \"kill $*\" >> \"$FAKE_CALL_LOG\"; }\n")
    try sandbox.addFakeTool("sleep", "#!/bin/sh\ntouch \"$FAKE_CALL_LOG.slept\"\n")
    try sandbox.addFakeTool("osascript", terminatesRecall)
    try sandbox.addFakeTool(
        "open",
        """
        #!/bin/sh
        copy=replacement
        [ -f "$2/original" ] && copy=original
        echo "open $copy $2" >> "$FAKE_CALL_LOG"
        """
    )
    let busy = "#!/bin/sh\necho p999999902\n"
    let helperOnly = "case \"$*\" in *MacOS/recall*) echo p999999902 ;; *) exit 1 ;; esac\n"
    switch scenario {
    case "running": try sandbox.addFakeTool("pgrep", appRunsUntilAskedToQuit)
    case "refused", "forceRefused": try sandbox.addFakeTool("pgrep", appKeepsRunning)
    case "notRecall", "signedNotRecall":
        try sandbox.addFakeTool("pgrep", appKeepsRunning)
        try sandbox.addFakeTool(
            "osascript",
            "#!/bin/sh\necho \"${8:-terminate} $5\" >> \"$FAKE_CALL_LOG\"\necho other\n"
        )
    case "askedThisCopy": try sandbox.addFakeTool("pgrep", appRunsUntilAskedToQuit)
    case "thisCopyKeepsRunning": try sandbox.addFakeTool("pgrep", appKeepsRunning)
    case "anotherRecallRuns": try sandbox.addFakeTool("pgrep", anotherRecallRuns)
    case "olderCommand", "linkedCommand":
        try sandbox.addFakeTool("pgrep", appRunsUntilAskedToQuit)
        let command = sandbox.installedApp.appendingPathComponent("Contents/MacOS/recall")
        try FileManager.default.removeItem(at: command)
        if scenario == "olderCommand" {
            try "#!/bin/sh\necho \"recall $*\" >> \"$FAKE_CALL_LOG\"\nexit 64\n"
                .write(to: command, atomically: false, encoding: .utf8)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o755],
                ofItemAtPath: command.path
            )
        } else {
            try FileManager.default.createSymbolicLink(
                at: command,
                withDestinationURL: sandbox.fakeApp.appendingPathComponent("Contents/MacOS/recall")
            )
        }
    case "otherUser":
        try sandbox.addFakeTool(
            "pgrep",
            "#!/bin/sh\ncase \"$*\" in *\"-u \"*) exit 1 ;; *MacOS/RecallApp*) echo 999999903 ;; *) exit 1 ;; esac\n"
        )
    case "unmatchedApp":
        try stampSchema(sandbox.fakeApp)
        try stampSchema(sandbox.installedApp)
        try sandbox.addFakeTool("lsof", busy)
    case "busyHelper":
        try sandbox.addFakeTool("pgrep", appRunsUntilAskedToQuit)
        try sandbox.addFakeTool("lsof", busy)
    case "helperCloses":
        try sandbox.addFakeTool(
            "lsof",
            "#!/bin/sh\n[ -f \"$FAKE_CALL_LOG.slept\" ] && exit 1\n\(helperOnly)"
        )
    case "helperStuck": try sandbox.addFakeTool("lsof", "#!/bin/sh\n\(helperOnly)")
    case "uncertain":
        try sandbox.addFakeTool("lsof", "#!/bin/sh\necho 'lsof: WARNING' >&2\nexit 1\n")
    case "sameSchemaHelper": try sandbox.addFakeTool("lsof", "#!/bin/sh\n\(helperOnly)")
    case "sameSchemaRunning":
        try sandbox.addFakeTool("pgrep", appRunsUntilAskedToQuit)
        try sandbox.addFakeTool("lsof", "#!/bin/sh\n\(helperOnly)")
    case "unrelated":
        try sandbox.addFakeTool(
            "pgrep",
            "#!/bin/sh\ncase \"$*\" in *MacOS/*) exit 1 ;; *) echo 999999909 ;; esac\n"
        )
    case "foreignLink":
        try FileManager.default.removeItem(at: sandbox.link)
        try FileManager.default.createSymbolicLink(
            atPath: sandbox.link.path,
            withDestinationPath: "/usr/bin/true"
        )
    case "fileLink":
        try FileManager.default.removeItem(at: sandbox.link)
        try "someone else's recall".write(to: sandbox.link, atomically: true, encoding: .utf8)
    case "downgrade":
        try sandbox.addFakeTool("pgrep", appKeepsRunning)
        try FileManager.default.removeItem(at: signature)
    case "invalid":
        try sandbox.addFakeTool("pgrep", appKeepsRunning)
        try Data().write(to: sandbox.fakeApp.appendingPathComponent("invalid"))
    default: break
    }
    var options = ["--update"]
    switch scenario {
    case "force": options.append("--force")
    case "attended": options.append("--attended-upgrade")
    case "forceRefused": options = ["--force"]
    default: break
    }
    let result = try await sandbox.install(options)
    let calls = Array(sandbox.calls().dropFirst(first.count))
    #expect(
        !calls.contains {
            $0.hasPrefix("kill") || ($0.hasPrefix("recall quit") && $0 != askedThisCopy)
        }
    )
    let opened = "open replacement \(sandbox.installedApp.path)"
    let succeeds: [String: [String]] = [
        "running": [askedToQuit, opened, "recall permissions"],
        "stopped": ["recall permissions"],
        "helperCloses": ["recall permissions"],
        "sameSchemaHelper": ["recall permissions"],
        "sameSchemaRunning": [askedToQuit, opened, "recall permissions"],
        "unrelated": ["recall permissions"],
        "askedThisCopy": [checkedRecall, askedThisCopy, opened, "recall permissions"],
        "olderCommand": [checkedRecall, askedThisCopy, askedToQuit, opened, "recall permissions"],
        "linkedCommand": [askedToQuit, opened, "recall permissions"],
        "anotherRecallRuns": [askedToQuit, opened, "recall permissions"],
    ]
    if let expected = succeeds[scenario] {
        #expect(result.status == 0, "\(result.output)")
        #expect(calls == expected)
        #expect(!sandbox.exists(marker))
        #expect(sandbox.exists(sandbox.link))
        #expect(
            result.output.contains("until its app reconnects")
                == scenario.hasPrefix("sameSchema")
        )
        return
    }
    #expect(result.status != 0)
    #expect(sandbox.exists(marker) == (scenario != "missing"))
    let refusals: [String: ([String], String)] = [
        "refused": ([askedToQuit], "may quit by itself"),
        "forceRefused": ([askedToQuit], "nothing was changed"),
        "notRecall": ([askedToQuit], "could not confirm that pid 999999901 is Recall"),
        "signedNotRecall": (
            [checkedRecall, askedToQuit], "could not confirm that pid 999999901 is Recall"
        ),
        "thisCopyKeepsRunning": ([checkedRecall, askedThisCopy], "may quit by itself"),
        "otherUser": ([], "another user"),
        "unmatchedApp": ([], "could not confirm that Recall"),
        "busyHelper": ([], "pid 999999902"),
        "helperStuck": ([], "assistant app"),
        "uncertain": ([], "could not confirm"),
        "missing": ([], "first install"),
        "foreignLink": ([], "not the command link"),
        "fileLink": ([], "not the command link"),
        "downgrade": ([], "keeping the certificate-signed app"),
        "invalid": ([], "signature verification failed"),
        "force": ([], "cannot be combined"),
        "attended": ([], "cannot be combined"),
    ]
    let refusal = try #require(refusals[scenario])
    #expect(calls == refusal.0)
    #expect(result.output.contains(refusal.1), "\(result.output)")
    if scenario == "foreignLink" {
        let target = try FileManager.default.destinationOfSymbolicLink(atPath: sandbox.link.path)
        #expect(target == "/usr/bin/true")
    }
}

@Test func installWillNotReplaceACommandThatIsNotItsLink() async throws {
    let sandbox = try ScriptSandbox()
    defer { sandbox.remove() }
    try FileManager.default.createDirectory(at: sandbox.binDir, withIntermediateDirectories: true)
    try "someone else's recall".write(to: sandbox.link, atomically: true, encoding: .utf8)

    let refused = try await sandbox.install()
    #expect(refused.status != 0)
    #expect(!sandbox.exists(sandbox.installedApp))

    #expect(try await sandbox.install(["--force"]).status == 0)
}

@Test func installRejectsAFolderThatIsNotRecallApp() async throws {
    let sandbox = try ScriptSandbox()
    defer { sandbox.remove() }
    let result = try await sandbox.run(
        "install.sh",
        [
            "--app", sandbox.root.path, "--prefix", sandbox.prefix.path, "--bin-dir",
            sandbox.binDir.path,
        ]
    )
    #expect(result.status != 0)
    #expect(result.output.contains("is not a Recall.app build"))
}

@Test func uninstallKeepsTheDataWhenNobodyCanAnswer() async throws {
    let sandbox = try ScriptSandbox()
    defer { sandbox.remove() }
    #expect(try await sandbox.install().status == 0)
    try FileManager.default.createDirectory(at: sandbox.dataDir, withIntermediateDirectories: true)

    let result = try await sandbox.uninstall()
    #expect(result.status == 0, "\(result.output)")
    #expect(!sandbox.exists(sandbox.installedApp))
    #expect(!sandbox.exists(sandbox.link))
    #expect(sandbox.exists(sandbox.dataDir))
    #expect(sandbox.calls().contains("recall login-item disable"))
    #expect(!sandbox.calls().contains { $0.hasPrefix("security") })
    #expect(result.output.contains("tccutil reset All io.github.harsha0912.recall"))
}

@Test func uninstallWithDeleteDataRemovesTheFolderAndTheTestKeys() async throws {
    let sandbox = try ScriptSandbox()
    defer { sandbox.remove() }
    #expect(try await sandbox.install().status == 0)
    try sandbox.makeHistory(in: sandbox.dataDir)
    try Data().write(to: sandbox.dataDir.appendingPathComponent("full-backup.json"))

    let result = try await sandbox.uninstall(["--delete-data"])
    #expect(result.status == 0)
    #expect(result.output.contains("on Google Drive stays there"))
    #expect(!sandbox.exists(sandbox.dataDir))
    let service = ScriptSandbox.testKeychainService
    let securityCalls = sandbox.calls().filter { $0.hasPrefix("security") }
    #expect(
        securityCalls == [
            "security delete-generic-password -s \(service) -a database-key",
            "security delete-generic-password -s \(service) -a media-key",
            "security delete-generic-password -s \(service) -a google-refresh-token",
            "security find-generic-password -s \(service)",
        ]
    )
}

private let remoteKeys = (1...3).map { _ in "remote-authorization-\(UUID().uuidString)" }

@Test func deletingTheHistoryAlsoDeletesEverySavedRemoteKey() async throws {
    let sandbox = try ScriptSandbox()
    defer { sandbox.remove() }
    try sandbox.makeHistory(in: sandbox.dataDir)
    try sandbox.keepKeychainItems(["database-key", "media-key"] + remoteKeys)

    let preview = try await sandbox.uninstall(["--delete-data", "--dry-run"])
    #expect(preview.status == 0, "\(preview.output)")
    #expect(preview.output.contains("Would look for Keychain items"))
    #expect(sandbox.keychainItems() == ["database-key", "media-key"] + remoteKeys)

    let kept = try await sandbox.uninstall(["--keep-data"])
    #expect(kept.status == 0, "\(kept.output)")
    #expect(!sandbox.calls().contains { $0.hasPrefix("security") })

    let result = try await sandbox.uninstall(["--delete-data"])
    #expect(result.status == 0, "\(result.output)")
    #expect(!sandbox.exists(sandbox.dataDir) && sandbox.keychainItems().isEmpty)
    #expect(!result.output.contains("Some keys may be left."))
}

@Test func anotherKeychainItemEndsTheSearchForRemoteKeys() async throws {
    let sandbox = try ScriptSandbox()
    defer { sandbox.remove() }
    let others = ["something-else", "remote-authorization-x y"]
    for other in others {
        try sandbox.makeHistory(in: sandbox.dataDir)
        try sandbox.keepKeychainItems(["database-key", other])
        let result = try await sandbox.uninstall(["--delete-data"])
        #expect(result.status == 0, "\(result.output)")
        #expect(sandbox.keychainItems() == [other])
        #expect(result.output.contains("Some keys may be left."))
    }
}

@Test func aHistoryKeyThatCannotBeDeletedIsNotCalledMissing() async throws {
    let sandbox = try ScriptSandbox()
    defer { sandbox.remove() }
    try sandbox.makeHistory(in: sandbox.dataDir)
    try sandbox.keepKeychainItems(["database-key"] + remoteKeys, refusing: "database-key")

    let result = try await sandbox.uninstall(["--delete-data"])

    #expect(result.status == 0, "\(result.output)")
    let lines = result.output.split(whereSeparator: \.isNewline).map(String.init)
    let line = try #require(lines.firstIndex { $0.hasSuffix(" / database-key") })
    #expect(lines[line + 1] == "    (could not be deleted)")
    #expect(result.output.contains("Some keys may be left."))
}

@Test func theMadeUpMacStopsCommandsThatReachOutsideIt() async throws {
    let sandbox = try ScriptSandbox()
    let outside = try ScriptSandbox()
    defer {
        sandbox.remove()
        outside.remove()
    }
    let kept = outside.dataDir
    try FileManager.default.createDirectory(at: kept, withIntermediateDirectories: true)
    let service = ScriptSandbox.usualKeychainService
    for line in [
        "rm -rf '\(kept.path)'", "rmdir '\(kept.path)'",
        "rm -rf '\(sandbox.root.path)/../\(outside.root.lastPathComponent)'",
        "security delete-generic-password -s \(service) -a made-up",
    ] {
        let result = try await sandbox.runLine(line + "; echo went on")
        #expect(result.status == 97 && !result.output.contains("went on"), "\(line)")
        #expect(sandbox.exists(kept))
    }
    #expect(sandbox.calls().count == 4)
    #expect(sandbox.calls().allSatisfy { $0.hasPrefix("stopped ") })
}

@Test(
    arguments: [
        ("/HOME", "holds your home folder"), ("HOME", "holds your home folder"),
        ("HOME/Library", "holds more than Recall's own folder"),
        ("HOME/Library/Application Support/", "holds more than Recall's own folder"),
        ("ROOT/elsewhere", "holds more than Recall's own folder"),
        ("HOME/Library/Application Support/Recall", "is a link"), ("ROOT/link/", "is a link"),
        ("ROOT/nowhere", "isn't there"),
        ("ROOT/elsewhere/Recall/media/..", "has .. in it"),
        ("HOME/Documents", "also holds things this script doesn't know"),
        ("ROOT/mixed", "also holds things this script doesn't know"),
        ("ROOT/photos", "also holds things this script doesn't know"),
        ("ROOT/unmarked", "doesn't look like a Recall data folder"),
        ("ROOT/empty", "doesn't look like a Recall data folder"),
    ],
    [nil, ScriptSandbox.testKeychainService]
)
func onlyARecallDataFolderIsEverDeleted(
    folder: (String, String),
    service: String?
) async throws {
    let (named, message) = folder
    let sandbox = try ScriptSandbox()
    defer { sandbox.remove() }
    #expect(try await sandbox.install().status == 0)
    let files = FileManager.default
    let elsewhere = sandbox.root.appendingPathComponent("elsewhere/Recall")
    let documents = sandbox.home.appendingPathComponent("Documents")
    let mixed = sandbox.root.appendingPathComponent("mixed")
    let photos = sandbox.root.appendingPathComponent("photos")
    let unmarked = sandbox.root.appendingPathComponent("unmarked")
    let empty = sandbox.root.appendingPathComponent("empty")
    let support = sandbox.home.appendingPathComponent("Library/Application Support")
    for place in [
        documents, mixed, photos.appendingPathComponent("media"), unmarked, empty, support,
    ] {
        try files.createDirectory(at: place, withIntermediateDirectories: true)
    }
    try sandbox.makeHistory(in: elsewhere)
    try sandbox.makeHistory(in: mixed)
    try sandbox.makeHistory(in: photos)
    let own = [
        documents.appendingPathComponent("letter.txt"), mixed.appendingPathComponent("letter.txt"),
        photos.appendingPathComponent("media/holiday.jpg"),
        unmarked.appendingPathComponent("config.json"),
    ]
    for file in own { try Data([1]).write(to: file) }
    for link in [
        support.appendingPathComponent("Recall"), sandbox.root.appendingPathComponent("link"),
    ] {
        try files.createSymbolicLink(at: link, withDestinationURL: elsewhere)
    }
    let before = sandbox.calls()
    let value = named.replacingOccurrences(of: "HOME", with: sandbox.home.path)
        .replacingOccurrences(of: "ROOT", with: sandbox.root.path)
    let usesUsualFolder =
        service != nil && ["/Recall", "/link/", "/media/.."].contains(where: named.hasSuffix)

    let result = try await sandbox.uninstall(
        ["--delete-data"],
        keychainService: service,
        dataDirectory: value
    )

    #expect(result.status == 1, "\(result.output)")
    #expect(result.output.contains("Nothing was deleted: "))
    #expect(usesUsualFolder || result.output.contains(message), "\(result.output)")
    #expect(own.allSatisfy(sandbox.exists) && sandbox.exists(sandbox.installedApp))
    #expect(sandbox.exists(elsewhere.appendingPathComponent("recall.db")))
    #expect(sandbox.exists(mixed.appendingPathComponent("recall.db")))
    #expect(sandbox.calls() == before)
}

@Test func everyFileRecallMakesGoesWithItsFolder() async throws {
    let sandbox = try ScriptSandbox()
    defer { sandbox.remove() }
    try sandbox.makeHistory(in: sandbox.dataDir)
    let id = UUID().uuidString
    let copy = "recall.db-backup-20260102-030405"
    for name in [
        "recall.db-wal", "recall.db-shm", "recall.db-schema.lock", "recall.db-purge-pending",
        "recall.db-upgrading.json", copy, copy + "-wal", "settings-mark.json", "config.json",
        "config.json.lock", ".control.json.\(id)", ".retiring-\(id)", ".server-token.\(id).partial",
        "google-drive-forget-\(id)", "personal-remote-mcp.json", "mcp-claudeDesktop.json",
        "mcp-claudeDesktop-initialized.json", "visual-t3-connected.json", "updates.sealed",
        ".dat.nosync1a2b.c3D4", "._recall.db", ".server-token.partial",
        "media-lost.log", ".DS_Store", "coverage/media/page/2026-01-02/made-up.cov.enc",
        "media/video/2026-01-02/.made-up.row", "media/video/2026-01-02/.made-up.partial",
        "models/made-up.db", "Current.app/Contents/made-up.txt", "sessions/made-up.json",
        "backup-staging/recall.db", ".pending-\(id)/Alternate.app/made-up.txt",
    ] {
        let file = sandbox.dataDir.appendingPathComponent(name)
        try FileManager.default.createDirectory(
            at: file.deletingLastPathComponent(),
            withIntermediateDirectories: true
        )
        try Data([1]).write(to: file)
    }

    let result = try await sandbox.uninstall(["--delete-data"])

    #expect(result.status == 0, "\(result.output)")
    #expect(!sandbox.exists(sandbox.dataDir))
}

@Test func similarNamesAreNotTakenForRecallsFiles() async throws {
    let sandbox = try ScriptSandbox()
    defer { sandbox.remove() }
    let history = try sandbox.makeHistory(in: sandbox.dataDir)
    let folder = ".my-project-\(UUID().uuidString)"
    for name in ["mcp-servers.json", "visual-notes.json", "recall.db.old", " ", folder] {
        let file = sandbox.dataDir.appendingPathComponent(name)
        if name == folder {
            try FileManager.default.createDirectory(at: file, withIntermediateDirectories: true)
        } else {
            try Data([1]).write(to: file)
        }
        let result = try await sandbox.uninstall(["--delete-data"])
        #expect(result.status == 1 && sandbox.exists(history), "\(name): \(result.output)")
        #expect(sandbox.exists(file))
        try FileManager.default.removeItem(at: file)
    }
}

@Test func aProjectInsideAUsualFolderIsNotAHistory() async throws {
    let sandbox = try ScriptSandbox()
    defer { sandbox.remove() }
    let project = sandbox.home.appendingPathComponent("Recall/project")
    let models = project.appendingPathComponent("models")
    try FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)

    let result = try await sandbox.uninstall(
        ["--delete-data"],
        keychainService: nil,
        dataDirectory: project.path
    )

    #expect(result.status == 1 && sandbox.exists(models), "\(result.output)")
    #expect(result.output.contains("doesn't look like a Recall data folder"))
}

@Test func aUsualFolderWithOnlyModelsCanGo() async throws {
    let sandbox = try ScriptSandbox()
    defer { sandbox.remove() }
    let usual = sandbox.home.appendingPathComponent(usualFolder)
    let models = usual.appendingPathComponent("models")
    try FileManager.default.createDirectory(at: models, withIntermediateDirectories: true)

    let result = try await sandbox.uninstall(
        ["--delete-data"],
        keychainService: nil,
        dataDirectory: usual.path
    )

    #expect(result.status == 0 && !sandbox.exists(usual), "\(result.output)")
}

@Test func aDeleteThatCannotFinishKeepsTheKeysAndCanGoOn() async throws {
    let sandbox = try ScriptSandbox()
    defer { sandbox.remove() }
    let history = try sandbox.makeHistory(in: sandbox.dataDir)

    let stopped = try await sandbox.uninstall(
        ["--delete-data"],
        changing: ["FAKE_FILES_THAT_STAY": "yes"]
    )
    #expect(stopped.status == 1 && sandbox.exists(history), "\(stopped.output)")
    #expect(stopped.output.contains("can't be deleted or keep coming back"))
    #expect(sandbox.calls().isEmpty)

    for name in ["media", "recall.db-keys.lock"] {
        try FileManager.default.removeItem(at: sandbox.dataDir.appendingPathComponent(name))
    }
    let result = try await sandbox.uninstall(["--delete-data"])
    #expect(result.status == 0 && !sandbox.exists(sandbox.dataDir), "\(result.output)")
    #expect(sandbox.calls().contains { $0.hasSuffix(" -a database-key") })
}

@Test(arguments: ["Library/Application Support", "Library"])
func aFolderThatCannotBeLookedIntoMayHoldAHistory(closed: String) async throws {
    let sandbox = try ScriptSandbox()
    defer { sandbox.remove() }
    let files = FileManager.default
    let usual = try sandbox.makeHistory(in: sandbox.home.appendingPathComponent(usualFolder))
    let other = try sandbox.makeHistory(in: sandbox.home.appendingPathComponent("Recall"))
    let folder = sandbox.home.appendingPathComponent(closed).path
    try files.setAttributes([.posixPermissions: 0o600], ofItemAtPath: folder)
    defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder) }

    let both = try await sandbox.uninstall(
        ["--delete-data"],
        keychainService: nil,
        changing: noFolder
    )
    #expect(both.status == 1 && sandbox.exists(other), "\(both.output)")

    try files.removeItem(at: other.deletingLastPathComponent())
    let one = try await sandbox.uninstall(
        ["--delete-data"],
        keychainService: nil,
        changing: noFolder
    )
    #expect(one.status == 1 && one.output.contains("can't be looked into"), "\(one.output)")
    #expect(sandbox.calls().isEmpty)

    try files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: folder)
    #expect(sandbox.exists(usual))
}

@Test func aLinkThatLeadsNowhereMayHideAHistory() async throws {
    let sandbox = try ScriptSandbox()
    defer { sandbox.remove() }
    let library = sandbox.home.appendingPathComponent("Library")
    try FileManager.default.createDirectory(at: library, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(
        at: library.appendingPathComponent("Application Support"),
        withDestinationURL: sandbox.root.appendingPathComponent("a drive that is not connected")
    )

    let one = try await sandbox.uninstall(
        ["--delete-data"],
        keychainService: nil,
        changing: noFolder
    )
    #expect(one.status == 1 && one.output.contains("links that lead nowhere"), "\(one.output)")

    let history = try sandbox.makeHistory(in: sandbox.home.appendingPathComponent("Recall"))
    let both = try await sandbox.uninstall(
        ["--delete-data"],
        keychainService: nil,
        changing: noFolder
    )
    #expect(both.status == 1 && both.output.contains("in both of these folders"), "\(both.output)")
    #expect(sandbox.exists(history) && sandbox.calls().isEmpty)
}

@Test func aDryRunWithTwoHistoriesDoesNotSayItWouldAsk() async throws {
    let sandbox = try ScriptSandbox()
    defer { sandbox.remove() }
    let folders = [usualFolder, "Recall"].map(sandbox.home.appendingPathComponent)
    let histories = try folders.map(sandbox.makeHistory)

    let result = try await sandbox.uninstall(
        ["--dry-run"],
        keychainService: nil,
        changing: noFolder
    )

    #expect(result.status == 0 && !result.output.contains("Would ask"), "\(result.output)")
    #expect(histories.allSatisfy(sandbox.exists) && sandbox.calls().isEmpty)
}

@Test func anotherRunningRecallStopsTheUninstall() async throws {
    let sandbox = try ScriptSandbox()
    defer { sandbox.remove() }
    #expect(try await sandbox.install().status == 0)
    let history = try sandbox.makeHistory(in: sandbox.dataDir)
    try sandbox.addFakeTool(
        "pgrep",
        "#!/bin/sh\n[ \"$3\" = '/Contents/MacOS/RecallApp( |$)' ] && echo 999999902\n"
    )

    let result = try await sandbox.uninstall(["--delete-data"])

    #expect(result.status == 1 && result.output.contains("Another Recall is running"))
    #expect(sandbox.exists(history) && sandbox.exists(sandbox.installedApp))
}

@Test(arguments: [["--delete-data"], ["--delete-data", "--dry-run"], []])
func twoHistoriesStopTheUninstallAndKeepTheirKeys(options: [String]) async throws {
    let sandbox = try ScriptSandbox()
    defer { sandbox.remove() }
    #expect(try await sandbox.install().status == 0)
    let folders = [usualFolder, "Recall"].map(sandbox.home.appendingPathComponent)
    let histories = try folders.map(sandbox.makeHistory)
    let before = sandbox.calls()

    let result = try await sandbox.uninstall(
        options,
        keychainService: nil,
        changing: noFolder,
        inTerminal: options.isEmpty
    )

    #expect(result.status == 1, "\(result.output)")
    #expect(folders.allSatisfy { result.output.contains($0.path) })
    #expect(histories.allSatisfy(sandbox.exists) && sandbox.exists(sandbox.installedApp))
    #expect(sandbox.calls() == before)
}

@Test(
    arguments: [usualFolder, "Recall", "third"],
    [nil, ScriptSandbox.usualKeychainService]
)
func deletingOneHistoryKeepsTheKeysAnotherNeeds(place: String, service: String?) async throws {
    let sandbox = try ScriptSandbox()
    defer { sandbox.remove() }
    let histories = try [usualFolder, "Recall", "third"].map {
        try sandbox.makeHistory(in: sandbox.home.appendingPathComponent($0))
    }
    let named = sandbox.home.appendingPathComponent(place)

    let result = try await sandbox.uninstall(
        ["--delete-data"],
        keychainService: service,
        dataDirectory: named.path
    )

    #expect(result.status == 0, "\(result.output)")
    #expect(!sandbox.exists(named) && histories.filter(sandbox.exists).count == 2)
    #expect(result.output.contains("Keeping the Keychain keys"))
    #expect(sandbox.calls().isEmpty)
}

@Test func testKeysNeverDeleteAFolderInsideTheUsualOne() async throws {
    let sandbox = try ScriptSandbox()
    defer { sandbox.remove() }
    let media = sandbox.home.appendingPathComponent("\(usualFolder)/media")
    try FileManager.default.createDirectory(at: media, withIntermediateDirectories: true)

    let result = try await sandbox.uninstall(["--delete-data"], dataDirectory: media.path)

    #expect(result.status == 1 && sandbox.exists(media), "\(result.output)")
    #expect(result.output.contains("Nothing was deleted: RECALL_KEYCHAIN_SERVICE is set"))
    #expect(sandbox.calls().isEmpty)
}

@Test func aRemoteKeyThatCannotBeDeletedDoesNotHoldUpTheUninstall() async throws {
    let sandbox = try ScriptSandbox()
    defer { sandbox.remove() }
    try sandbox.makeHistory(in: sandbox.dataDir)
    try sandbox.keepKeychainItems(remoteKeys, refusing: remoteKeys[0])

    let result = try await sandbox.uninstall(["--delete-data"])

    #expect(result.status == 0, "\(result.output)")
    #expect(result.output.contains("(could not be deleted)") && result.output.contains("Done."))
    #expect(result.output.contains("Some keys may be left."))
    #expect(sandbox.keychainItems() == remoteKeys)
}

@Test func aCustomDataFolderAloneNeverDeletesTheKeys() async throws {
    let sandbox = try ScriptSandbox()
    defer { sandbox.remove() }
    try sandbox.makeHistory(in: sandbox.dataDir)

    let result = try await sandbox.uninstall(["--delete-data"], keychainService: nil)
    #expect(result.status == 0, "\(result.output)")
    #expect(!sandbox.exists(sandbox.dataDir))
    #expect(sandbox.calls().isEmpty)
    #expect(result.output.contains("Keeping the Keychain keys"))
}

private let usualFolder = "Library/Application Support/Recall"
private let noFolder: [String: String?] = ["RECALL_DATA_DIR": nil]

@Test(
    arguments: ["", "  ", "\t\n"],
    [["--delete-data"], ["--delete-data", "--dry-run"], ["--keep-data"], ["--dry-run"], []]
)
func anEmptyFolderNameStopsTheUninstallBeforeAnything(
    value: String,
    options: [String]
) async throws {
    let sandbox = try ScriptSandbox()
    defer { sandbox.remove() }
    #expect(try await sandbox.install().status == 0)
    let usual = sandbox.home.appendingPathComponent(usualFolder)
    let history = usual.appendingPathComponent("recall.db")
    try FileManager.default.createDirectory(at: usual, withIntermediateDirectories: true)
    try Data([1]).write(to: history)
    try sandbox.addFakeTool("pgrep", "#!/bin/sh\necho 999999901\n")
    let before = sandbox.calls()

    for service in [nil, "", ScriptSandbox.testKeychainService] {
        let result = try await sandbox.uninstall(
            options,
            keychainService: service,
            dataDirectory: value,
            inTerminal: options.isEmpty
        )

        #expect(result.status == 1, "\(result.output)")
        #expect(
            result.output.contains(
                "Nothing was changed: RECALL_DATA_DIR is set, but empty. Set it to the folder you mean."
            )
        )
        #expect(!result.output.contains("==>") && !result.output.contains("Type yes"))
        #expect(sandbox.exists(history) && sandbox.exists(sandbox.installedApp))
        #expect(sandbox.exists(sandbox.link))
        #expect(sandbox.calls() == before)
    }
}

@Test(
    arguments: ["", "  ", "\t\n"],
    [["--keep-data"], ["--dry-run"], ["--delete-data", "--dry-run"]]
)
func anEmptyHomeStopsTheUninstallBeforeAnything(value: String, options: [String]) async throws {
    let sandbox = try ScriptSandbox()
    defer { sandbox.remove() }
    #expect(try await sandbox.install().status == 0)
    let before = sandbox.calls()

    let result = try await sandbox.uninstall(options, changing: ["HOME": value])

    #expect(result.status == 1, "\(result.output)")
    #expect(result.output.contains("Nothing was changed: HOME is set, but empty."))
    #expect(sandbox.exists(sandbox.installedApp) && sandbox.exists(sandbox.link))
    #expect(sandbox.calls() == before)
}

@Test(
    arguments: ["--prefix", "--bin-dir"],
    [["--dry-run"], ["--keep-data"], ["-h"], [""], ["  ", "--dry-run"], []]
)
func anOptionWithoutItsFolderStopsTheUninstallBeforeAnything(
    option: String,
    next: [String]
) async throws {
    let sandbox = try ScriptSandbox()
    defer { sandbox.remove() }
    #expect(try await sandbox.install().status == 0)
    let usual = sandbox.home.appendingPathComponent(usualFolder)
    let history = usual.appendingPathComponent("recall.db")
    try FileManager.default.createDirectory(at: usual, withIntermediateDirectories: true)
    try Data([1]).write(to: history)
    let before = sandbox.calls()

    let result = try await sandbox.uninstall(
        ["--delete-data", option] + next,
        keychainService: nil,
        changing: noFolder
    )

    #expect(result.status == 2, "\(result.output)")
    #expect(result.output.contains("Nothing was changed: \(option) needs a folder."))
    #expect(sandbox.exists(history) && sandbox.exists(sandbox.installedApp))
    #expect(sandbox.exists(sandbox.link))
    #expect(sandbox.calls() == before)
}

@Test(
    arguments: [
        ("not set", usualFolder), ("not set", "Recall"), ("~/\(usualFolder)", usualFolder),
        ("~/\(usualFolder)//", usualFolder), ("~/Recall", "Recall"), ("link", usualFolder),
        ("~/Library/../\(usualFolder)/.", usualFolder),
    ],
    [["--delete-data"], ["--delete-data", "--dry-run"], ["--dry-run"], []]
)
func testKeysNeverDeleteTheUsualHistory(
    folder: (String, String),
    options: [String]
) async throws {
    let (named, place) = folder
    let sandbox = try ScriptSandbox()
    defer { sandbox.remove() }
    #expect(try await sandbox.install().status == 0)
    let usual = sandbox.home.appendingPathComponent(place)
    let history = usual.appendingPathComponent("recall.db")
    try FileManager.default.createDirectory(at: usual, withIntermediateDirectories: true)
    try Data([1]).write(to: history)
    let link = sandbox.root.appendingPathComponent("link")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: usual)
    try sandbox.addFakeTool("pgrep", "#!/bin/sh\necho 999999901\n")
    let before = sandbox.calls()
    let value: String? = named == "not set" ? nil : named == "link" ? link.path : named

    let result = try await sandbox.uninstall(
        options,
        changing: ["RECALL_DATA_DIR": value],
        inTerminal: !options.contains("--delete-data")
    )

    #expect(result.status == 1, "\(result.output)")
    #expect(result.output.contains("Nothing was deleted: RECALL_KEYCHAIN_SERVICE is set"))
    #expect(!result.output.contains("Type yes to delete"))
    #expect(sandbox.exists(history) && sandbox.exists(sandbox.installedApp))
    #expect(sandbox.exists(sandbox.link))
    #expect(sandbox.calls() == before)
}

@Test func anEmptyKeyNameWithoutAFolderDeletesNothing() async throws {
    let sandbox = try ScriptSandbox()
    defer { sandbox.remove() }
    let usual = sandbox.home.appendingPathComponent(usualFolder)
    try FileManager.default.createDirectory(at: usual, withIntermediateDirectories: true)

    let result = try await sandbox.uninstall(
        ["--delete-data"],
        keychainService: "",
        changing: noFolder
    )

    #expect(result.status == 1 && sandbox.exists(usual), "\(result.output)")
    #expect(result.output.contains("Nothing was deleted: RECALL_KEYCHAIN_SERVICE is set"))
    #expect(sandbox.calls().isEmpty)

    let kept = try await sandbox.uninstall(
        ["--keep-data"],
        keychainService: "",
        changing: noFolder
    )
    #expect(kept.status == 0 && !kept.output.contains("--delete-data"), "\(kept.output)")

    let named = try await sandbox.uninstall(
        ["--delete-data"],
        keychainService: "",
        dataDirectory: usual.path
    )
    #expect(named.status == 0 && !sandbox.exists(usual), "\(named.output)")
    #expect(sandbox.calls().isEmpty)
}

@Test func aDryRunThatWouldNotAskGoesOnWithTestKeys() async throws {
    let sandbox = try ScriptSandbox()
    defer { sandbox.remove() }
    #expect(try await sandbox.install().status == 0)
    let usual = sandbox.home.appendingPathComponent(usualFolder)
    try FileManager.default.createDirectory(at: usual, withIntermediateDirectories: true)

    let result = try await sandbox.uninstall(["--dry-run"], changing: noFolder)

    #expect(result.status == 0 && !result.output.contains("Would ask"), "\(result.output)")
    #expect(sandbox.exists(usual) && sandbox.exists(sandbox.installedApp))
}

@Test func theUninstallNeverCallsTheKeychainToolByItsFullPath() throws {
    for name in ["uninstall.sh", "lib/app-process.sh"] {
        let script = ScriptSandbox.repoRoot.appendingPathComponent("scripts/\(name)")
        let text = try String(contentsOf: script, encoding: .utf8)
        #expect(!text.contains("/security"), "\(name)")
        #expect(!text.split(whereSeparator: \.isWhitespace).contains { $0.hasPrefix("PATH=") })
    }
}

@Test(
    .enabled(
        if: isGitHubsMac,
        "Names the usual Keychain service, so it never runs on a Mac that may hold a real history"
    )
)
func withoutTheMadeUpKeychainNothingIsProven() async throws {
    let sandbox = try ScriptSandbox()
    defer { sandbox.remove() }
    let usual = sandbox.home.appendingPathComponent(usualFolder)
    try FileManager.default.createDirectory(at: usual, withIntermediateDirectories: true)
    func isProven() async throws -> Bool {
        try await sandbox.provesItIsMadeUp(
            usualFolder: usualFolder,
            keychainService: nil,
            changing: noFolder
        )
    }

    #expect(try await isProven())
    try sandbox.takeAwayTheMadeUpKeychain()
    #expect(try await !isProven())
}

@Test(
    .enabled(
        if: isGitHubsMac,
        "Names the usual Keychain service, so it never runs on a Mac that may hold a real history"
    ),
    arguments: [usualFolder, "Recall"],
    [nil, "io.github.harsha0912.recall"]
)
func anOrdinaryUninstallStillDeletesTheHistoryAndItsKeys(
    place: String,
    service: String?
) async throws {
    let sandbox = try ScriptSandbox()
    defer { sandbox.remove() }
    let usual = sandbox.home.appendingPathComponent(place)
    try FileManager.default.createDirectory(at: usual, withIntermediateDirectories: true)
    try Data([1]).write(to: usual.appendingPathComponent("recall.db"))
    let withUsualKeys = noFolder.merging(["FAKE_KEYCHAIN_HAS_USUAL_KEYS": "yes"]) { $1 }
    for changing in [noFolder, withUsualKeys] {
        let isMadeUp = try await sandbox.provesItIsMadeUp(
            usualFolder: place,
            keychainService: service,
            changing: changing
        )
        try #require(isMadeUp, "The script was not started")
    }

    let kept = try await sandbox.uninstall(
        ["--keep-data"],
        keychainService: service,
        changing: noFolder
    )
    #expect(kept.output.contains("Delete them later with: scripts/uninstall.sh --delete-data"))
    let result = try await sandbox.uninstall(
        ["--delete-data"],
        keychainService: service,
        changing: withUsualKeys
    )

    #expect(result.status == 0 && !sandbox.exists(usual), "\(result.output)")
    let keys = sandbox.calls().filter { $0.hasPrefix("security delete") }
    #expect(keys.count == 3)
    #expect(keys.allSatisfy { $0.contains(" -s io.github.harsha0912.recall -a ") })
}

@Test(arguments: [nil, ScriptSandbox.testKeychainService])
func keepingATestHistoryNamesNoLineThatDeletesTheUsualOne(service: String?) async throws {
    let sandbox = try ScriptSandbox()
    defer { sandbox.remove() }
    try FileManager.default.createDirectory(at: sandbox.dataDir, withIntermediateDirectories: true)

    let result = try await sandbox.uninstall(["--keep-data"], keychainService: service)

    #expect(result.status == 0 && sandbox.exists(sandbox.dataDir), "\(result.output)")
    #expect(!result.output.contains("--delete-data"))
}

@Test(arguments: [["--keep-data"], []])
func removingOnlyTheAppWithTestKeysNamesNoLineToDeleteTheUsualHistory(
    options: [String]
) async throws {
    let sandbox = try ScriptSandbox()
    defer { sandbox.remove() }
    #expect(try await sandbox.install().status == 0)
    let usual = sandbox.home.appendingPathComponent(usualFolder)
    let history = usual.appendingPathComponent("recall.db")
    try FileManager.default.createDirectory(at: usual, withIntermediateDirectories: true)
    try Data([1]).write(to: history)

    let result = try await sandbox.uninstall(options, changing: noFolder)

    #expect(result.status == 0, "\(result.output)")
    #expect(sandbox.exists(history) && !sandbox.exists(sandbox.installedApp))
    #expect(!result.output.contains("--delete-data"))
    #expect(!sandbox.calls().contains { $0.hasPrefix("security") })
}

@Test func aTestHistoryGoesWithItsKeysBesideTheUsualOne() async throws {
    let sandbox = try ScriptSandbox()
    defer { sandbox.remove() }
    let usual = sandbox.home.appendingPathComponent(usualFolder)
    let history = usual.appendingPathComponent("recall.db")
    for folder in [usual, sandbox.dataDir] {
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try Data([1]).write(to: folder.appendingPathComponent("recall.db"))
    }

    let result = try await sandbox.uninstall(["--delete-data"])

    #expect(result.status == 0, "\(result.output)")
    #expect(sandbox.exists(history) && !sandbox.exists(sandbox.dataDir))
    let keys = sandbox.calls().filter { $0.hasPrefix("security delete") }
    #expect(keys.count == 3)
    #expect(keys.allSatisfy { $0.contains(" -s \(ScriptSandbox.testKeychainService) ") })
}

@Test func deleteDataWillNotDeleteAGitCheckout() async throws {
    let sandbox = try ScriptSandbox()
    defer { sandbox.remove() }
    let git = sandbox.dataDir.appendingPathComponent(".git")
    try FileManager.default.createDirectory(at: git, withIntermediateDirectories: true)

    let result = try await sandbox.uninstall(["--delete-data"])

    #expect(result.status != 0, "\(result.output)")
    #expect(sandbox.exists(git))
    #expect(!sandbox.calls().contains { $0.hasPrefix("security") })
}

@Test func deleteDataWillNotDeleteTheHomeFolder() async throws {
    let sandbox = try ScriptSandbox()
    defer { sandbox.remove() }
    let keep = sandbox.home.appendingPathComponent("Documents")
    try FileManager.default.createDirectory(at: keep, withIntermediateDirectories: true)

    for value in ["~", "~/", "~/..", sandbox.home.path] {
        let result = try await sandbox.uninstall(["--delete-data"], dataDirectory: value)
        #expect(result.status != 0, "\(value): \(result.output)")
        #expect(sandbox.exists(keep), "\(value) deleted the home folder")
        #expect(!sandbox.calls().contains { $0.hasPrefix("security") })
    }
}

@Test(arguments: [
    ("google-drive-kept", "Copies of older video and audio may stay"),
    ("full-backup-source.json", "An earlier full backup may stay"),
    ("full-backup-left", "An earlier full backup may stay"),
    ("full-backup.json", "The copy that Back Up Everything keeps"),
])
func uninstallSaysWhatStaysOnGoogleDrive(file: String, text: String) async throws {
    let sandbox = try ScriptSandbox()
    defer { sandbox.remove() }
    try sandbox.makeHistory(in: sandbox.dataDir)
    #expect(try await !sandbox.uninstall(["--keep-data"]).output.contains("Google Drive"))
    try Data().write(to: sandbox.dataDir.appendingPathComponent(file))
    for choice in ["--keep-data", "--delete-data"] {
        let output = try await sandbox.uninstall([choice]).output
        #expect(output.contains(text) && output.contains("Delete hidden app data"))
        let mayKeep = file == "full-backup.json" && choice == "--keep-data"
        #expect(output.contains("keep the history for now") == mayKeep)
    }
}

@Test func uninstallGoesOnWhenARecallProcessHasAlreadyExited() async throws {
    let sandbox = try ScriptSandbox()
    defer { sandbox.remove() }
    #expect(try await sandbox.install().status == 0)
    try sandbox.addFakeTool(
        "pgrep",
        "#!/bin/sh\ncase \"$*\" in *MacOS/recall\\(*) echo 999999901 ;; esac\nexit 0\n"
    )

    let result = try await sandbox.uninstall(["--keep-data"])
    #expect(result.status == 0, "\(result.output)")
    #expect(result.output.contains("Stopping recall (pid 999999901)"))
    #expect(!sandbox.exists(sandbox.installedApp))
    #expect(!sandbox.exists(sandbox.link))
}

@Test func dryRunChangesNothing() async throws {
    let sandbox = try ScriptSandbox()
    defer { sandbox.remove() }
    #expect(try await sandbox.install().status == 0)
    try sandbox.makeHistory(in: sandbox.dataDir)

    let result = try await sandbox.uninstall(["--delete-data", "--dry-run"])
    #expect(result.status == 0, "\(result.output)")
    #expect(sandbox.exists(sandbox.installedApp))
    #expect(sandbox.exists(sandbox.link))
    #expect(sandbox.exists(sandbox.dataDir))
    #expect(sandbox.calls() == ["recall permissions"], "only install.sh may have called anything")
    #expect(result.output.contains("would run: rm -f \(sandbox.dataDir.path)/recall.db"))
}

@Test func uninstallLeavesARecallLinkThatPointsElsewhere() async throws {
    let sandbox = try ScriptSandbox()
    defer { sandbox.remove() }
    try FileManager.default.createDirectory(at: sandbox.binDir, withIntermediateDirectories: true)
    try FileManager.default.createSymbolicLink(
        atPath: sandbox.link.path,
        withDestinationPath: "/usr/bin/true"
    )

    #expect(try await sandbox.uninstall(["--keep-data"]).status == 0)
    #expect(
        try FileManager.default.destinationOfSymbolicLink(atPath: sandbox.link.path)
            == "/usr/bin/true"
    )
}

@Test func uninstallHelpPrintsUsageNotCode() async throws {
    let sandbox = try ScriptSandbox()
    defer { sandbox.remove() }
    let result = try await sandbox.uninstall(["--help"], dataDirectory: "")
    #expect(result.status == 0)
    #expect(result.output.hasPrefix("Removes Recall.app"))
    #expect(result.output.contains("--dry-run"))
    #expect(!result.output.contains("set -euo pipefail"))
    #expect(!result.output.contains("DEFAULT_SERVICE="))
}

@Test func aDryRunAsksNothingEvenInATerminal() async throws {
    let sandbox = try ScriptSandbox()
    defer { sandbox.remove() }
    #expect(try await sandbox.install().status == 0)
    try sandbox.makeHistory(in: sandbox.dataDir)

    let result = try await sandbox.uninstall(["--dry-run"], inTerminal: true)
    #expect(result.status == 0, "\(result.output)")
    #expect(!result.output.contains("Type yes"))
    #expect(result.output.contains("Would ask: Delete all recorded history"))
    #expect(sandbox.exists(sandbox.installedApp))
    #expect(sandbox.exists(sandbox.dataDir))
    #expect(sandbox.calls() == ["recall permissions"], "only install.sh may have called anything")
}
