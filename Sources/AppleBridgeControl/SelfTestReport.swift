import Foundation

/// What `apple-bridge test reminders` or `apple-bridge test notes` reports: every write the bridge makes to the
/// app, run in lists or folders of its own.
public struct SelfTestReport: Sendable, Codable, Equatable {
    public struct Check: Sendable, Codable, Equatable {
        public let name: String
        public let passed: Bool
        public let detail: String

        package init(name: String, passed: Bool, detail: String) {
            self.name = name
            self.passed = passed
            self.detail = detail
        }
    }

    public let request: String
    public let passed: Bool
    public let checks: [Check]
    public let system: String
    public let finishedAt: Date

    package init(request: String, passed: Bool, checks: [Check], system: String, finishedAt: Date) {
        self.request = request
        self.passed = passed
        self.checks = checks
        self.system = system
        self.finishedAt = finishedAt
    }
}
