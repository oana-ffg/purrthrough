import CryptoKit
import Foundation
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
        let nonce = try await IssueProofOfWork.solve(.init(token: token, difficulty: difficulty, expiresAt: .now.addingTimeInterval(30)))
        let digest = Array(SHA256.hash(data: Data("\(token):\(nonce)".utf8)))
        if difficulty == 0 {
            #expect(nonce == "0")
        } else {
            #expect(nonce == (difficulty == 8 ? "530" : "2013"))
            #expect(digest[0] == 0)
            if difficulty == 12 { #expect(digest[1] & 0xf0 == 0) }
        }
    }

    @Test func expiredAndCancelledChallengesNeverProduceANonce() async {
        await #expect(throws: IssueProofOfWork.Expired.self) {
            try await IssueProofOfWork.solve(.init(token: "expired", difficulty: 0, expiresAt: .distantPast))
        }
        let cancelled = Task {
            withUnsafeCurrentTask { $0?.cancel() }
            return try await IssueProofOfWork.solve(.init(token: "cancelled", difficulty: 24, expiresAt: .distantFuture))
        }
        await #expect(throws: CancellationError.self) { try await cancelled.value }
        await #expect(throws: IssueIntakeError.unexpectedResponse) {
            try await IssueProofOfWork.solve(.init(token: "bad difficulty", difficulty: 25, expiresAt: .distantFuture))
        }
    }
}
