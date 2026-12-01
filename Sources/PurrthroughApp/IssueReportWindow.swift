import AppKit
import SwiftUI

@MainActor
final class IssueReportWindow: NSObject, NSWindowDelegate {
    private let playthrough: PlaythroughController
    private let model = IssueReportModel()
    private var window: NSWindow?
    private var aboutWindow: NSWindow?

    init(playthrough: PlaythroughController) {
        self.playthrough = playthrough
    }

    func show() {
        if window?.isVisible != true, model.submitted { model.clear() }
        if window == nil {
            let view = IssueReportView(model: model, snapshot: { [playthrough, model] in
                playthrough.issueDiagnostics(appVersion: model.appVersion)
            }) { [weak self] in
                self?.window?.close()
            }
            let newWindow = NSWindow(contentViewController: NSHostingController(rootView: view))
            newWindow.title = "Report Issue"
            newWindow.isReleasedWhenClosed = false
            newWindow.delegate = self
            newWindow.center()
            window = newWindow
        }
        reveal(window)
    }

    func showAbout() {
        if aboutWindow == nil {
            let view = VStack(spacing: 12) {
                Image(nsImage: NSApp.applicationIconImage).resizable().frame(width: 64, height: 64)
                    .accessibilityHidden(true)
                Text("Purrthrough").font(.title2.bold())
                Text("Version \(model.appVersion)").foregroundStyle(.secondary)
                if let copyright = Bundle.main.object(forInfoDictionaryKey: "NSHumanReadableCopyright") as? String {
                    Text(copyright).font(.footnote)
                }
                Button("Report Issue…") { [weak self] in self?.show() }
            }
            .padding(24)
            .frame(width: 350)
            let newWindow = NSWindow(contentViewController: NSHostingController(rootView: view))
            newWindow.title = "About Purrthrough"
            newWindow.isReleasedWhenClosed = false
            newWindow.center()
            aboutWindow = newWindow
        }
        reveal(aboutWindow)
    }

    private func reveal(_ window: NSWindow?) {
        NSApp.activate()
        window?.makeKeyAndOrderFront(nil)
    }

    func windowWillClose(_ notification: Notification) {
        model.cancelSubmission()
        if model.isLoadingDiagnostics { model.removeDiagnostics() }
    }
}

@MainActor
@Observable
private final class IssueReportModel {
    let appVersion = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
    let os = {
        let version = ProcessInfo.processInfo.operatingSystemVersion
        return "macOS \(version.majorVersion).\(version.minorVersion).\(version.patchVersion)"
    }()

    var fields = IssueReportFields() {
        didSet {
            formError = nil
            copied = nil
            history.edited()
        }
    }
    private(set) var submitted = false
    private(set) var diagnosticsNotice: String?
    private(set) var copied: String?
    private var formError: IssueIntakeError?
    private var history = IssueReportHistory()
    private var submission: Task<Void, Never>?
    private var diagnostics: Task<Void, Never>?
    private let client = IssueIntakeClient()

    var isSubmitting: Bool { submission != nil }
    var isLoadingDiagnostics: Bool { diagnostics != nil }
    var includesDiagnostics: Bool { isLoadingDiagnostics || fields.includeLogs }

    private func reportDetails() throws -> IssueReportDetails {
        try IssueReportDetails(fields: fields, appVersion: appVersion, os: os)
    }

    func failure(at date: Date) -> IssueIntakeError? {
        history.failure(for: try? reportDetails(), at: date) ?? formError
    }

    func loadDiagnostics(_ snapshot: IssueDiagnostics) {
        guard !includesDiagnostics else { return }
        diagnosticsNotice = nil
        diagnostics = Task { [weak self] in
            let reader = Task.detached(priority: .userInitiated) { try IssueDiagnosticLog.recentEntries() }
            let result = await withTaskCancellationHandler {
                await reader.result
            } onCancel: {
                reader.cancel()
            }
            guard !Task.isCancelled, let self else { return }
            switch result {
            case .success(let logs): fields.diagnostics = snapshot.preview(logs: logs)
            case .failure:
                fields.diagnostics = snapshot.preview(logs: [])
                diagnosticsNotice = "Recent log entries are unavailable. The preview shows the diagnostics that can be included."
            }
            diagnostics = nil
        }
    }

    func removeDiagnostics() {
        diagnostics?.cancel()
        diagnostics = nil
        diagnosticsNotice = nil
        fields.diagnostics = nil
    }

    func submit() {
        guard !isSubmitting, !isLoadingDiagnostics, !submitted else { return }
        let attempt: IssueReportAttempt
        do {
            attempt = try history.attempt(for: reportDetails(), at: .now)
        } catch {
            formError = error as? IssueIntakeError ?? .unexpectedResponse
            return
        }
        formError = nil
        submission = Task {
            defer { submission = nil }
            do {
                try await client.submit(attempt)
                submitted = true
            } catch {
                let failure: IssueIntakeError = error is CancellationError ? .cancelled
                    : error as? IssueIntakeError ?? .unexpectedResponse
                history.record(failure, for: attempt.details)
            }
        }
    }

    func cancelSubmission() {
        submission?.cancel()
    }

    func startSeparateReport() {
        guard let details = try? reportDetails() else { return }
        history.startSeparateReport(for: details)
        formError = nil
    }

    func copyReport() {
        let details = try? reportDetails()
        copy(fields.fallbackText(reportID: history.id(for: details),
                                 appVersion: details?.appVersion ?? appVersion, os: os),
             confirmation: "Report copied.")
    }

    func copyDiagnostics() {
        guard let text = fields.diagnostics else { return }
        copy(text, confirmation: "Diagnostics copied.")
    }

    private func copy(_ text: String, confirmation: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        copied = pasteboard.setString(text, forType: .string) ? confirmation : "Couldn’t copy to the clipboard."
    }

    func clear() {
        removeDiagnostics()
        fields = IssueReportFields()
        submitted = false
        history = IssueReportHistory()
    }
}

private struct IssueReportView: View {
    @Bindable var model: IssueReportModel
    let snapshot: () -> IssueDiagnostics
    let close: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            if model.submitted {
                Label("Your report was submitted.", systemImage: "checkmark.circle.fill")
                    .font(.headline)
                Button("Done", action: close)
                    .keyboardShortcut(.defaultAction)
            } else {
                form
                    .disabled(model.isSubmitting)
                TimelineView(.periodic(from: .now, by: 1)) { context in
                    submissionControls(at: context.date)
                }
            }
        }
        .padding(20)
        .frame(width: 560)
    }

    private var form: some View {
        VStack(alignment: .leading, spacing: 12) {
            TextField("Summary (optional)", text: $model.fields.summary)
            VStack(alignment: .leading, spacing: 4) {
                Text("Description (required)")
                TextEditor(text: $model.fields.message)
                    .frame(height: 110)
                    .border(.quaternary)
                    .accessibilityLabel("Description (required)")
            }
            TextField("Reply email (optional)", text: $model.fields.replyTo)
            Toggle("Include diagnostic logs", isOn: Binding(get: { model.includesDiagnostics }, set: { enabled in
                if enabled { model.loadDiagnostics(snapshot()) } else { model.removeDiagnostics() }
            }))
            Text("Reports include your app version and macOS version even when diagnostic logs are off.")
                .font(.caption)
                .foregroundStyle(.secondary)
            if model.isLoadingDiagnostics {
                ProgressView("Preparing diagnostic preview…").controlSize(.small)
            }
            if let diagnostics = model.fields.diagnostics {
                Text("Diagnostics included with this report").font(.subheadline)
                ScrollView {
                    Text(verbatim: diagnostics)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(8)
                }
                .frame(height: 125)
                .background(.quaternary.opacity(0.35), in: .rect(cornerRadius: 4))
                if let notice = model.diagnosticsNotice { Text(notice).font(.caption).foregroundStyle(.secondary) }
            }
        }
    }

    private func submissionControls(at date: Date) -> some View {
        let failure = model.failure(at: date)
        let retryAt = failure?.retryAt
        let waiting = retryAt.map { date < $0 } ?? false
        return VStack(alignment: .leading, spacing: 8) {
            if model.isSubmitting {
                ProgressView("Submitting report…").controlSize(.small)
            } else if let failure {
                Text(failure.message).fixedSize(horizontal: false, vertical: true)
                if let retryAt, waiting {
                    Text("Retry available at \(retryAt.formatted(date: .abbreviated, time: .standard)).")
                        .foregroundStyle(.secondary)
                }
                if failure.isConflict {
                    Button("Start Separate Report") { model.startSeparateReport() }
                }
            }
            if !model.isSubmitting {
                HStack {
                    Button("Copy Report") { model.copyReport() }
                    if model.fields.includeLogs { Button("Copy Diagnostics") { model.copyDiagnostics() } }
                    Button("Open Public GitHub Issues") { NSWorkspace.shared.open(IssueReportDetails.issuesURL) }
                }
                if let copied = model.copied { Text(copied).font(.caption).foregroundStyle(.secondary) }
            }
            HStack {
                Spacer()
                if model.isSubmitting {
                    Button("Cancel Submission") { model.cancelSubmission() }
                        .keyboardShortcut(.cancelAction)
                } else {
                    Button(failure == nil ? "Submit Report" : "Try Again") { model.submit() }
                        .disabled(model.isLoadingDiagnostics || waiting || failure == .retryExpired || failure?.isConflict == true)
                }
            }
        }
    }
}
