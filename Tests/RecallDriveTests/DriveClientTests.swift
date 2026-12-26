import Foundation
import Testing

@testable import RecallDrive

private final class FakeDrive: DriveTransport, @unchecked Sendable {
    struct Answer {
        var status: Int
        var headers: [String: String] = [:]
        var body = ""
    }

    private let lock = NSLock()
    private var answers: [Answer]
    private var requests: [URLRequest] = []
    private var files: [URL] = []

    init(_ answers: [Answer]) {
        self.answers = answers
    }

    var recorded: [URLRequest] { lock.withLock { requests } }
    var uploadedFiles: [URL] { lock.withLock { files } }

    func data(for request: URLRequest) async throws -> (Data, URLResponse) {
        answer(request, file: nil)
    }

    func upload(for request: URLRequest, fromFile file: URL) async throws
        -> (Data, URLResponse)
    {
        answer(request, file: file)
    }

    func download(for request: URLRequest) async throws -> (URL, URLResponse) {
        let (body, response) = answer(request, file: nil)
        let file = FileManager.default.temporaryDirectory
            .appendingPathComponent("recall-download-\(UUID().uuidString)")
        try body.write(to: file)
        return (file, response)
    }

    private func answer(_ request: URLRequest, file: URL?) -> (Data, URLResponse) {
        lock.withLock {
            requests.append(request)
            if let file { files.append(file) }
            let next = answers.isEmpty ? Answer(status: 500) : answers.removeFirst()
            let url = request.url ?? URL(fileURLWithPath: "/")
            let response =
                HTTPURLResponse(
                    url: url,
                    statusCode: next.status,
                    httpVersion: nil,
                    headerFields: next.headers
                ) ?? URLResponse()
            return (Data(next.body.utf8), response)
        }
    }
}

private func client(_ drive: FakeDrive) -> DriveClient {
    DriveClient(transport: drive, accessToken: { "token-1" })
}

private func temporaryFile(_ text: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("recall-drive-\(UUID().uuidString).enc")
    try Data(text.utf8).write(to: url)
    return url
}

private let sessionAddress = "https://www.googleapis.com/upload/drive/v3/files?upload_id=abc"

@Test func anUploadGoesToTheAppFolderAndIsCheckedAgainstTheFile() async throws {
    let file = try temporaryFile("encrypted bytes")
    defer { try? FileManager.default.removeItem(at: file) }
    let md5 = try DriveClient.md5(of: file)
    let drive = FakeDrive([
        .init(status: 200, headers: ["Location": sessionAddress]),
        .init(
            status: 200,
            body: #"{"id":"f1","name":"a.mov.enc","size":"15","md5Checksum":"\#(md5)"}"#
        ),
    ])

    let uploaded = try await client(drive).upload(file, name: "a.mov.enc")

    #expect(uploaded == DriveFile(id: "f1", name: "a.mov.enc", size: 15, md5Checksum: md5))
    let requests = drive.recorded
    #expect(requests.map(\.httpMethod) == ["POST", "PUT"])
    #expect(requests[0].url?.query?.contains("uploadType=resumable") == true)
    #expect(requests[0].value(forHTTPHeaderField: "Authorization") == "Bearer token-1")
    #expect(requests[0].value(forHTTPHeaderField: "X-Upload-Content-Length") == "15")
    #expect(
        String(decoding: requests[0].httpBody ?? Data(), as: UTF8.self)
            == #"{"name":"a.mov.enc","parents":["appDataFolder"]}"#
    )
    #expect(requests[1].url?.absoluteString == sessionAddress)
    #expect(drive.uploadedFiles == [file])
}

private final class Tokens: @unchecked Sendable {
    private let lock = NSLock()
    private var number = 1
    private var dropped: [String] = []

    var refused: [String] { lock.withLock { dropped } }
    func current() -> String { lock.withLock { "token-\(number)" } }

    func refuse(_ token: String) {
        lock.withLock {
            dropped.append(token)
            number += 1
        }
    }
}

@Test func anUploadAndADownloadGoOnWithANewToken() async throws {
    let file = try temporaryFile("encrypted bytes")
    defer { try? FileManager.default.removeItem(at: file) }
    let md5 = try DriveClient.md5(of: file)
    let saved = #"{"id":"f1","name":"a.mov.enc","size":"15","md5Checksum":"\#(md5)"}"#
    let drive = FakeDrive([
        .init(status: 200, headers: ["Location": sessionAddress]), .init(status: 401),
        .init(status: 200, body: saved), .init(status: 401, body: "no"),
        .init(status: 200, body: "encrypted bytes"),
    ])
    let tokens = Tokens()
    let client = DriveClient(
        transport: drive,
        accessToken: { tokens.current() },
        refused: { tokens.refuse($0) }
    )
    let folder = try downloadFolder()
    defer { try? FileManager.default.removeItem(at: folder) }

    let uploaded = try await client.upload(file, name: "a.mov.enc")
    try await client.download(uploaded, to: folder.appendingPathComponent("a"))

    #expect(tokens.refused == ["token-1", "token-2"])
    #expect(try contents(of: folder) == ["a"])
    #expect(
        drive.recorded.map { $0.value(forHTTPHeaderField: "Authorization") }
            == [1, 1, 2, 2, 3].map { "Bearer token-\($0)" }
    )
}

@Test func anUploadThatDoesNotMatchTheFileIsDeletedAndFails() async throws {
    let file = try temporaryFile("encrypted bytes")
    defer { try? FileManager.default.removeItem(at: file) }
    let drive = FakeDrive([
        .init(status: 200, headers: ["Location": sessionAddress]),
        .init(
            status: 200,
            body: #"{"id":"f1","name":"a.mov.enc","size":"15","md5Checksum":"0000"}"#
        ),
        .init(status: 204),
    ])

    await #expect(throws: DriveError.uploadMismatch(name: "a.mov.enc")) {
        try await client(drive).upload(file, name: "a.mov.enc")
    }
    let last = drive.recorded.last
    #expect(last?.httpMethod == "DELETE")
    #expect(last?.url?.path == "/drive/v3/files/f1")
}

private func reason(_ text: String) -> String {
    #"{"error":{"errors":[{"reason":"\#(text)"}]}}"#
}

@Test(arguments: [
    (401, "", DriveError.signedOut),
    (403, reason("storageQuotaExceeded"), DriveError.driveFull),
    (403, reason("userRateLimitExceeded"), DriveError.http(status: 403)),
    (500, "", DriveError.http(status: 500)),
])
func driveRefusalsBecomeClearErrors(status: Int, body: String, expected: DriveError) async {
    let drive = FakeDrive([.init(status: status, body: body)])

    await #expect(throws: expected) {
        try await client(drive).list()
    }
}

@Test func listingFollowsEveryPage() async throws {
    let drive = FakeDrive([
        .init(status: 200, body: #"{"files":[{"id":"a","name":"1"}],"nextPageToken":"p2"}"#),
        .init(
            status: 200,
            body: #"{"incompleteSearch":false,"files":[{"id":"b","name":"2","size":"9"}]}"#
        ),
    ])

    let files = try await client(drive).list()

    #expect(files == [DriveFile(id: "a", name: "1"), DriveFile(id: "b", name: "2", size: 9)])
    let queries = drive.recorded.map { $0.url?.query ?? "" }
    #expect(queries.allSatisfy { $0.contains("spaces=appDataFolder") })
    for request in drive.recorded {
        let url = try #require(request.url)
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        let fields = try #require(query?.first { $0.name == "fields" }?.value)
        #expect(fields.split(separator: ",").contains("incompleteSearch"))
    }
    #expect(!queries[0].contains("pageToken") && queries[1].contains("pageToken=p2"))
}

@Test func aFileNamedOnTwoPagesIsListedOnce() async throws {
    let drive = FakeDrive([
        .init(
            status: 200,
            body: #"{"files":[{"id":"a","name":"1"},{"id":"b","name":"2"},{"id":"","name":"3"}],"#
                + #""nextPageToken":"p2"}"#
        ),
        .init(
            status: 200,
            body: #"{"files":[{"id":"b","name":"2"},{"id":"c","name":"2"},{"id":"","name":"4"}]}"#
        ),
    ])
    #expect(try await client(drive).list().map(\.id) == ["a", "b", "", "c", ""])
}

@Test(arguments: ["", " ", "\n\t", " bad", "bad/id", "\u{0}", ".", ".."])
func deletingAnInvalidIDNeverSendsARequest(id: String) async {
    let drive = FakeDrive([.init(status: 404)])
    await #expect(throws: DriveError.invalidFileID) { try await client(drive).delete(id: id) }
    #expect(drive.recorded.isEmpty)
}

@Test func deletingAFileThatIsAlreadyGoneSucceeds() async throws {
    let drive = FakeDrive([.init(status: 404)])

    try await client(drive).delete(id: "gone")

    #expect(drive.recorded.map(\.httpMethod) == ["DELETE"])
}

private func downloadFolder() throws -> URL {
    let folder = FileManager.default.temporaryDirectory
        .appendingPathComponent("recall-download-tests-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    return folder
}

private func contents(of folder: URL) throws -> [String] {
    try FileManager.default.contentsOfDirectory(atPath: folder.path).sorted()
}

@Test func aDownloadIsCheckedAndThenMovedIntoPlace() async throws {
    let source = try temporaryFile("encrypted bytes")
    defer { try? FileManager.default.removeItem(at: source) }
    let md5 = try DriveClient.md5(of: source)
    let folder = try downloadFolder()
    let destination = folder.appendingPathComponent("a.mov.enc")
    let drive = FakeDrive([.init(status: 200, body: "encrypted bytes")])
    let file = DriveFile(id: "f1", name: "a.mov.enc", size: 15, md5Checksum: md5)

    try await client(drive).download(file, to: destination)

    #expect(try Data(contentsOf: destination) == Data("encrypted bytes".utf8))
    #expect(try contents(of: folder) == ["a.mov.enc"])
    #expect(drive.recorded.first?.url?.path == "/drive/v3/files/f1")
    #expect(drive.recorded.first?.url?.query == "alt=media")
    #expect(drive.recorded.first?.value(forHTTPHeaderField: "Authorization") == "Bearer token-1")
}

@Test func aDownloadThatDoesNotMatchLeavesNothingBehind() async throws {
    let folder = try downloadFolder()
    let destination = folder.appendingPathComponent("a.mov.enc")
    let drive = FakeDrive([.init(status: 200, body: "encrypted bytes")])
    let file = DriveFile(id: "f1", name: "a.mov.enc", size: 15, md5Checksum: "0000")

    await #expect(throws: DriveError.downloadMismatch(name: "a.mov.enc")) {
        try await client(drive).download(file, to: destination)
    }
    #expect(try contents(of: folder).isEmpty)
}

@Test func aDownloadNeverReplacesAFileThatIsThere() async throws {
    let source = try temporaryFile("encrypted bytes")
    defer { try? FileManager.default.removeItem(at: source) }
    let md5 = try DriveClient.md5(of: source)
    let folder = try downloadFolder()
    let destination = folder.appendingPathComponent("a.mov.enc")
    try Data("kept".utf8).write(to: destination)
    let drive = FakeDrive([.init(status: 200, body: "encrypted bytes")])
    let file = DriveFile(id: "f1", name: "a.mov.enc", size: 15, md5Checksum: md5)

    await #expect(throws: (any Error).self) {
        try await client(drive).download(file, to: destination)
    }
    #expect(try Data(contentsOf: destination) == Data("kept".utf8))
    #expect(try contents(of: folder) == ["a.mov.enc"])
}

@Test func answersFromGoogleAreNeverKeptOnDisk() {
    let configuration = SessionTransport().session.configuration
    #expect(configuration.urlCache == nil)
    #expect(configuration.httpCookieStorage !== HTTPCookieStorage.shared)
}
