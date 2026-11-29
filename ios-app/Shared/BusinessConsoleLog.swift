import Foundation

enum BusinessConsoleLog {
    static let enabled = ProcessInfo.processInfo.environment["ACTELL_BUSINESS_LOGS"] == "1"
}
