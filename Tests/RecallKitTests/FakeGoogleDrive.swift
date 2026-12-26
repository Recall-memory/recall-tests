import CryptoKit
import Foundation

@testable import RecallDrive

final class FakeGoogleDrive: DriveTransport, @unchecked Sendable {
    enum Fault {
        case status(Int)
        case offline
        case lostAnswer
        case error(any Error)
    }

    struct Stored {
        var id: String
        var name: String
        var data: Data
        var made: Int
    }

    private let lock = NSRecursiveLock()
    private var accounts: [String: [Stored]] = [:]
    private var sessions: [String: (account: String, name: String)] = [:]
    private var nextID = 0
    private var asked = 0
    private var log: [String] = []
    private var currentAccount = "first"
    private var quota: Int64?
    private var hangs = false
    private var repeats = false
    private var hidden: (start: String, lists: Int)?
    private var fault: (Int, String) -> Fault? = { _, _ in nil }

    var requests: [String] { lock.withLock { log } }
    var signedIn: String { lock.withLock { currentAccount } }

    func signIn(as account: String) { lock.withLock { currentAccount = account } }

    func limit(to bytes: Int64?) { lock.withLock { quota = bytes } }

    func hangUploads(_ hangs: Bool) { lock.withLock { self.hangs = hangs } }

    func repeatFilesOnTheNextPage() { lock.withLock { repeats = true } }

    func hide(_ start: String, inTheNext lists: Int) {
        lock.withLock { hidden = lists > 0 ? (start, lists) : nil }
    }

    func onRequest(_ fault: @escaping (Int, String) -> Fault?) {
        lock.withLock {
            asked = 0
            self.fault = fault
        }
    }

    func files(in account: String = "first") -> [Stored] {
        lock.withLock { accounts[account] ?? [] }
    }

    func names(in account: String = "first") -> [String] { files(in: account).map(\.name).sorted() }

    @discardableResult
    func add(
        _ name: String,
        _ data: Data,
        in account: String = "first",
        isOldest: Bool = false
    ) -> String {
        lock.withLock {
            nextID += 1
            let made = isOldest ? 0 : nextID
            let file = Stored(id: "id\(nextID)", name: name, data: data, made: made)
            accounts[account, default: []].append(file)
            return file.id
        }
    }

    var client: DriveClient {
        let account = signedIn
        return DriveClient(
            transport: self,
            accessToken: { [self] in
                guard signedIn == account else { throw DriveError.accountChanged }
                return account
            }
        )
    }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        try answer(request, file: nil)
    }

    func upload(for request: URLRequest, fromFile file: URL) async throws -> (Data, URLResponse) {
        if lock.withLock({ hangs }) {
            lock.withLock { log.append("\(currentAccount) HANG") }
            try await Task.sleep(for: .seconds(60))
        }
        return try answer(request, file: file)
    }

    func download(for request: URLRequest) async throws -> (URL, URLResponse) {
        let (body, response) = try answer(request, file: nil)
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("recall-fake-drive-\(UUID().uuidString)")
        try body.write(to: file)
        return (file, response)
    }

    private func answer(_ request: URLRequest, file: URL?) throws -> (Data, URLResponse) {
        try lock.withLock {
            let url = try requireURL(request)
            let account = String(
                (request.value(forHTTPHeaderField: "Authorization") ?? "").dropFirst(7)
            )
            let what = "\(request.httpMethod ?? "") \(url.path)"
            log.append("\(account) \(what)")
            let number = asked
            asked += 1
            let trouble = fault(number, what)
            if case .status(let status) = trouble { return reply(url, status, Data()) }
            if case .offline = trouble { throw URLError(.notConnectedToInternet) }
            if case .error(let error) = trouble { throw error }
            let result = try handle(request, url, account, file)
            if case .lostAnswer = trouble { throw URLError(.networkConnectionLost) }
            return result
        }
    }

    private func requireURL(_ request: URLRequest) throws -> URL {
        guard let url = request.url else { throw URLError(.badURL) }
        return url
    }

    private func handle(_ request: URLRequest, _ url: URL, _ account: String, _ file: URL?) throws
        -> (Data, URLResponse)
    {
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func value(_ name: String) -> String? { query.first { $0.name == name }?.value }
        let stored = accounts[account] ?? []
        let used = Int64(stored.reduce(0) { $0 + $1.data.count })
        switch (request.httpMethod ?? "", url.path) {
        case ("GET", "/drive/v3/about"):
            var space: [String: String] = ["usage": String(used)]
            space["limit"] = quota.map { String($0) }
            return try reply(
                url,
                ["user": ["permissionId": "account-" + account], "storageQuota": space]
            )
        case ("GET", "/drive/v3/files"):
            let start = value("pageToken").flatMap { Int($0) } ?? 0
            let wanted = value("q").map {
                $0.dropFirst("name = '".count).dropLast().replacingOccurrences(of: "\\'", with: "'")
                    .replacingOccurrences(of: "\\\\", with: "\\")
            }
            let stored = stored.filter { file in
                guard let wanted else {
                    return hidden.map { file.name.hasPrefix($0.start) } != true
                }
                return file.name == wanted
            }
            let page = stored.dropFirst(start).prefix(3).map(Self.describe)
            var body: [String: Any] = ["files": page]
            if start + 3 < stored.count {
                body["nextPageToken"] = String(start + (repeats ? 1 : 3))
            } else if wanted == nil, let now = hidden {
                hidden = now.lists > 1 ? (now.start, now.lists - 1) : nil
            }
            return try reply(url, body)
        case ("POST", "/upload/drive/v3/files"):
            let body = try JSONSerialization.jsonObject(with: request.httpBody ?? Data())
            nextID += 1
            let session = "/session/\(nextID)"
            sessions[session] = (
                account, (body as? [String: Any])?["name"] as? String ?? ""
            )
            return reply(
                url,
                200,
                Data(),
                ["Location": "https://www.googleapis.com" + session]
            )
        case ("POST", let path) where path.hasSuffix("/copy"):
            guard let found = stored.first(where: { path.hasSuffix("/" + $0.id + "/copy") }) else {
                return reply(url, 404, Data())
            }
            let body = try JSONSerialization.jsonObject(with: request.httpBody ?? Data())
            let wanted = body as? [String: Any]
            guard wanted?["parents"] as? [String] == ["appDataFolder"],
                let name = wanted?["name"] as? String
            else { return reply(url, 400, Data()) }
            if let quota, used + Int64(found.data.count) > quota {
                return reply(url, 403, Data("storageQuotaExceeded".utf8))
            }
            add(name, found.data, in: account)
            guard let saved = accounts[account]?.last else { throw URLError(.unknown) }
            return try reply(url, Self.describe(saved))
        case ("PUT", let path):
            guard let session = sessions[path], session.account == account, let file else {
                return reply(url, 404, Data())
            }
            let data = try Data(contentsOf: file)
            if let quota, used + Int64(data.count) > quota {
                return reply(url, 403, Data("storageQuotaExceeded".utf8))
            }
            add(session.name, data, in: account)
            guard let saved = accounts[account]?.last else { throw URLError(.unknown) }
            return try reply(url, Self.describe(saved))
        case ("GET", let path):
            guard let found = stored.first(where: { path.hasSuffix("/" + $0.id) }) else {
                return reply(url, 404, Data())
            }
            return reply(url, 200, found.data)
        case ("DELETE", let path):
            accounts[account]?.removeAll { path.hasSuffix("/" + $0.id) }
            return reply(url, 204, Data())
        default:
            return reply(url, 400, Data())
        }
    }

    private static func describe(_ file: Stored) -> [String: Any] {
        [
            "id": file.id, "name": file.name, "size": String(file.data.count),
            "md5Checksum": Insecure.MD5.hash(data: file.data)
                .map { String(format: "%02x", $0) }.joined(),
            "createdTime": String(format: "2027-01-01T00:00:00.%06dZ", file.made),
        ]
    }

    private func reply(_ url: URL, _ body: [String: Any]) throws -> (Data, URLResponse) {
        reply(url, 200, try JSONSerialization.data(withJSONObject: body))
    }

    private func reply(
        _ url: URL,
        _ status: Int,
        _ body: Data,
        _ headers: [String: String] = [:]
    ) -> (Data, URLResponse) {
        let response = HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: nil,
            headerFields: headers
        )
        return (body, response ?? URLResponse())
    }
}
