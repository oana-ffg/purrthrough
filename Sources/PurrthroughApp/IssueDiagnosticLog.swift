import Foundation
import OSLog

@MainActor
final class IssueDiagnosticLog {
    nonisolated private static let subsystem = "com.firefungames.purrthrough"
    nonisolated private static let category = "report-diagnostics"
    private let logger = Logger(subsystem: subsystem, category: category)
    private var lastLogged: [IssueAudioEvent: TimeInterval] = [:]
    private var lastFailure: (event: IssueAudioEvent, uptime: TimeInterval)?

    var recentFailure: IssueAudioEvent? {
        guard let lastFailure,
              ProcessInfo.processInfo.systemUptime - lastFailure.uptime < IssueDiagnostics.recentInterval else { return nil }
        return lastFailure.event
    }

    func record(_ event: IssueAudioEvent, failure: Bool = false) {
        let uptime = ProcessInfo.processInfo.systemUptime
        if failure { lastFailure = (event, uptime) }
        // Render errors can repeat every audio tick. Keep diagnostics bounded
        // without changing the existing local troubleshooting logs.
        if let last = lastLogged[event], uptime - last < 10 { return }
        lastLogged[event] = uptime
        logger.notice("\(event.rawValue, privacy: .public)")
    }

    nonisolated static func recentEntries() throws -> [String] {
        let store = try OSLogStore(scope: .currentProcessIdentifier)
        let since = Date.now.addingTimeInterval(-IssueDiagnostics.recentInterval)
        let predicate = NSPredicate(format: "subsystem == %@ AND category == %@", subsystem, category)
        let entries = try store.getEntries(at: store.position(date: since), matching: predicate)
        var recent: [String] = []
        for entry in entries {
            try Task.checkCancellation()
            guard entry.date >= since, let log = entry as? OSLogEntryLog,
                  let allowed = IssueAudioEvent(rawValue: log.composedMessage) else { continue }
            if recent.count == IssueDiagnostics.logLimit { recent.removeFirst() }
            recent.append(allowed.rawValue)
        }
        return recent
    }
}
