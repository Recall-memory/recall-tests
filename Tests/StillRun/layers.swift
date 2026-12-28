import CoreGraphics
import Foundation

let all = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
for window in all {
    let layer = window["kCGWindowLayer"] as? Int ?? 0
    let owner = window["kCGWindowOwnerName"] as? String ?? "?"
    let bounds = window["kCGWindowBounds"] as? [String: Double] ?? [:]
    guard owner == "Window Server" || layer != 0 else { continue }
    print("layer \(layer) \(owner) \(Int(bounds["Width"] ?? 0))x\(Int(bounds["Height"] ?? 0))")
}
