import AppKit
import RecallKit
import SwiftUI

struct RemoteSetupConnection {
    var pairingID = UUID()
    var legacy = false
    let host: String
    let verifiedHost: String?
    let images: Bool
    let fullImages: Bool

    var verified: Bool { verifiedHost == host }

    var waitingLine: String {
        images
            ? "Route ready. Waiting for the first client handshake."
            : "Route ready. Clients with the current authorization can connect."
    }
}

@MainActor
protocol RemoteSetupModel: AnyObject {
    var connection: RemoteSetupConnection? { get }
    var proposed: String? { get }
    var status: String { get }
    var checking: Bool { get }
    var suspended: Bool { get }
    var imagesEnabled: Bool { get }
    var stopping: Bool { get }
    var invalid: Bool { get }
    var quitBlocked: Bool { get }
    var lastHandshake: Date? { get }
    var urlStatus: String { get }
    var copyStatus: String { get }
    func setupClosed()
    func setupFocused()
    @discardableResult func checkRoute() -> Task<Void, Never>?
    func pair(images: Bool, full: Bool)
    func copyURL(_ expected: FunnelServer)
    func copyAuthorization(for pairingID: UUID)
    func stop()
    func retry()
}

extension RemoteSetupModel {
    var server: FunnelServer? {
        guard !suspended, !invalid, !stopping, !checking, !quitBlocked else { return nil }
        if let connection {
            guard connection.verified else { return nil }
            return FunnelServer(connection.host)
        }
        return proposed.flatMap(FunnelServer.init)
    }

    var buttons: [Bool] { [quitBlocked, connection != nil, invalid, proposed != nil] }
    var rows: [Bool] { buttons + [server != nil] }
}

@MainActor @Observable
final class SettledControls {
    private var settled: [Bool]?

    func accepts(_ controls: [Bool]) -> Bool { settled == controls }

    func settle(
        _ controls: [Bool],
        after delay: Duration = .seconds(NSEvent.doubleClickInterval)
    ) async {
        settled = nil
        try? await Task.sleep(for: delay)
        if !Task.isCancelled { settled = controls }
    }
}

private struct SettledClicks: ViewModifier {
    let controls: [Bool]
    @State private var clicks = SettledControls()

    func body(content: Content) -> some View {
        content
            .allowsHitTesting(clicks.accepts(controls))
            .task(id: controls) { await clicks.settle(controls) }
    }
}

struct RemoteAccessView: View {
    let access: any RemoteSetupModel
    @State private var images = false
    @State private var full = false

    private var reviewing: Bool {
        !access.quitBlocked && access.connection == nil && !access.invalid
    }

    var body: some View {
        VStack(spacing: 0) {
            Form {
                if reviewing { warnings }
                if let server = access.server {
                    address(server)
                } else if !access.suspended || access.quitBlocked || access.invalid
                    || access.connection?.verified == false
                {
                    Section { Text(access.status).wrapped() }
                }
                if access.suspended && !access.quitBlocked {
                    Section {
                        Text(
                            "Access paused. Resume recording and unlock this Mac. If Recall cannot confirm the session, lock and unlock once while Recall is running."
                        ).wrapped()
                    }
                }
                if access.quitBlocked {
                    Section { Text("Keep Recall open until cleanup succeeds.").wrapped() }
                } else if let connection = access.connection {
                    paired(connection)
                }
            }
            .formStyle(.grouped)
            .modifier(SettledClicks(controls: access.rows))
            Divider()
            footer.modifier(SettledClicks(controls: access.buttons))
        }
    }

    private var footer: some View {
        VStack(spacing: 0) {
            if reviewing { choices }
            if access.connection != nil && !access.quitBlocked {
                Text("All clients share the same access. Stop and Revoke disconnects them all.")
                    .wrapped()
                    .padding(.horizontal, 20)
                    .padding(.top, 12)
            }
            HStack {
                if access.quitBlocked {
                    Button("Retry Quit") { NSApp.terminate(nil) }
                } else if access.connection != nil || access.invalid {
                    Button("Stop and Revoke", role: .destructive) { access.stop() }
                    if access.connection != nil { Button("Retry Connection") { access.retry() } }
                } else if access.proposed == nil {
                    Button(access.checking ? "Checking…" : "Check Tailscale") {
                        access.checkRoute()
                    }.disabled(access.suspended || access.checking)
                } else {
                    Button("Check Again") {
                        access.checkRoute()
                    }
                    Button("Start Personal Funnel") {
                        access.pair(images: images, full: images && full)
                        images = false
                        full = false
                    }.disabled(access.suspended || (images && !access.imagesEnabled))
                }
                Spacer(minLength: 0)
            }
            .disabled(access.stopping)
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
        }
    }

    @ViewBuilder private func paired(_ connection: RemoteSetupConnection) -> some View {
        Section {
            if let last = access.lastHandshake {
                Text("Last authenticated setup \(last.formatted())").wrapped()
            } else if access.server != nil {
                Text(connection.waitingLine).wrapped()
            }
            Text(
                connection.images
                    ? (connection.fullImages
                        ? "Full saved images" : "Review each image request") : "Text only"
            ).wrapped()
            if connection.images { Text(ScreenImagesNotice.brief).wrapped() }
            if connection.images && !access.imagesEnabled {
                Text("Screen Images for AI Apps is off. Only text is available.").wrapped()
            }
        }
        if access.server != nil {
            Section {
                if connection.legacy {
                    Text(
                        "The original value can’t be recovered. Copy Authorization creates a new value for more clients. Existing clients keep working."
                    ).wrapped()
                }
                Button("Copy Authorization", systemImage: "doc.on.doc") {
                    access.copyAuthorization(for: connection.pairingID)
                }
                .accessibilityLabel("Copy Authorization")
                .accessibilityValue(access.copyStatus)
                if !access.copyStatus.isEmpty { Text(access.copyStatus).bold().wrapped() }
                Text(
                    "Use Streamable HTTP. Paste the URL first, then the Authorization header. You can copy it again from Keychain for each trusted client."
                ).wrapped()
            }
        }
    }

    private var warnings: some View {
        Section {
            VStack(alignment: .leading, spacing: 8) {
                Text(
                    "Open a public HTTPS endpoint with Tailscale Funnel. Anyone with the copied header can search all shared history, including screen text and speech transcripts, until you stop access here. This persists across launches."
                ).wrapped()
                Text(
                    "This Mac must stay online and awake. Recall hosts no cloud copy. Provider charges may apply."
                ).wrapped()
                Text(
                    "Recall saves the authorization value in Keychain. Paste it only into a trusted client. Clipboard managers may retain it."
                ).wrapped()
            }
        }
    }

    private var choices: some View {
        VStack(alignment: .leading, spacing: 8) {
            Toggle("Include eligible saved screen images", isOn: $images)
                .disabled(!access.imagesEnabled)
                .onChange(of: access.imagesEnabled) { _, enabled in
                    if !enabled { images = false }
                }
                .onChange(of: images) { _, included in
                    if !included { full = false }
                }
            Toggle("Allow full images without asking each time", isOn: $full)
                .disabled(!images)
                .padding(.leading, 20)
            Text(
                (access.imagesEnabled
                    ? "Images can contain visible secrets. Text masking does not apply to pixels."
                    : "Enable Screen Images for AI Apps to include images.")
                    + " " + ScreenImagesNotice.brief
            ).wrapped()
        }
        .toggleStyle(.checkbox)
        .padding(.horizontal, 20)
        .padding(.top, 12)
    }

    private func address(_ server: FunnelServer) -> some View {
        Section {
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text(access.connection == nil ? "Proposed URL" : "Server URL")
                        .font(.headline).accessibilityAddTraits(.isHeader)
                    Spacer()
                    Text("⌘C").font(.callout).foregroundStyle(.quiet).accessibilityHidden(true)
                    Button("Copy URL", systemImage: "doc.on.doc") { access.copyURL(server) }
                        .accessibilityLabel("Copy URL")
                        .accessibilityValue(access.urlStatus)
                        .accessibilityHint("Press Command-C to copy the full server URL.")
                        .help("Copy the full server URL (⌘C)")
                }
                Text(verbatim: server.url)
                    .font(.system(.body, design: .monospaced))
                    .wrapped()
                    .accessibilityIdentifier("remote.server.url")
                if !access.urlStatus.isEmpty {
                    Text(access.urlStatus).bold().wrapped()
                } else if access.connection == nil {
                    Text(
                        "Use this address as the server URL. It goes live after you start the funnel."
                    )
                    .foregroundStyle(.quiet)
                    .wrapped()
                }
            }
        }
    }
}

extension View {
    fileprivate func wrapped() -> some View {
        fixedSize(horizontal: false, vertical: true)
            .frame(maxWidth: .infinity, alignment: .leading)
    }
}
