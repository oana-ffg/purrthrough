import Foundation

struct IssueReportFields {
    var summary = ""
    var message = ""
    var replyTo = ""
    var diagnostics: String?

    var includeLogs: Bool { diagnostics != nil }

    func fallbackText(reportID: UUID, appVersion: String, os: String) -> String {
        var lines = ["Project: \(IssueReportDetails.project)", "Version: \(appVersion)", "OS: \(os)",
                     "Report ID: \(reportID.uuidString)", ""]
        if !summary.isEmpty { lines += ["Summary: \(summary)", ""] }
        lines.append(message)
        return lines.joined(separator: "\n")
    }
}

struct IssueReportDetails: Hashable, Sendable {
    static let project = "purrthrough"
    static let issuesURL = URL(string: "https://github.com/oana-ffg/purrthrough/issues")!
    static let maxBodyBytes = 65_536
    static let maxLogBytes = 50_000

    let appVersion: String
    let os: String?
    let summary: String?
    let message: String
    let replyTo: String?
    let logs: String?

    // Match JavaScript String.trim() in the v1 validator, including its BOM rule.
    private static let whitespace = CharacterSet(charactersIn:
        "\u{0009}\u{000A}\u{000B}\u{000C}\u{000D}\u{0020}\u{00A0}\u{1680}\u{2000}\u{2001}\u{2002}\u{2003}\u{2004}\u{2005}\u{2006}\u{2007}\u{2008}\u{2009}\u{200A}\u{2028}\u{2029}\u{202F}\u{205F}\u{3000}\u{FEFF}")
    private static let emailPattern = #"\A[A-Za-z0-9!#$%&'*+/=?^_`{|}~-]+(?:\.[A-Za-z0-9!#$%&'*+/=?^_`{|}~-]+)*@(?:[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\.)+[A-Za-z0-9](?:[A-Za-z0-9-]{0,61}[A-Za-z0-9])?\z"#

    init(fields: IssueReportFields, appVersion: String, os: String) throws {
        let version = appVersion.trimmingCharacters(in: Self.whitespace)
        let unprefixed = version.hasPrefix("v") || version.hasPrefix("V") ? String(version.dropFirst()) : version
        guard !appVersion.utf8.contains(10), !appVersion.utf8.contains(13),
              let normalized = try Self.line(unprefixed, max: 64, error: .version) else { throw IssueIntakeError.version }
        self.appVersion = normalized
        self.os = try Self.line(os, max: 120, error: .os)
        summary = try Self.line(fields.summary, max: 160, error: .summary)
        message = fields.message.trimmingCharacters(in: Self.whitespace)
        guard (1...4_000).contains(message.utf16.count) else { throw IssueIntakeError.description }
        replyTo = try Self.line(fields.replyTo, max: 254, error: .email)
        if let replyTo {
            guard replyTo.range(of: Self.emailPattern, options: .regularExpression) != nil,
                  let at = replyTo.firstIndex(of: "@"), replyTo[..<at].utf8.count <= 64 else {
                throw IssueIntakeError.email
            }
        }
        logs = fields.diagnostics
        if let logs, logs.utf8.count > Self.maxLogBytes { throw IssueIntakeError.bodyTooLarge }
    }

    private static func line(_ value: String, max: Int, error: IssueIntakeError) throws -> String? {
        guard !value.utf8.contains(10), !value.utf8.contains(13) else { throw error }
        let trimmed = value.trimmingCharacters(in: whitespace)
        guard trimmed.utf16.count <= max else { throw error }
        return trimmed.isEmpty ? nil : trimmed
    }

    // Swift String equality folds canonically equivalent spellings. The Worker
    // checks the exact report content when reconciling an unresolved attempt.
    private var bytes: [Data?] {
        [appVersion, os, summary, message, replyTo, logs].map { $0.map { Data($0.utf8) } }
    }

    static func == (left: Self, right: Self) -> Bool { left.bytes == right.bytes }

    func hash(into hasher: inout Hasher) { hasher.combine(bytes) }

    func encoded(reportID: UUID, token: String, nonce: String) throws -> Data {
        struct Body: Encodable {
            let reportId: String
            let challengeToken: String
            let challengeNonce: String
            let project: String
            let appVersion: String
            let os: String?
            let summary: String?
            let message: String
            let replyTo: String?
            let includeLogs: Bool
            let logs: String?
        }

        let encoder = JSONEncoder()
        encoder.outputFormatting = .withoutEscapingSlashes
        let body = try encoder.encode(Body(reportId: reportID.uuidString, challengeToken: token,
            challengeNonce: nonce, project: Self.project, appVersion: appVersion, os: os, summary: summary,
            message: message, replyTo: replyTo, includeLogs: logs != nil, logs: logs))
        guard body.count <= Self.maxBodyBytes else { throw IssueIntakeError.bodyTooLarge }
        return body
    }

}

struct IssueReportAttempt: Sendable {
    static let retryWindow: TimeInterval = 23 * 60 * 60

    let id: UUID
    let details: IssueReportDetails
    let started: Date
    var failure: IssueIntakeError?

    func checkRetry(at now: Date) throws {
        guard now < started.addingTimeInterval(Self.retryWindow) else { throw IssueIntakeError.retryExpired }
        if let failure, failure.isConflict || (failure.retryAt.map { now < $0 } ?? false) {
            throw failure
        }
    }
}

/// Delivery state stays in memory with the form. Reverting an edit recovers the
/// previous ID and retry deadline for those exact report details.
struct IssueReportHistory {
    private var draftID = UUID()
    private var attempts: [IssueReportDetails: IssueReportAttempt] = [:]
    private var cooldown: IssueIntakeError?

    mutating func edited() { draftID = UUID() }

    func id(for details: IssueReportDetails?) -> UUID {
        details.flatMap { attempts[$0]?.id } ?? draftID
    }

    func failure(for details: IssueReportDetails?, at now: Date) -> IssueIntakeError? {
        let attempt = details.flatMap { attempts[$0] }
        if let attempt, now >= attempt.started.addingTimeInterval(IssueReportAttempt.retryWindow) {
            return .retryExpired
        }
        if let cooldown, let retryAt = cooldown.retryAt, retryAt > now { return cooldown }
        return attempt?.failure
    }

    mutating func attempt(for details: IssueReportDetails, at now: Date) throws -> IssueReportAttempt {
        if let cooldown, let retryAt = cooldown.retryAt, now < retryAt { throw cooldown }
        let attempt = attempts[details] ?? IssueReportAttempt(id: draftID, details: details, started: now)
        try attempt.checkRetry(at: now)
        attempts[details] = attempt
        return attempt
    }

    mutating func record(_ failure: IssueIntakeError, for details: IssueReportDetails) {
        attempts[details]?.failure = failure
        if failure.retryAt != nil, !failure.concernsOnlyThisReport { cooldown = failure }
    }

    mutating func startSeparateReport(for details: IssueReportDetails) {
        guard attempts[details]?.failure == .conflict else { return }
        attempts.removeValue(forKey: details)
        edited()
    }
}
