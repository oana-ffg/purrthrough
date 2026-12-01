import CryptoKit
import Foundation
import Synchronization
import Testing
@testable import PurrthroughCore

struct IssueProofOfWorkTests {
    @Test func difficultyCountsHighBitsAcrossByteBoundaries() {
        #expect(IssueProofOfWork.meetsDifficulty([0xff], difficulty: 0))
        #expect(IssueProofOfWork.meetsDifficulty([0x00, 0xff], difficulty: 8))
        #expect(!IssueProofOfWork.meetsDifficulty([0x01, 0x00], difficulty: 8))
        #expect(IssueProofOfWork.meetsDifficulty([0x00, 0x0f], difficulty: 12))
        #expect(!IssueProofOfWork.meetsDifficulty([0x00, 0x10], difficulty: 12))
        #expect(!IssueProofOfWork.meetsDifficulty([0x00], difficulty: 12))
        #expect(IssueProofOfWork.meetsDifficulty([0x00, 0x00, 0x00, 0xff], difficulty: 24))
    }

    @Test(arguments: [0, 8, 12]) func solvesTokenColonNonce(difficulty: Int) async throws {
        let token = "purrthrough-v1-test"
        let now = Date(timeIntervalSince1970: 0)
        let challenge = IssueChallenge(token: token, difficulty: difficulty, deadline: now.addingTimeInterval(30))
        let nonce = try await IssueProofOfWork.solve(challenge, now: { now })
        let digest = Array(SHA256.hash(data: Data("\(token):\(nonce)".utf8)))
        if difficulty == 0 {
            #expect(nonce == "0")
        } else {
            #expect(nonce == (difficulty == 8 ? "530" : "2013"))
            #expect(digest[0] == 0)
            if difficulty == 12 { #expect(digest[1] & 0xf0 == 0) }
        }
    }

    @Test func solverChecksInjectedClockWhileHashing() async {
        let deadline = Date(timeIntervalSince1970: 30)
        let clockReads = Mutex(0)
        let challenge = IssueChallenge(token: "purrthrough-v1-test", difficulty: 8, deadline: deadline)
        await #expect(throws: IssueProofOfWork.Expired.self) {
            try await IssueProofOfWork.solve(challenge, now: {
                clockReads.withLock { reads in
                    reads += 1
                    // The first valid nonce is 530, so let hashing start before advancing the clock.
                    return reads <= 2 ? deadline.addingTimeInterval(-1) : deadline
                }
            })
        }
    }

    @Test func expiredAndCancelledChallengesNeverProduceANonce() async {
        await #expect(throws: IssueProofOfWork.Expired.self) {
            try await IssueProofOfWork.solve(.init(token: "expired", difficulty: 0, deadline: .distantPast), now: { .now })
        }
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await IssueProofOfWork.solve(.init(token: "cancelled", difficulty: 24, deadline: .distantFuture), now: { .now })
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        await #expect(throws: IssueIntakeError.unexpectedResponse) {
            try await IssueProofOfWork.solve(.init(token: "bad difficulty", difficulty: 25, deadline: .distantFuture), now: { .now })
        }
    }
}
