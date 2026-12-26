import Foundation

public func failureText(_ label: String, _ details: @autoclosure () -> String) -> String {
    ProcessInfo.processInfo.environment["CI"] == nil ? "\(label), \(details())" : label
}
