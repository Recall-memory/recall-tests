import Foundation

guard ProcessInfo.processInfo.environment["GITHUB_ACTIONS"] == "true" else {
    print("This only runs on GitHub's Macs.")
    exit(EXIT_FAILURE)
}
WindowCost.run()
