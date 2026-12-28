import Foundation
import Testing
@testable import PurrthroughCore

struct IssueReportTests {
    private let reportID = UUID()

    private func fields(message: String = "Audio stopped") -> IssueReportFields {
        IssueReportFields(message: message)
    }

    private func details(_ fields: IssueReportFields) throws -> IssueReportDetails {
        try IssueReportDetails(fields: fields, appVersion: " v0.2.0 ", os: " macOS 15.1.0 ")
    }

    @Test func diagnosticsDefaultOffAndOptionalFieldsAreOmitted() throws {
        let fields = fields()
        #expect(!fields.includeLogs)
        let body = try details(fields).encoded(reportID: reportID, token: "opaque", nonce: "0")
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(Set(json.keys) == ["reportId", "challengeToken", "challengeNonce", "project", "appVersion", "os",
                                   "message", "includeLogs"])
        #expect(json["reportId"] as? String == reportID.uuidString)
        #expect(reportID.uuidString.split(separator: "-")[2].hasPrefix("4"))
        #expect(json["challengeToken"] as? String == "opaque")
        #expect(json["challengeNonce"] as? String == "0")
        #expect(json["project"] as? String == "purrthrough")
        #expect(json["appVersion"] as? String == "0.2.0")
        #expect(json["os"] as? String == "macOS 15.1.0")
        #expect(json["message"] as? String == "Audio stopped")
        #expect(json["includeLogs"] as? Bool == false)
    }

    @Test func optedInPayloadUsesExactPreviewAndCopyExcludesItAndReplyEmail() throws {
        var fields = IssueReportFields(summary: " A short summary ", message: " First line\nSecond line ”🐈” ",
                                       replyTo: "me+bug@example.com", diagnostics: "Review this\nExactly this")
        let body = try details(fields).encoded(reportID: reportID, token: "opaque", nonce: "0")
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        #expect(json["includeLogs"] as? Bool == true)
        #expect(json["logs"] as? String == fields.diagnostics)
        #expect(json["replyTo"] as? String == "me+bug@example.com")
        #expect(json["summary"] as? String == "A short summary")
        #expect(json["message"] as? String == "First line\nSecond line ”🐈”")

        let copied = fields.fallbackText(reportID: reportID, appVersion: "0.2.0", os: "macOS 15.1.0")
        for required in [fields.summary, fields.message, "purrthrough", "0.2.0", "macOS 15.1.0", reportID.uuidString] {
            #expect(copied.contains(required))
        }
        #expect(!copied.contains(try #require(fields.diagnostics)))
        #expect(!copied.contains(fields.replyTo))

        fields.diagnostics = nil
        #expect(!fields.includeLogs)
        #expect(try details(fields).logs == nil)
    }

    @Test func validationUsesUTF16AndRejectsWorkerInvalidLineAndEmailValues() throws {
        #expect(try details(fields(message: String(repeating: "🐈", count: 2_000))).message.utf16.count == 4_000)
        #expect(throws: IssueIntakeError.description) { try details(fields(message: String(repeating: "🐈", count: 2_001))) }
        #expect(throws: IssueIntakeError.description) { try details(fields(message: "\n \u{FEFF}\t")) }
        let message = "Audio stopped"
        #expect(throws: IssueIntakeError.summary) { try details(IssueReportFields(summary: "No audio\r\n", message: message)) }
        #expect(throws: IssueIntakeError.summary) { try details(IssueReportFields(summary: String(repeating: "🐈", count: 81), message: message)) }
        for address in ["no-at.example.com", "A Name <me@example.com>", "x@example.com,me@example.com", "café@example.com",
                        "x\r\n@example.com", "me@-host.example", "x..x@example.com", String(repeating: "x", count: 65) + "@example.com"] {
            #expect(throws: IssueIntakeError.email) { try details(IssueReportFields(message: message, replyTo: address)) }
        }
        #expect(try details(IssueReportFields(message: message, replyTo: " \t ")).replyTo == nil)
        #expect(throws: IssueIntakeError.version) { try IssueReportDetails(fields: fields(), appVersion: "v", os: "macOS") }
        #expect(throws: IssueIntakeError.os) { try IssueReportDetails(fields: fields(), appVersion: "1", os: "macOS\n") }
    }

    @Test func diagnosticBytesAndTotalEscapedJSONBytesHaveSeparateCaps() throws {
        var draft = fields()
        draft.diagnostics = String(repeating: "é", count: 25_000)
        let accepted = try details(draft)
        #expect(accepted.logs?.utf8.count == IssueReportDetails.maxLogBytes)
        let ordinaryBody = try accepted.encoded(reportID: reportID, token: "", nonce: "0")
        let exactToken = String(repeating: "x", count: IssueReportDetails.maxBodyBytes - ordinaryBody.count)
        #expect(try accepted.encoded(reportID: reportID, token: exactToken, nonce: "0").count == 65_536)
        #expect(throws: IssueIntakeError.bodyTooLarge) {
            try accepted.encoded(reportID: reportID, token: exactToken, nonce: "01")
        }
        draft.diagnostics?.append("x")
        #expect(throws: IssueIntakeError.bodyTooLarge) { try details(draft) }
        draft.diagnostics = String(repeating: "\"\n", count: 25_000)
        let escaped = try details(draft)
        #expect(throws: IssueIntakeError.bodyTooLarge) { try escaped.encoded(reportID: reportID, token: "opaque", nonce: "0") }
    }

    @Test func retryHistoryRestoresUnchangedDetailsAndProtectsDifferentBytes() throws {
        let now = Date.now
        var history = IssueReportHistory()
        let original = try details(fields(message: "Café"))
        let first = try history.attempt(for: original, at: now)
        history.record(.network, for: original)
        let didExpireAt = now.addingTimeInterval(IssueReportAttempt.retryWindow)
        history.edited()
        let changed = try details(fields(message: "Cafe\u{301}"))
        let second = try history.attempt(for: changed, at: now)
        #expect(second.id != first.id)
        history.edited()
        #expect(history.id(for: original) == first.id)
        #expect(try history.attempt(for: original, at: didExpireAt.addingTimeInterval(-1)).id == first.id)
        #expect(throws: IssueIntakeError.retryExpired) { try history.attempt(for: original, at: didExpireAt) }
        #expect(history.failure(for: original, at: didExpireAt) == .retryExpired)
    }

    @Test func rateLimitPersistsAcrossEditsAndConflictNeedsExplicitNewID() throws {
        let now = Date.now
        let retryAt = now.addingTimeInterval(30)
        var history = IssueReportHistory()
        let original = try details(fields())
        let edited = try details(fields(message: "Audio came back then stopped"))
        let first = try history.attempt(for: original, at: now)
        history.record(.rateLimited(retryAt), for: original)
        history.edited()
        #expect(throws: IssueIntakeError.rateLimited(retryAt)) { try history.attempt(for: edited, at: now) }
        #expect(history.failure(for: edited, at: now) == .rateLimited(retryAt))
        #expect(try history.attempt(for: original, at: retryAt).id == first.id)
        history.record(.conflict, for: original)
        #expect(throws: IssueIntakeError.conflict) { try history.attempt(for: original, at: retryAt) }
        history.startSeparateReport(for: original)
        #expect(try history.attempt(for: original, at: retryAt).id != first.id)
    }

    @Test func aDuplicateOrPendingReportDoesNotBlockADifferentOne() throws {
        let now = Date.now
        let retryAt = now.addingTimeInterval(3_600)
        for failure in [IssueIntakeError.duplicateReport(retryAt), .pending(retryAt)] {
            var history = IssueReportHistory()
            let original = try details(fields())
            let different = try details(fields(message: "The volume slider does nothing"))
            let first = try history.attempt(for: original, at: now)
            history.record(failure, for: original)
            history.edited()
            #expect(history.failure(for: different, at: now) == nil)
            #expect(try history.attempt(for: different, at: now).id != first.id)
            // The same report still has to wait.
            #expect(history.failure(for: original, at: now) == failure)
            #expect(throws: failure) { try history.attempt(for: original, at: now) }
        }
    }
}
