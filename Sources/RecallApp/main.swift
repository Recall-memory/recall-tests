import Foundation

guard ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true",
    let folder = ProcessInfo.processInfo.environment["WINDOW_PICTURES"]
else {
    print("This only runs on GitHub's Macs.")
    exit(EXIT_FAILURE)
}
WindowPictures.run(into: URL(fileURLWithPath: folder))
