import AppKit

var virtual: Int32 = 0
var length = MemoryLayout<Int32>.size
guard sysctlbyname("kern.hv_vmm_present", &virtual, &length, nil, 0) == 0, virtual == 1 else {
    print("Only for cloud Macs.")
    exit(3)
}

func line(_ value: [String: Any]) {
    let data = (try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
    print(String(decoding: data, as: UTF8.self))
}

switch CommandLine.arguments.dropFirst().first ?? "" {
case "windows":
    let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]]
    let owners = Set((list ?? []).compactMap { $0[kCGWindowOwnerName as String] as? String })
    line(["answered": list != nil, "owners": owners.sorted()])
case "apps":
    let web = URL(string: "https://localhost/")!
    var found: [String: Any] = [
        "web": NSWorkspace.shared.urlsForApplications(toOpen: web).map(\.path).sorted(),
        "default": NSWorkspace.shared.urlForApplication(toOpen: web)?.path ?? "none",
        "account": Int(getuid()),
    ]
    for name in CommandLine.arguments.dropFirst(2) {
        found[name] = NSWorkspace.shared.urlsForApplications(withBundleIdentifier: name).map(\.path).sorted()
    }
    line(found)
default:
    exit(2)
}
