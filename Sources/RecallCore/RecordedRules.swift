import CryptoKit
import Foundation

public struct RecordedRules: Codable, Hashable, Sendable {
    static let mostSites = 2_000
    private static let markBytes = 16

    let salt: Data
    let leavesOutPrivateWindows: Bool
    let checks: Data
    let sites: Set<Data>

    package init?(_ list: ExclusionList, checks: [String]) {
        let salt = SymmetricKey(size: .bits128).withUnsafeBytes { Data($0) }
        let entries = Set(list.hosts.map(ExclusionList.normalizedEntry)).subtracting([""])
        guard entries.count <= Self.mostSites else { return nil }
        self.salt = salt
        leavesOutPrivateWindows = !list.recordsPrivateWindows
        self.checks = Self.mark(Self.text(of: list, checks: checks), salt: salt)
        sites = Set(entries.map { Self.mark($0, salt: salt) })
    }

    package var recordedPrivateWindows: Bool { !leavesOutPrivateWindows }

    package var isWellFormed: Bool {
        salt.count == Self.markBytes && checks.count == Self.markBytes
            && sites.count <= Self.mostSites
            && sites.allSatisfy { $0.count == Self.markBytes }
    }

    package func leftOutPrivateWindows(as list: ExclusionList, checks: [String]) -> Bool {
        isWellFormed && leavesOutPrivateWindows
            && self.checks == Self.mark(Self.text(of: list, checks: checks), salt: salt)
    }

    package func leftOutSites(of list: ExclusionList) -> Bool {
        isWellFormed
            && Set(list.hosts.map(ExclusionList.normalizedEntry)).subtracting([""])
                .allSatisfy(leftOut)
    }

    private func leftOut(_ site: String) -> Bool {
        let labels = site.split(separator: ".", omittingEmptySubsequences: false)
        return labels.indices.contains { index in
            let parent = labels[index...].joined(separator: ".")
            return sites.contains(Self.mark(parent, salt: salt))
        }
    }

    private static func text(of list: ExclusionList, checks: [String]) -> String {
        let parts = [list.privateWindowMarkers.sorted(), checks]
        return parts.map { $0.map { "\($0.utf8.count):\($0)" }.joined() }
            .joined(separator: "|")
    }

    private static func mark(_ text: String, salt: Data) -> Data {
        let code = HMAC<SHA256>.authenticationCode(
            for: Data(text.utf8),
            using: SymmetricKey(data: salt)
        )
        return Data(code.prefix(markBytes))
    }
}
