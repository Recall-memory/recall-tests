import Foundation

struct RequestGuard: Sendable {
    var port: @Sendable () -> UInt16?
    var allowedOrigins: [String]
    var token: @Sendable () -> String?
    var readOnlyToken: @Sendable (String) -> String

    func authorize(_ request: HTTPRequest, needsToken: Bool) throws -> String? {
        guard let port = port() else { throw APIError.unauthorized }
        let allowedHosts = ["127.0.0.1:\(port)", "localhost:\(port)"]
        guard let host = request.headers["host"]?.lowercased(), allowedHosts.contains(host) else {
            throw APIError(
                status: 403,
                code: "bad_host",
                message: "The Host header must be 127.0.0.1:\(port) or localhost:\(port)."
            )
        }
        if let origin = request.headers["origin"], origin != "http://\(host)",
            !allowedOrigins.contains(origin)
        {
            throw APIError(
                status: 403,
                code: "origin_not_allowed",
                message: "Requests from web pages are refused. To allow \(origin), add it to "
                    + "\"server\": {\"allowedOrigins\": [...]} in the file that "
                    + "`recall config path` prints, unless that command says it is missing."
            )
        }
        guard needsToken else { return nil }
        guard let current = token() else { throw APIError.unauthorized }
        if sends(current, in: request) { return current }
        guard sends(readOnlyToken(current), in: request) else { throw APIError.unauthorized }
        guard request.method == "GET" else { throw APIError.readOnlyToken }
        return nil
    }

    private func sends(_ expected: String, in request: HTTPRequest) -> Bool {
        guard let header = request.headers["authorization"] else {
            return false
        }
        let prefix = "Bearer "
        guard header.hasPrefix(prefix) else { return false }
        return Self.constantTimeEqual(String(header.dropFirst(prefix.count)), expected)
    }

    static func constantTimeEqual(_ left: String, _ right: String) -> Bool {
        let leftBytes = Array(left.utf8)
        let rightBytes = Array(right.utf8)
        guard leftBytes.count == rightBytes.count else { return false }
        var difference: UInt8 = 0
        for index in leftBytes.indices {
            difference |= leftBytes[index] ^ rightBytes[index]
        }
        return difference == 0
    }

    func corsHeaders(for request: HTTPRequest) -> [String: String] {
        guard let origin = request.headers["origin"], allowedOrigins.contains(origin) else {
            return [:]
        }
        return [
            "Access-Control-Allow-Origin": origin,
            "Access-Control-Allow-Headers": "Authorization, Content-Type",
            "Access-Control-Allow-Methods": "GET, POST",
            "Vary": "Origin",
        ]
    }
}
