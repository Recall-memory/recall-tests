import Foundation
import RecallCore
import RecallStorage

package enum VisualTransport: Sendable {
    case signedRelay
}

package struct VisualCodeIdentity: Hashable, Sendable {
    package let team: String
    package let identifier: String

    package init(team: String, identifier: String) {
        self.team = team
        self.identifier = identifier
    }

    static let genericRuntimes: Set<String> = [
        "bash", "bun", "cargo", "csh", "dash", "deno", "dotnet", "electron", "fish", "go",
        "java", "julia", "ksh", "lua", "node", "nodejs", "npm", "npx", "osascript", "perl",
        "php", "pwsh", "powershell", "python", "rscript", "ruby", "sh", "swift", "tclsh",
        "tcsh", "uv", "wish", "zsh",
    ]

    var isSpecific: Bool {
        let name = identifier.lowercased()
        guard !team.isEmpty, !name.isEmpty, !name.hasPrefix("com.apple.") else { return false }
        let parts = name.split(separator: ".").map { part in
            String(part.reversed().drop { $0.isNumber || $0 == "-" || $0 == "_" }.reversed())
        }
        return !parts.contains(where: Self.genericRuntimes.contains)
    }
}

package struct VisualPeerEvidence: Sendable {
    package let transport: VisualTransport
    package let nonce: Data
    package let observedAt: ContinuousClock.Instant
    package let userID: UInt32
    package let relay: VisualCodeIdentity
    package let relayProcess: UInt64
    package let launcher: VisualCodeIdentity?
    package let launcherProcess: UInt64
    package let registration: UUID

    package init(
        transport: VisualTransport,
        nonce: Data,
        observedAt: ContinuousClock.Instant,
        userID: UInt32,
        relay: VisualCodeIdentity,
        relayProcess: UInt64,
        launcher: VisualCodeIdentity?,
        launcherProcess: UInt64,
        registration: UUID
    ) {
        self.transport = transport
        self.nonce = nonce
        self.observedAt = observedAt
        self.userID = userID
        self.relay = relay
        self.relayProcess = relayProcess
        self.launcher = launcher
        self.launcherProcess = launcherProcess
        self.registration = registration
    }
}

package struct VisualClient: Hashable, Sendable {
    package let kind: String
    package let launcher: VisualCodeIdentity
}

package struct VisualRecipient: Hashable, Sendable {
    package let client: VisualClient
    package let registration: UUID
    package let session: UUID
}

package enum VisualPermission: Equatable, Sendable {
    case review
    case full(UUID)
}

package protocol VisualTrust: Sendable {
    var relay: VisualCodeIdentity? { get }
    func owner(of registration: UUID) -> String?
    func permission(for recipient: VisualRecipient) -> VisualPermission?
}

package struct VisualApprovedStill: Equatable, Sendable {
    package let frameID: Int64
    package let displayID: UInt32
    package let capturedAt: Date
    package let sha256: String
    package let crop: VisualCrop?

    package init(
        frameID: Int64,
        displayID: UInt32,
        capturedAt: Date,
        sha256: String,
        crop: VisualCrop? = nil
    ) {
        self.frameID = frameID
        self.displayID = displayID
        self.capturedAt = capturedAt
        self.sha256 = sha256
        self.crop = crop
    }

    package init(_ still: VisualStill) {
        self.init(
            frameID: still.frameID,
            displayID: still.displayID,
            capturedAt: still.capturedAt,
            sha256: still.sha256,
            crop: still.crop
        )
    }
}

package enum VisualSurface: Equatable, Sendable {
    case unproven
    case witnessed(bundleIDs: [String], browserWindows: Int, rules: RecordedRules? = nil)
}

package protocol VisualOrigin: Sendable {
    func surface(
        of frame: FrameRecord,
        database: RecallDatabase,
        files: LazyMediaFiles?
    ) throws -> VisualSurface
}

package struct VisualUnprovenOrigin: VisualOrigin {
    package init() {}

    package func surface(
        of frame: FrameRecord,
        database: RecallDatabase,
        files: LazyMediaFiles?
    ) throws -> VisualSurface { .unproven }
}
