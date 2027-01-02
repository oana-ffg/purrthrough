import Foundation
import Testing
@testable import PurrthroughCore

struct IssueIntakeClientTests {
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)
    private static let fresh = Self.now.addingTimeInterval(300)
    private static let serverDateHeader = "Fri, 15 Jan 2027 08:00:00 GMT"

    private actor Server {
        enum Step: Sendable {
            case challenge(String, Date = IssueIntakeClientTests.fresh, Int = 0, dateHeader: String? = nil)
            case failure(Int, String, header: Int? = nil, body: Int? = nil)
            case receipt(Int, matchingID: Bool = true, lowercaseID: Bool = false)
            case network(URLError.Code)
        }

        private var steps: [Step]
        private(set) var requests: [URLRequest] = []

        init(_ steps: [Step]) { self.steps = steps }

        func send(_ request: URLRequest) throws -> (Data, HTTPURLResponse) {
            requests.append(request)
            let step = try #require(!steps.isEmpty ? steps.removeFirst() : nil)
            let status: Int
            var headers: [String: String] = [:]
            let body: [String: Any]
            switch step {
            case let .challenge(token, expiry, difficulty, dateHeader):
                status = 200
                headers["Date"] = dateHeader
                body = ["token": token, "expiresAt": expiry.formatted(Date.ISO8601FormatStyle(includingFractionalSeconds: true)),
                        "difficulty": difficulty]
            case let .failure(code, error, header, retrySeconds):
                status = code
                headers["Retry-After"] = header.map(String.init)
                var failure: [String: Any] = ["ok": false, "error": error, "message": "Wire error"]
                failure["retryAfterSeconds"] = retrySeconds
                body = failure
            case let .receipt(code, matchingID, lowercaseID):
                status = code
                let upload = try Self.upload(from: request)
                let reportID = matchingID ? try #require(upload["reportId"] as? String) : UUID().uuidString
                let id = lowercaseID ? reportID.lowercased() : reportID
                body = code == 200 ? ["ok": true, "reportId": id, "duplicate": true] : ["ok": true, "reportId": id]
            case let .network(code):
                throw URLError(code)
            }
            let url = try #require(request.url)
            let response = try #require(HTTPURLResponse(url: url, statusCode: status,
                httpVersion: nil, headerFields: headers))
            return (try JSONSerialization.data(withJSONObject: body), response)
        }

        static func upload(from request: URLRequest) throws -> [String: Any] {
            let data = try #require(request.httpBody)
            return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        }
    }

    private func attempt(started: Date = Self.now, diagnostics: String? = nil) throws -> IssueReportAttempt {
        let fields = IssueReportFields(message: "Input stopped", diagnostics: diagnostics)
        let reportID = try #require(UUID(uuidString: "01890F10-1234-4567-89AB-0123456789AB"))
        return try IssueReportAttempt(id: reportID, details: IssueReportDetails(fields: fields, appVersion: "0.2.0", os: "macOS 15"),
                                      started: started)
    }

    private func client(_ server: Server, now: Date = Self.now) -> IssueIntakeClient {
        IssueIntakeClient(transport: { try await server.send($0) }, now: { now })
    }

    @Test(arguments: [200, 201], [true, false]) func acceptsMatchingReceipts(status: Int, lowercaseID: Bool) async throws {
        let server = Server([.challenge("token"), .receipt(status, lowercaseID: lowercaseID)])
        let attempt = try attempt()
        try await client(server).submit(attempt)
        let requests = await server.requests
        #expect(requests.map(\.httpMethod) == ["GET", "POST"])
        #expect(requests.map { $0.url?.absoluteString } == [
            "https://issue-intake.firefungames.workers.dev/v1/challenge",
            "https://issue-intake.firefungames.workers.dev/v1/reports",
        ])
        let post = try #require(requests.last)
        #expect(post.value(forHTTPHeaderField: "Content-Type") == "application/json")
        let json = try Server.upload(from: post)
        #expect(json["reportId"] as? String == attempt.id.uuidString)
        #expect(json["challengeNonce"] as? String == "0")
    }

    @Test(arguments: [-600.0, 600.0]) func validChallengeSolvesWithClockSkew(offset: TimeInterval) async throws {
        let localTime = Self.now.addingTimeInterval(offset)
        let server = Server([.challenge("purrthrough-v1-test", Self.fresh, 8, dateHeader: Self.serverDateHeader),
                             .receipt(201)])
        try await client(server, now: localTime).submit(attempt(started: localTime))
        let requests = await server.requests
        #expect(requests.map(\.httpMethod) == ["GET", "POST"])
        let payload = try Server.upload(from: #require(requests.last))
        #expect(payload["challengeNonce"] as? String == "530")
    }

    @Test(arguments: [nil, 120, 600] as [TimeInterval?])
    func challengeDeadlineUsesBoundedServerLifetime(remaining: TimeInterval?) async throws {
        let expiresAt = Self.now.addingTimeInterval(remaining ?? 300)
        let dateHeader = remaining == nil ? nil : Self.serverDateHeader
        let server = Server([.challenge("token", expiresAt, dateHeader: dateHeader), .receipt(201)])
        let client = IssueIntakeClient(transport: { try await server.send($0) }, solve: { challenge, now in
            let expectedLifetime = remaining.map { min($0, 300) } ?? 270
            #expect(challenge.deadline == now().addingTimeInterval(expectedLifetime))
            return "0"
        }, now: { Self.now })
        try await client.submit(attempt())
    }

    @Test func rejectsMismatchedSuccessReceipt() async throws {
        let server = Server([.challenge("token"), .receipt(201, matchingID: false)])
        let attempt = try attempt()
        await #expect(throws: IssueIntakeError.unexpectedResponse) { try await client(server).submit(attempt) }
    }

    @Test func invalidChallengeRefreshesOnceWithSameIDAndDetails() async throws {
        let server = Server([.challenge("one"), .failure(400, "invalid_challenge"), .challenge("two"), .receipt(201)])
        let attempt = try attempt()
        try await client(server).submit(attempt)
        let requests = await server.requests
        #expect(requests.map(\.httpMethod) == ["GET", "POST", "GET", "POST"])
        let posts = try requests.filter { $0.httpMethod == "POST" }.map(Server.upload)
        #expect(posts.compactMap { $0["challengeToken"] as? String } == ["one", "two"])
        #expect(posts.compactMap { $0["reportId"] as? String } == [attempt.id.uuidString, attempt.id.uuidString])
        #expect(posts.compactMap { $0["message"] as? String } == ["Input stopped", "Input stopped"])

        let failing = Server([.challenge("one"), .failure(400, "invalid_challenge"),
                              .challenge("two"), .failure(400, "invalid_challenge")])
        await #expect(throws: IssueIntakeError.invalidChallenge) { try await client(failing).submit(attempt) }
        #expect(await failing.requests.count == 4)
    }

    @Test func expiryBeforeSendingRefreshesWithoutUploadingExpiredToken() async throws {
        let server = Server([.challenge("stale", Self.now.addingTimeInterval(-10), dateHeader: Self.serverDateHeader),
                             .challenge("fresh"), .receipt(201)])
        try await client(server).submit(attempt())
        let requests = await server.requests
        #expect(requests.map(\.httpMethod) == ["GET", "GET", "POST"])
        let payload = try Server.upload(from: #require(requests.last))
        #expect(payload["challengeToken"] as? String == "fresh")
    }

    @Test func expiryWhileSolvingRefreshesChallenge() async throws {
        let server = Server([.challenge("stale"), .challenge("fresh"), .receipt(201)])
        let client = IssueIntakeClient(transport: { try await server.send($0) }, solve: { challenge, _ in
            if challenge.token == "stale" { throw IssueProofOfWork.Expired() }
            return "0"
        }, now: { Self.now })
        try await client.submit(attempt())
        #expect(await server.requests.map(\.httpMethod) == ["GET", "GET", "POST"])
    }

    @Test func reportsErrorAndNeverAutomaticallyRetriesRateLimitedOrDuplicateReports() async throws {
        let retry = Self.now.addingTimeInterval(17)
        let cases: [(Server.Step, IssueIntakeError)] = [
            (.failure(400, "invalid_report"), .invalidReport),
            (.failure(400, "invalid_json"), .invalidReport),
            (.failure(409, "report_pending", header: 17, body: 99), .pending(retry)),
            (.failure(409, "report_id_conflict"), .conflict),
            (.failure(413, "body_too_large"), .bodyTooLarge),
            (.failure(415, "unsupported_media_type"), .unexpectedResponse),
            (.failure(429, "rate_limited", body: 17), .rateLimited(retry)),
            (.failure(429, "duplicate_report", header: 17), .duplicateReport(retry)),
            (.failure(502, "delivery_failed"), .deliveryFailed(Self.now.addingTimeInterval(30))),
            (.failure(503, "service_unavailable"), .unavailable(nil)),
            (.network(.notConnectedToInternet), .offline),
            (.network(.timedOut), .network),
        ]
        let attempt = try attempt()
        for (failure, expected) in cases {
            let server = Server([.challenge("token"), failure])
            await #expect(throws: expected) { try await client(server).submit(attempt) }
            #expect(await server.requests.count == 2)
        }
    }

    @Test func challengeRateLimitAndAmbiguousManualRetryPreserveID() async throws {
        let server = Server([.failure(429, "rate_limited", header: 60), .challenge("first"), .network(.networkConnectionLost),
                             .challenge("second"), .receipt(200)])
        let retryAt = Self.now.addingTimeInterval(60)
        var first = try attempt()
        let initial = first
        await #expect(throws: IssueIntakeError.rateLimited(retryAt)) { try await client(server).submit(initial) }
        first.failure = .rateLimited(retryAt)
        let throttled = first
        await #expect(throws: IssueIntakeError.rateLimited(retryAt)) { try await client(server).submit(throttled) }
        #expect(await server.requests.map(\.httpMethod) == ["GET"])
        await #expect(throws: IssueIntakeError.network) { try await client(server, now: retryAt).submit(throttled) }
        first.failure = .network
        try await client(server, now: retryAt).submit(first)
        let posts = try await server.requests.filter { $0.httpMethod == "POST" }.map(Server.upload)
        #expect(posts.compactMap { $0["challengeToken"] as? String } == ["first", "second"])
        #expect(posts.compactMap { $0["reportId"] as? String } == [first.id.uuidString, first.id.uuidString])
    }

    @Test func expiredAttemptAndBodyTooLargeAreBlockedBeforeNetworkIO() async throws {
        let server = Server([])
        let expired = try attempt(started: Self.now.addingTimeInterval(-IssueReportAttempt.retryWindow))
        await #expect(throws: IssueIntakeError.retryExpired) { try await client(server).submit(expired) }
        let oversized = try attempt(diagnostics: String(repeating: "\n", count: 50_000))
        await #expect(throws: IssueIntakeError.bodyTooLarge) { try await client(server).submit(oversized) }
        #expect(await server.requests.isEmpty)
    }

    @Test func exactBodySizeIsRecheckedWithRealChallenge() async throws {
        let server = Server([.challenge(String(repeating: "t", count: 20_000))])
        let attempt = try attempt(diagnostics: String(repeating: "x", count: 50_000))
        await #expect(throws: IssueIntakeError.bodyTooLarge) { try await client(server).submit(attempt) }
        #expect(await server.requests.map(\.httpMethod) == ["GET"])
    }

    @Test func cancelledSolverCannotPostEvenIfItReturnsANonce() async throws {
        let server = Server([.challenge("token")])
        let client = IssueIntakeClient(transport: { try await server.send($0) }, solve: { _, _ in
            withUnsafeCurrentTask { $0?.cancel() }
            return "0"
        }, now: { Self.now })
        let attempt = try attempt()
        let submission = Task { try await client.submit(attempt) }
        await #expect(throws: CancellationError.self) { try await submission.value }
        #expect(await server.requests.map(\.httpMethod) == ["GET"])
    }

    @Test func attachesOwnerBearerTokenOnlyToReportPostAndSurfacesUnauthorized() async throws {
        let server = Server([.challenge("tok"), .receipt(201)])
        let authed = IssueIntakeClient(
            transport: { try await server.send($0) },
            now: { Self.now },
            ownerToken: { .present("test_owner_token_123\n") }
        )
        try await authed.submit(try attempt())
        let requests = await server.requests
        #expect(requests.count == 2)
        #expect(requests[0].value(forHTTPHeaderField: "Authorization") == nil)
        #expect(requests[1].value(forHTTPHeaderField: "Authorization") == "Bearer test_owner_token_123")

        let rejected = Server([.challenge("tok2"), .failure(401, "unauthorized")])
        let rejectingClient = IssueIntakeClient(
            transport: { try await rejected.send($0) },
            now: { Self.now },
            ownerToken: { .present("revoked_token") }
        )
        await #expect(throws: IssueIntakeError.unauthorized) { try await rejectingClient.submit(try attempt()) }

        let credFailServer = Server([.challenge("tok3")])
        let credFailClient = IssueIntakeClient(
            transport: { try await credFailServer.send($0) },
            now: { Self.now },
            ownerToken: { .failed }
        )
        await #expect(throws: IssueIntakeError.credentialError) { try await credFailClient.submit(try attempt()) }
        #expect(await credFailServer.requests.map(\.httpMethod) == ["GET"])
        #expect(IssueIntakeClient.validatedToken("bad token\r\n") == nil)
    }
}
