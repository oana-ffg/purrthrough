import Foundation
import Security

enum OwnerTokenLookup: Sendable, Equatable {
    case absent
    case present(String)
    case failed
}

enum IssueIntakeError: Error, Equatable {
    case version, os, summary, description, email
    case invalidChallenge, invalidReport, unauthorized, credentialError, conflict, bodyTooLarge, unexpectedResponse
    case pending(Date?), rateLimited(Date?), duplicateReport(Date?), deliveryFailed(Date), unavailable(Date?)
    case offline, network, retryExpired, cancelled

    var retryAt: Date? {
        switch self {
        case .pending(let date), .rateLimited(let date), .duplicateReport(let date), .unavailable(let date): date
        case .deliveryFailed(let date): date
        default: nil
        }
    }

    var isConflict: Bool { self == .conflict }

    /// The service matched this report's ID or content, so its delay says nothing
    /// about other reports. Rate limits and outages hold back every report.
    var concernsOnlyThisReport: Bool {
        switch self {
        case .pending, .duplicateReport: true
        default: false
        }
    }

    var message: String {
        switch self {
        case .version, .os: "Purrthrough couldn’t prepare its version information. You can report the issue on GitHub."
        case .summary: "Enter a summary on one line, up to 160 characters."
        case .description: "Enter a description between 1 and 4,000 characters."
        case .email: "Enter a single email address or leave the reply field blank."
        case .invalidChallenge: "The submission check expired or was rejected. Please try again."
        case .invalidReport: "The report service rejected the report. Check the fields and try again."
        case .unauthorized: "The local reporter token was rejected by the report service."
        case .credentialError: "Could not read the local reporter token from macOS Keychain."
        case .conflict: "This report ID is already in use for different details. You can start a separate report or use GitHub Issues."
        case .bodyTooLarge: "The report is too large. Shorten the description or turn off diagnostic logs, then try again."
        case .pending: "The service is still delivering this report. Please wait before retrying."
        case .rateLimited: "The report service has reached its submission limit. Please wait before retrying."
        case .duplicateReport: "An identical report was recently submitted or is still being delivered."
        case .deliveryFailed: "The service couldn’t confirm delivery. Please wait before retrying."
        case .unavailable: "The report service is temporarily unavailable. Please try again later."
        case .offline: "You’re offline. Reconnect and try again."
        case .network: "The connection to the report service failed. Please try again."
        case .retryExpired: "The earlier delivery outcome is unknown and the 23-hour retry window has ended. You can copy your report and use GitHub Issues."
        case .cancelled: "Submission was stopped. If delivery had already begun, it may still complete."
        case .unexpectedResponse: "The report service returned an unexpected response. Please try again later."
        }
    }
}

struct IssueIntakeClient: Sendable {
    typealias Transport = @Sendable (URLRequest) async throws -> (Data, HTTPURLResponse)
    typealias Solver = @Sendable (IssueChallenge, @escaping @Sendable () -> Date) async throws -> String
    typealias OwnerTokenProvider = @Sendable () async -> OwnerTokenLookup

    private static let challengeURL = URL(string: "https://issue-intake.firefungames.workers.dev/v1/challenge")!
    private static let reportsURL = URL(string: "https://issue-intake.firefungames.workers.dev/v1/reports")!
    private static let ownerTokenService = "com.firefungames.issue-intake"
    private static let ownerTokenAccount = "owner-token"

    private let transport: Transport
    private let solve: Solver
    private let now: @Sendable () -> Date
    private let ownerToken: OwnerTokenProvider

    init() {
        self.transport = Self.send
        self.solve = IssueProofOfWork.solve
        self.now = { .now }
        self.ownerToken = Self.readOwnerToken
    }

    init(transport: @escaping Transport, solve: @escaping Solver = IssueProofOfWork.solve,
         now: @escaping @Sendable () -> Date = { .now },
         ownerToken: @escaping OwnerTokenProvider = { .absent }) {
        self.transport = transport
        self.solve = solve
        self.now = now
        self.ownerToken = ownerToken
    }

    func submit(_ attempt: IssueReportAttempt) async throws {
        // Reject bodies that can't possibly fit before fetching a challenge. Check
        // again with the actual token and nonce, since both count toward the cap.
        _ = try attempt.details.encoded(reportID: attempt.id, token: "", nonce: "0")
        var refreshedExpiredChallenge = false
        var retriedInvalidChallenge = false
        while true {
            try Task.checkCancellation()
            try attempt.checkRetry(at: now())
            do {
                let challenge = try await fetchChallenge()
                guard now() < challenge.deadline else { throw IssueProofOfWork.Expired() }
                let nonce = try await solve(challenge, now)
                let body = try attempt.details.encoded(reportID: attempt.id, token: challenge.token, nonce: nonce)
                try Task.checkCancellation()
                let sendingAt = now()
                try attempt.checkRetry(at: sendingAt)
                guard sendingAt < challenge.deadline else { throw IssueProofOfWork.Expired() }
                try await post(body, reportID: attempt.id)
                return
            } catch is IssueProofOfWork.Expired {
                guard !refreshedExpiredChallenge else { throw IssueIntakeError.invalidChallenge }
                refreshedExpiredChallenge = true
            } catch IssueIntakeError.invalidChallenge {
                guard !retriedInvalidChallenge else { throw IssueIntakeError.invalidChallenge }
                retriedInvalidChallenge = true
            }
        }
    }

    private func fetchChallenge() async throws -> IssueChallenge {
        struct WireChallenge: Decodable {
            let token: String
            let difficulty: Int
            let expiresAt: String
        }
        let (data, response) = try await request(URLRequest(url: Self.challengeURL))
        let receivedAt = now()
        guard response.statusCode == 200 else { throw responseError(data, response) }
        guard let wire = try? JSONDecoder().decode(WireChallenge.self, from: data),
              !wire.token.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              (0...24).contains(wire.difficulty),
              let expiresAt = (try? Date.ISO8601FormatStyle(includingFractionalSeconds: true).parse(wire.expiresAt))
                ?? (try? Date.ISO8601FormatStyle().parse(wire.expiresAt)) else {
            throw IssueIntakeError.unexpectedResponse
        }
        // Compare timestamps from the same clock to derive the time left to solve.
        let serverDate = response.value(forHTTPHeaderField: "Date").flatMap(Self.parseHTTPDate)
        let timeToLive = serverDate.map { min(max(0, expiresAt.timeIntervalSince($0)), 300) } ?? 270
        return IssueChallenge(token: wire.token, difficulty: wire.difficulty,
                              deadline: receivedAt.addingTimeInterval(timeToLive))
    }

    private static func parseHTTPDate(_ value: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss 'GMT'"
        return formatter.date(from: value)
    }

    private func post(_ body: Data, reportID: UUID) async throws {
        struct Receipt: Decodable {
            let ok: Bool
            let reportId: String
            let duplicate: Bool?
        }
        var upload = URLRequest(url: Self.reportsURL)
        upload.httpMethod = "POST"
        upload.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if upload.url?.scheme == "https",
           upload.url?.host == Self.reportsURL.host {
            switch await ownerToken() {
            case .absent:
                break
            case .present(let raw):
                guard let token = Self.validatedToken(raw) else { throw IssueIntakeError.credentialError }
                upload.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            case .failed:
                throw IssueIntakeError.credentialError
            }
        }
        upload.httpBody = body
        let (data, response) = try await request(upload)
        guard [200, 201].contains(response.statusCode) else { throw responseError(data, response) }
        guard let receipt = try? JSONDecoder().decode(Receipt.self, from: data), receipt.ok,
              receipt.reportId.lowercased() == reportID.uuidString.lowercased(),
              response.statusCode == 201 || receipt.duplicate == true else {
            throw IssueIntakeError.unexpectedResponse
        }
    }

    private func responseError(_ data: Data, _ response: HTTPURLResponse) -> IssueIntakeError {
        struct Failure: Decodable {
            let error: String
            let retryAfterSeconds: Int?
        }
        let failure = try? JSONDecoder().decode(Failure.self, from: data)
        let receivedAt = now()
        let seconds = response.value(forHTTPHeaderField: "Retry-After").flatMap(Int.init) ?? failure?.retryAfterSeconds
        let retryAt = seconds.flatMap { $0 >= 0 ? receivedAt.addingTimeInterval(TimeInterval($0)) : nil }
        switch (response.statusCode, failure?.error) {
        case (400, "invalid_challenge"): return .invalidChallenge
        case (400, _): return .invalidReport
        case (401, _): return .unauthorized
        case (409, "report_pending"): return .pending(retryAt)
        case (409, "report_id_conflict"): return .conflict
        case (413, _): return .bodyTooLarge
        case (429, "duplicate_report"): return .duplicateReport(retryAt)
        case (429, _): return .rateLimited(retryAt)
        case (502, _): return .deliveryFailed(retryAt ?? receivedAt.addingTimeInterval(30))
        case (503, _): return .unavailable(retryAt)
        default: return .unexpectedResponse
        }
    }

    private func request(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        try Task.checkCancellation()
        do {
            let result = try await transport(request)
            try Task.checkCancellation()
            return result
        } catch {
            try Task.checkCancellation()
            if let error = error as? IssueIntakeError { throw error }
            if let error = error as? URLError, error.code == .notConnectedToInternet { throw IssueIntakeError.offline }
            throw IssueIntakeError.network
        }
    }

    private final class RejectRedirects: NSObject, URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask, willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest, completionHandler: @escaping @Sendable (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    private static let session: URLSession = {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieStorage = nil
        configuration.urlCredentialStorage = nil
        configuration.urlCache = nil
        configuration.timeoutIntervalForRequest = 30
        configuration.timeoutIntervalForResource = 60
        return URLSession(configuration: configuration, delegate: RejectRedirects(), delegateQueue: nil)
    }()

    private static func send(_ request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw IssueIntakeError.unexpectedResponse }
        return (data, http)
    }

    static func validatedToken(_ raw: String) -> String? {
        let trimmed = raw.trimmingCharacters(in: .newlines)
        guard !trimmed.isEmpty,
              trimmed.unicodeScalars.allSatisfy({ $0.value >= 0x21 && $0.value <= 0x7E }) else { return nil }
        return trimmed
    }

    private static func readOwnerToken() async -> OwnerTokenLookup {
        await Task.detached(priority: .utility) { readOwnerTokenSync() }.value
    }

    private static func readOwnerTokenSync() -> OwnerTokenLookup {
        let existsQuery: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: ownerTokenService,
            kSecAttrAccount as String: ownerTokenAccount,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne,
        ]
        var attrOut: CFTypeRef?
        let existsStatus = SecItemCopyMatching(existsQuery as CFDictionary, &attrOut)
        if existsStatus == errSecItemNotFound { return .absent }
        guard existsStatus == errSecSuccess else { return .failed }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/security")
        process.arguments = ["find-generic-password", "-s", ownerTokenService, "-a", ownerTokenAccount, "-w"]
        let pipe = Pipe()
        process.standardOutput = pipe
        process.standardError = FileHandle.nullDevice
        let done = DispatchSemaphore(value: 0)
        process.terminationHandler = { _ in done.signal() }
        do { try process.run() } catch { return .failed }
        if done.wait(timeout: .now() + .seconds(3)) == .timedOut {
            process.terminate()
            return .failed
        }
        if process.terminationStatus == 44 { return .absent }
        guard process.terminationStatus == 0,
              let text = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8),
              let token = validatedToken(text) else {
            return .failed
        }
        return .present(token)
    }
}
