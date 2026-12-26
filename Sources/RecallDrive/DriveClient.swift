import CryptoKit
import Foundation

public struct DriveClient: Sendable {
    public typealias TokenSource = @Sendable () async throws -> String
    public typealias RefusedToken = @Sendable (String) async -> Void

    static let host = "www.googleapis.com"
    static let filesPath = "/drive/v3/files"
    static let uploadPath = "/upload/drive/v3/files"
    static let appFolder = "appDataFolder"
    static let fileFields = "id,name,size,md5Checksum,createdTime"

    let transport: any DriveTransport
    let accessToken: TokenSource
    let refused: RefusedToken?

    public init(
        transport: any DriveTransport = SessionTransport(),
        accessToken: @escaping TokenSource,
        refused: RefusedToken? = nil
    ) {
        self.transport = transport
        self.accessToken = accessToken
        self.refused = refused
    }

    public func upload(
        _ file: URL,
        name: String,
        holding bytes: Int64 = 0
    ) async throws -> DriveFile {
        var file = file
        file.removeAllCachedResourceValues()
        let size = Int64(try file.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
        guard size >= bytes else { throw CocoaError(.fileReadCorruptFile) }
        let md5 = try Self.md5(of: file)
        var start = try await request(
            "POST",
            Self.uploadPath,
            ["uploadType": "resumable", "fields": Self.fileFields]
        )
        start.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        start.setValue("application/octet-stream", forHTTPHeaderField: "X-Upload-Content-Type")
        start.setValue(String(size), forHTTPHeaderField: "X-Upload-Content-Length")
        start.httpBody = try JSONSerialization.data(
            withJSONObject: ["name": name, "parents": [Self.appFolder]],
            options: [.sortedKeys]
        )
        let (_, started) = try await send(start)
        guard let address = started.value(forHTTPHeaderField: "Location"),
            let session = URL(string: address)
        else { throw DriveError.noUploadAddress }
        var put = URLRequest(url: session)
        put.httpMethod = "PUT"
        put.setValue("application/octet-stream", forHTTPHeaderField: "Content-Type")
        put.setValue(
            start.value(forHTTPHeaderField: "Authorization"),
            forHTTPHeaderField: "Authorization"
        )
        let (body, response) = try await answer(put) {
            try await transport.upload(for: $0, fromFile: file)
        }
        try Self.check(body, response)
        let uploaded = try JSONDecoder().decode(DriveFile.self, from: body)
        guard uploaded.size == size, uploaded.md5Checksum == md5 else {
            try? await delete(id: uploaded.id)
            throw DriveError.uploadMismatch(name: name)
        }
        return uploaded
    }

    public func list(named name: String) async throws -> [DriveFile] {
        let quoted = name.replacingOccurrences(of: "\\", with: "\\\\")
            .replacingOccurrences(of: "'", with: "\\'")
        return try await list(matching: "name = '\(quoted)'").filter { $0.name == name }
    }

    public func list() async throws -> [DriveFile] { try await list(matching: nil) }

    private func list(matching filter: String?) async throws -> [DriveFile] {
        var files: [DriveFile] = []
        var seen: Set<String> = []
        var pageToken: String?
        repeat {
            var query = [
                "spaces": Self.appFolder,
                "pageSize": "1000",
                "fields": "nextPageToken,incompleteSearch,files(\(Self.fileFields))",
            ]
            query["pageToken"] = pageToken
            query["q"] = filter
            let (body, _) = try await send(try await request("GET", Self.filesPath, query))
            let page = try JSONDecoder().decode(Page.self, from: body)
            guard page.incompleteSearch != true else { throw DriveError.incompleteListing }
            files += page.files.filter { $0.id.isEmpty || seen.insert($0.id).inserted }
            pageToken = page.nextPageToken
        } while pageToken != nil
        return files
    }

    public func download(_ file: DriveFile, to destination: URL) async throws {
        let call = try await request("GET", Self.filesPath + "/" + file.id, ["alt": "media"])
        let (downloaded, response) = try await answer(call) {
            let answer = try await transport.download(for: $0)
            if Self.isRefused(answer.1) { try? FileManager.default.removeItem(at: answer.0) }
            return answer
        }
        defer { try? FileManager.default.removeItem(at: downloaded) }
        let partial = destination.deletingLastPathComponent()
            .appendingPathComponent(".\(UUID().uuidString).partial")
        defer { try? FileManager.default.removeItem(at: partial) }
        try FileManager.default.moveItem(at: downloaded, to: partial)
        try Self.check(Data(), response)
        let size = try partial.resourceValues(forKeys: [.fileSizeKey]).fileSize.map { Int64($0) }
        guard size == file.size, try Self.md5(of: partial) == file.md5Checksum else {
            throw DriveError.downloadMismatch(name: file.name)
        }
        try FileManager.default.moveItem(at: partial, to: destination)
    }

    public func delete(id: String) async throws {
        try Self.check(id: id)
        let call = try await request("DELETE", Self.filesPath + "/" + id, [:])
        let (body, response) = try await answer(call) { try await transport.data(for: $0) }
        if (response as? HTTPURLResponse)?.statusCode == 404 { return }
        try Self.check(body, response)
    }

    public func copy(_ file: DriveFile, name: String) async throws -> DriveFile {
        try Self.check(id: file.id)
        var call = try await request(
            "POST",
            Self.filesPath + "/" + file.id + "/copy",
            ["fields": Self.fileFields]
        )
        call.setValue("application/json; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        call.httpBody = try JSONSerialization.data(
            withJSONObject: ["name": name, "parents": [Self.appFolder]],
            options: [.sortedKeys]
        )
        let (body, response) = try await answer(call) { try await transport.data(for: $0) }
        if let status = (response as? HTTPURLResponse)?.statusCode, [400, 403].contains(status),
            !Self.isLimit(body)
        {
            throw DriveError.copyRefused
        }
        try Self.check(body, response)
        let copied = try JSONDecoder().decode(DriveFile.self, from: body)
        guard copied.name == name, let size = copied.size, size == file.size,
            let checksum = copied.md5Checksum, checksum == file.md5Checksum
        else {
            try? await delete(id: copied.id)
            throw DriveError.uploadMismatch(name: name)
        }
        return copied
    }

    private static func isLimit(_ body: Data) -> Bool {
        let text = String(decoding: body, as: UTF8.self).lowercased()
        return ["storagequotaexceeded", "ratelimitexceeded", "limitexceeded"]
            .contains(where: text.contains)
    }

    private static func check(id: String) throws {
        guard !id.isEmpty, id != ".", id != "..", !id.contains("/"),
            id.rangeOfCharacter(from: .whitespacesAndNewlines.union(.controlCharacters)) == nil
        else { throw DriveError.invalidFileID }
    }

    private struct Page: Decodable {
        var files: [DriveFile]
        var nextPageToken: String?
        var incompleteSearch: Bool?
    }

    func request(_ method: String, _ path: String, _ query: [String: String])
        async throws -> URLRequest
    {
        var parts = URLComponents()
        parts.scheme = "https"
        parts.host = Self.host
        parts.path = path
        if !query.isEmpty {
            parts.queryItems = query.sorted { $0.key < $1.key }.map {
                URLQueryItem(name: $0.key, value: $0.value)
            }
        }
        guard let url = parts.url else { throw DriveError.badAddress(path) }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(try await accessToken())", forHTTPHeaderField: "Authorization")
        return request
    }

    func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (body, response) = try await answer(request) { try await transport.data(for: $0) }
        try Self.check(body, response)
        guard let http = response as? HTTPURLResponse else { throw DriveError.notHTTP }
        return (body, http)
    }

    private func answer<Body>(
        _ request: URLRequest,
        _ ask: (URLRequest) async throws -> (Body, URLResponse)
    ) async throws -> (Body, URLResponse) {
        let first = try await ask(request)
        let used = request.value(forHTTPHeaderField: "Authorization") ?? ""
        guard Self.isRefused(first.1), let refused, used.hasPrefix("Bearer ") else { return first }
        await refused(String(used.dropFirst("Bearer ".count)))
        var again = request
        again.setValue("Bearer \(try await accessToken())", forHTTPHeaderField: "Authorization")
        return try await ask(again)
    }

    private static func isRefused(_ response: URLResponse) -> Bool {
        (response as? HTTPURLResponse)?.statusCode == 401
    }

    static func check(_ body: Data, _ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else { throw DriveError.notHTTP }
        switch http.statusCode {
        case 200..<300:
            return
        case 401:
            throw DriveError.signedOut
        case 403 where String(decoding: body, as: UTF8.self).contains("storageQuotaExceeded"):
            throw DriveError.driveFull
        default:
            throw DriveError.http(status: http.statusCode)
        }
    }

    public static func md5(of file: URL) throws -> String {
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        var hash = Insecure.MD5()
        while try autoreleasepool(invoking: {
            guard let chunk = try handle.read(upToCount: 1024 * 1024), !chunk.isEmpty else {
                return false
            }
            hash.update(data: chunk)
            return true
        }) {}
        return hash.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
