import Foundation
import Testing
@testable import PurrthroughCore

struct IssueDiagnosticsTests {
    @Test func diagnosticPreviewAcceptsOnlyFixedEntriesAndTypedMetadata() {
        let diagnostics = IssueDiagnostics(appVersion: "0.2.0",
            macOSVersion: OperatingSystemVersion(majorVersion: 15, minorVersion: 1, patchVersion: 2),
            audioFailure: .outputStalled, format: .init(inputRate: 48_000, inputChannels: 1, playbackChannels: 2))
        let privateLines = ["Input render failed at /Users/alex/Music/song.wav", "Playing to Alex’s Headphones",
                            "Capturing uid=personal-device-uid", "Authorization: Bearer private-token",
                            "Playback started\nCookie: session=private-value", "https://example.com?token=private-key"]
        let preview = diagnostics.preview(logs: privateLines + [IssueAudioEvent.captureStarted.rawValue])
        #expect(preview.contains("Purrthrough version: 0.2.0"))
        #expect(preview.contains("macOS version: 15.1.2"))
        #expect(preview.contains("Recent audio failure: Output stalled"))
        #expect(preview.contains("48000.0 Hz input, 1 capture channel(s), 2 playback source channels"))
        #expect(preview.hasSuffix("Recent Purrthrough log entries:\n- Capture started"))
        for fragment in ["/Users", "alex", "Alex", "uid=", "private-", "Authorization", "Cookie", "https:"] {
            #expect(!preview.contains(fragment))
        }
    }

    @Test func logEntryCountIsBoundedAndInvalidMetadataIsOmitted() {
        let diagnostics = IssueDiagnostics(appVersion: "1.0/private/token", macOSVersion: ProcessInfo.processInfo.operatingSystemVersion,
            audioFailure: nil, format: .init(inputRate: .infinity, inputChannels: 1, playbackChannels: 2))
        let preview = diagnostics.preview(logs: [IssueAudioEvent.inputStalled.rawValue]
            + Array(repeating: IssueAudioEvent.outputStalled.rawValue, count: 100))
        #expect(preview.split(separator: "\n").filter { $0.hasPrefix("- ") }.count == IssueDiagnostics.logLimit)
        #expect(!preview.contains("Input stalled"))
        #expect(!preview.contains("/private/token"))
        #expect(!preview.contains("Audio format:"))
        #expect(preview.utf8.count < IssueReportDetails.maxLogBytes)
    }
}
