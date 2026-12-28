import Foundation

public enum MCPStdio {
    public static func run(
        _ server: MCPServer,
        drain: MCPDrain? = nil,
        reopen: () -> MCPServer? = { nil },
        readLine: () -> String? = { Swift.readLine(strippingNewline: true) },
        write: (Data) -> Void = { FileHandle.standardOutput.write($0) }
    ) async {
        var server = server
        while let line = readLine() {
            guard !line.trimmingCharacters(in: .whitespaces).isEmpty else { continue }
            guard drain?.begin() ?? true else { return }
            let message = Data(line.utf8)
            if server.lacksHistory(for: message), let found = reopen() { server = found }
            if let reply = await server.handle(message) {
                write(reply + Data("\n".utf8))
            }
            drain?.end()
        }
    }
}
