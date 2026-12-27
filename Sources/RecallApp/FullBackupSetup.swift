import AppKit
import Observation
import RecallKit
import RecallStorage
import SwiftUI

@MainActor @Observable
final class FullBackupSetup {
    enum Step: Equatable { case notConnected, connecting, code, starting, done }

    private(set) var step = Step.notConnected
    private(set) var problem: String?
    private(set) var isCopied = false
    private(set) var account: String?
    private var isCodeSaved = false
    var typed = ""

    let code: RecoveryCode
    let hasOlderBackup: Bool
    let isRestored: Bool
    private let signIn: () async throws -> Void
    private let turnOn: (RecoveryCode) async throws -> Void
    private let copyCode: (String) -> Bool
    private let accountName: () -> String?

    init(
        code: RecoveryCode = RecoveryCode(),
        hasOlderBackup: Bool = false,
        isRestored: Bool = false,
        signIn: @escaping () async throws -> Void,
        turnOn: @escaping (RecoveryCode) async throws -> Void,
        copyCode: @escaping (String) -> Bool,
        accountName: @escaping () -> String? = { nil }
    ) {
        self.code = code
        self.hasOlderBackup = hasOlderBackup
        self.isRestored = isRestored
        self.signIn = signIn
        self.turnOn = turnOn
        self.copyCode = copyCode
        self.accountName = accountName
    }

    var hidesCode: Bool { !typed.isEmpty }

    func connect() async {
        guard step == .notConnected else { return }
        problem = nil
        step = .connecting
        do {
            try await signIn()
            account = accountName()
        } catch {
            problem = "Google Drive isn’t connected yet. Nothing has changed."
            step = .notConnected
            return
        }
        guard isCodeSaved else {
            step = .code
            return
        }
        await start()
    }

    func copy() { isCopied = copyCode(code.text) }

    func clipboardCleared() { isCopied = false }

    func showCode() {
        guard step == .code else { return }
        typed = ""
        problem = nil
    }

    func check() async {
        guard step == .code else { return }
        switch SavedCodeCheck(typed, for: code) {
        case .incomplete:
            if !typed.isEmpty { problem = nil }
            return
        case .wrong:
            problem = "That doesn’t match. Check your saved copy."
            return
        case .right: isCodeSaved = true
        }
        await start()
    }

    private func start() async {
        problem = nil
        step = .starting
        do {
            try await turnOn(code)
            typed = ""
            step = .done
        } catch is WantsAnotherAccount {
            typed = ""
            step = .notConnected
            await connect()
        } catch {
            typed = ""
            isCodeSaved = false
            problem = FullBackup.whyNotStarted(error)
            step = .code
        }
    }
}

struct FullBackupSetupView: View {
    @Bindable var model: FullBackupSetup
    @FocusState private var isTyping: Bool
    @State private var problemHeight: CGFloat = 0
    @State private var textHeight: CGFloat = 0
    var screenHeight = NSScreen.main?.visibleFrame.height
    let onClose: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            switch model.step {
            case .notConnected, .connecting: connect
            case .code, .starting: code
            case .done: done
            }
        }
        .padding(24)
        .frame(width: 520)
        .fixedSize(horizontal: false, vertical: true)
    }

    private var connect: some View {
        Group {
            Text("Connect Google Drive").font(.title2).bold()
            experimental
            text(FullBackupStatus.whatWouldGo)
            text(FullBackupStatus.updateOtherMacs(isRestored: model.isRestored))
            problem
            ConnectButtons(isConnecting: model.step == .connecting, onClose: onClose) {
                await model.connect()
            }
        }
    }

    static func roomForText(onScreen height: CGFloat?, problemHeight: CGFloat) -> CGFloat {
        max(60, (height ?? 800) - 355 - (problemHeight > 0 ? problemHeight + 16 : 0))
    }

    private var beforeTheCode: some View {
        VStack(alignment: .leading, spacing: 16) {
            ConnectedLabel(account: model.account)
            text(
                "You need this code to open your backup on a new Mac. Google can’t read the backup, "
                    + "and Recall can’t show the code again. Save it in a password manager or on "
                    + "paper."
            )
            text(
                "Don’t save it in Notes or a document on this Mac: Recall may record it there. Don’t "
                    + "share your screen while it’s showing: others can see it."
            )
            if model.hasOlderBackup { text(FullBackupStatus.earlierCode) }
            text(FullBackupStatus.updateOtherMacs(isRestored: model.isRestored))
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onGeometryChange(for: CGFloat.self) {
            $0.size.height
        } action: {
            textHeight = $0
        }
    }

    private var roomForText: CGFloat {
        Self.roomForText(
            onScreen: screenHeight,
            problemHeight: model.problem == nil ? 0 : problemHeight
        )
    }

    private var code: some View {
        Group {
            Text("Save Your Recovery Code").font(.title2).bold()
            ScrollView { beforeTheCode }
                .scrollBounceBehavior(.basedOnSize)
                .scrollIndicatorsFlash(onAppear: true)
                .frame(maxHeight: roomForText)
                .fixedSize(horizontal: false, vertical: true)
                .overlay(alignment: .bottom) {
                    if textHeight > roomForText + 1 { Divider() }
                }
            shownCode
            HStack {
                Button(model.isCopied ? "Copied" : "Copy") { model.copy() }
                    .disabled(model.step == .starting)
                if model.isCopied {
                    Text("The clipboard clears in 90 seconds, or when Recall quits.")
                        .foregroundStyle(.secondary)
                }
            }
            text(
                "Then type the last \(SavedCodeCheck.endLength) characters from your saved copy. The "
                    + "first backup starts by itself when they match. Nothing is sent before that."
            )
            TextField("Last \(SavedCodeCheck.endLength) characters", text: $model.typed)
                .font(.body.monospaced())
                .autocorrectionDisabled()
                .focused($isTyping)
                .onAppear { isTyping = true }
                .disabled(model.step == .starting)
                .onChange(of: model.typed) { Task { await model.check() } }
            if model.problem != nil {
                problem
                    .onGeometryChange(for: CGFloat.self) {
                        $0.size.height
                    } action: {
                        problemHeight = $0
                    }
            }
            HStack {
                if model.step == .starting {
                    ProgressView().controlSize(.small)
                    Text("Starting the first backup…")
                }
                Spacer()
                Button("Cancel", action: onClose)
                    .keyboardShortcut(.cancelAction)
                    .disabled(model.step == .starting)
            }
        }
    }

    private var shownCode: some View {
        HStack {
            if model.hidesCode {
                Text("Hidden while you type").foregroundStyle(.secondary)
                Button("Show Code") { model.showCode() }.disabled(model.step == .starting)
            } else {
                Text(verbatim: model.code.text)
                    .font(.title3.monospaced())
                    .accessibilityLabel("Recovery code")
                    .accessibilityValue(model.code.text.map(String.init).joined(separator: " "))
            }
        }
        .frame(maxWidth: .infinity, minHeight: 24)
        .padding(12)
        .background(.quaternary.opacity(0.5), in: RoundedRectangle(cornerRadius: 8))
    }

    private var done: some View {
        Group {
            Text("Your First Backup Has Started").font(.title2).bold()
            experimental
            text(
                "It can take a while. Video and audio go separately, and a long history can take "
                    + "hours. You can keep using your Mac. Settings → Storage shows how far it is."
            )
            HStack {
                Spacer()
                Button("Done", action: onClose).keyboardShortcut(.defaultAction)
            }
        }
    }

    @ViewBuilder private var experimental: some View {
        if let note = FullBackupStatus.experimental { text(note).bold() }
    }

    @ViewBuilder private var problem: some View {
        if let problem = model.problem {
            text(problem).foregroundStyle(.red)
        }
    }

    private func text(_ text: String) -> some View {
        Text(verbatim: text).fixedSize(horizontal: false, vertical: true)
    }
}

struct ConnectedLabel: View {
    let account: String?

    var body: some View {
        Label(
            account.map { "Connected to Google Drive as \($0)" } ?? "Connected to Google Drive",
            systemImage: "checkmark.circle.fill"
        )
        .foregroundStyle(.green)
    }
}

struct ConnectButtons: View {
    let isConnecting: Bool
    let onClose: () -> Void
    let onConnect: () async -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            PrivacyPolicyLink()
            HStack {
                if isConnecting {
                    ProgressView().controlSize(.small)
                    Text("Finish on Google’s page in your browser.")
                }
                Spacer()
                Button("Cancel", action: onClose).keyboardShortcut(.cancelAction)
                if !isConnecting {
                    Button("Connect Google Drive") { Task { await onConnect() } }
                        .keyboardShortcut(.defaultAction)
                }
            }
        }
    }
}
