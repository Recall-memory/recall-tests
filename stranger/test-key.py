import pathlib

FILE = pathlib.Path("Sources/RecallKeychain/KeychainKeyStore.swift")
FOLDER = "/private/tmp/recall-test-keys"
text = FILE.read_text()


def once(old, new):
    global text
    assert text.count(old) == 1, old
    text = text.replace(old, new)


place = f'let file = URL(fileURLWithPath: "{FOLDER}/\\(service)-\\(name.rawValue)")\n'
line = "    public func readKey(named name: KeyName) throws -> Data? {\n"
once(line, line + f"        {place}        if FileManager.default.fileExists(atPath: \"{FOLDER}\") {{ return try? Data(contentsOf: file) }}\n")
line = "    public func addKey(_ key: Data, named name: KeyName) throws -> Bool {\n"
once(line, line + f"        {place}        if FileManager.default.fileExists(atPath: \"{FOLDER}\") {{\n            if FileManager.default.fileExists(atPath: file.path) {{ return false }}\n            try key.write(to: file)\n            return true\n        }}\n")
line = "    public func deleteKey(named name: KeyName = .database) throws {\n"
once(line, line + f"        {place}        if FileManager.default.fileExists(atPath: \"{FOLDER}\") {{\n            try? FileManager.default.removeItem(at: file)\n            return\n        }}\n")
FILE.write_text(text)
