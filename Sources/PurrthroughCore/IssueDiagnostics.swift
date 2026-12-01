import Foundation

enum IssueAudioEvent: String {
    case microphoneAccessNeeded = "Microphone permission needed"
    case inputUnavailable = "Selected input unavailable"
    case audioSetupFailed = "Audio setup failed"
    case inputRenderFailed = "Input render failed"
    case inputStalled = "Input stalled"
    case outputStalled = "Output stalled"
    case captureStarted = "Capture started"
    case playbackStarted = "Playback started"
}

struct IssueDiagnostics: Sendable {
    static let logLimit = 30
    static let recentInterval: TimeInterval = 15 * 60

    struct AudioFormat: Sendable {
        let inputRate: Double
        let inputChannels: Int
        let playbackChannels: Int
    }

    let appVersion: String
    let macOSVersion: OperatingSystemVersion
    let audioFailure: IssueAudioEvent?
    let format: AudioFormat?

    func preview(logs: [String]) -> String {
        let os = macOSVersion
        #if arch(arm64)
        let architecture = "arm64"
        #elseif arch(x86_64)
        let architecture = "x86_64"
        #else
        let architecture = "Unknown"
        #endif
        // The build version is the only externally supplied string in the
        // metadata. An unexpected value never reaches the diagnostic preview.
        let version = appVersion.range(of: #"\A[vV]?[0-9]+(?:\.[0-9]+)*\z"#, options: .regularExpression) != nil
            && appVersion.utf8.count <= 64 ? appVersion : "Unavailable"
        var lines = ["Purrthrough version: \(version)", "macOS version: \(os.majorVersion).\(os.minorVersion).\(os.patchVersion)",
                     "Architecture: \(architecture)", "Recent audio failure: \(audioFailure?.rawValue ?? "None")"]
        if let format, format.inputRate.isFinite, (8_000...1_000_000).contains(format.inputRate),
           (1...2).contains(format.inputChannels), format.playbackChannels == 2 {
            lines.append("Audio format: \(format.inputRate) Hz input, \(format.inputChannels) capture channel(s), \(format.playbackChannels) playback source channels")
        }
        // Never forward free-form log messages. Rebuild accepted entries from
        // fixed vocabulary, so paths, device IDs and unknown fields cannot leak.
        let safeLogs = logs.compactMap(IssueAudioEvent.init(rawValue:)).suffix(Self.logLimit)
        if !safeLogs.isEmpty {
            lines.append("Recent Purrthrough log entries:")
            lines += safeLogs.map { "- \($0.rawValue)" }
        }
        // Fixed vocabulary and a bounded entry count keep the full preview well
        // below both the diagnostics byte cap and the JSON escaping budget.
        return lines.joined(separator: "\n")
    }
}
