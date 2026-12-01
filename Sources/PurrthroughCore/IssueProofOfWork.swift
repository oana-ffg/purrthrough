import CryptoKit
import Foundation

struct IssueChallenge: Sendable {
    let token: String
    let difficulty: Int
    let deadline: Date
}

enum IssueProofOfWork {
    struct Expired: Error {}

    static func meetsDifficulty<Digest: Sequence>(_ digest: Digest, difficulty: Int) -> Bool where Digest.Element == UInt8 {
        guard difficulty >= 0 else { return false }
        var remaining = difficulty
        if remaining == 0 { return true }
        for byte in digest {
            let zeros = byte.leadingZeroBitCount
            if zeros >= remaining { return true }
            if zeros < 8 { return false }
            remaining -= 8
        }
        return false
    }

    static func solve(_ challenge: IssueChallenge, now: @escaping @Sendable () -> Date) async throws -> String {
        guard (0...24).contains(challenge.difficulty) else { throw IssueIntakeError.unexpectedResponse }
        try Task.checkCancellation()
        guard now() < challenge.deadline else { throw Expired() }
        if challenge.difficulty == 0 { return "0" }

        let worker = Task.detached(priority: .userInitiated) {
            var prefix = SHA256()
            prefix.update(data: Data((challenge.token + ":").utf8))
            var counter: UInt64 = 0
            while true {
                if counter.isMultiple(of: 256) {
                    try Task.checkCancellation()
                    guard now() < challenge.deadline else { throw Expired() }
                }
                let nonce = String(counter)
                var hash = prefix
                hash.update(data: Data(nonce.utf8))
                if meetsDifficulty(hash.finalize(), difficulty: challenge.difficulty) { return nonce }
                counter += 1
            }
        }
        return try await withTaskCancellationHandler {
            let nonce = try await worker.value
            try Task.checkCancellation()
            return nonce
        } onCancel: {
            worker.cancel()
        }
    }
}
