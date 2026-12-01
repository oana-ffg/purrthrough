import AppKit
import ServiceManagement

/// The menu-bar cat and its menu. The menu is rebuilt each time it opens so the
/// device list and toggles always reflect the current state.
@MainActor
final class StatusItemController: NSObject, NSMenuDelegate {
    /// How long the input may be silent before the output is released.
    private static let releaseChoices: [(title: String, seconds: TimeInterval?)] = [
        ("Never", nil), ("After 10 Seconds", 10), ("After 30 Seconds", 30),
        ("After 1 Minute", 60), ("After 5 Minutes", 300),
    ]

    private let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
    private let playthrough: PlaythroughController
    private let updater: UpdateController
    private let issueReport: IssueReportWindow
    private var updateIssue: String?

    init(playthrough: PlaythroughController, updater: UpdateController) {
        self.playthrough = playthrough
        self.updater = updater
        issueReport = IssueReportWindow(playthrough: playthrough)
        super.init()
        let menu = NSMenu()
        menu.delegate = self
        item.menu = menu
        playthrough.onStatusChange = { [weak self] in self?.refreshIcon() }
        updater.onIssueChange = { [weak self] message in
            self?.updateIssue = message
            self?.refreshIcon()
        }
        refreshIcon()
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        if playthrough.status == .needsMicrophoneAccess {
            // Access may have been granted in System Settings since the last look.
            playthrough.reconcile()
        }
        menu.removeAllItems()
        menu.addItem(disabled(statusText))
        if playthrough.status == .needsMicrophoneAccess {
            menu.addItem(action("Open Microphone Settings…", #selector(openMicrophoneSettings)))
        }
        menu.addItem(toggle("Play Through", on: playthrough.isEnabled, #selector(togglePlaythrough)))
        let volume = NSMenuItem()
        volume.view = VolumeMenuView(volume: playthrough.volume, maximum: PlaybackGain.maximum) { [weak self] value in
            self?.playthrough.volume = value
        }
        menu.addItem(volume)
        menu.addItem(releaseWhenSilentItem())
        menu.addItem(.separator())

        menu.addItem(.sectionHeader(title: "Input"))
        do {
            let inputs = try playthrough.availableInputs()
            if inputs.isEmpty { menu.addItem(disabled("No input devices")) }
            for input in inputs {
                let title = input.isBluetooth ? "\(input.name) (Bluetooth: call quality)" : input.name
                let entry = toggle(title, on: input.uid == playthrough.selectedInputUID, #selector(chooseInput(_:)))
                entry.representedObject = input.uid
                menu.addItem(entry)
            }
        } catch {
            menu.addItem(disabled("Cannot list inputs: \(error.localizedDescription)"))
        }
        menu.addItem(.sectionHeader(title: "Output"))
        menu.addItem(disabled("Follows the system output"))
        menu.addItem(.separator())

        switch SMAppService.mainApp.status {
        case .requiresApproval:
            menu.addItem(action("Start at Login: Approve in System Settings…", #selector(openLoginItemsSettings)))
        default:
            menu.addItem(toggle("Start at Login", on: SMAppService.mainApp.status == .enabled, #selector(toggleLogin)))
        }
        menu.addItem(toggle("Update Automatically", on: updater.updatesAutomatically, #selector(toggleUpdates)))
        let check = action("Check for Updates…", #selector(checkForUpdates))
        check.isEnabled = updater.canCheckForUpdates
        menu.addItem(check)
        if let updateIssue { menu.addItem(disabled(updateIssue)) }
        menu.addItem(.separator())
        menu.addItem(action("Report Issue…", #selector(reportIssue)))
        menu.addItem(action("About Purrthrough", #selector(showAbout)))
        menu.addItem(action("Quit Purrthrough", #selector(quit), key: "q"))
    }

    private var statusText: String {
        switch playthrough.status {
        case .off: "Off"
        case .awaitingMicrophoneAccess: "Waiting for microphone permission"
        case .needsMicrophoneAccess: "Needs permission to hear the input"
        case .noInputChosen: "Choose an input below"
        case .waitingForInput(let name): "Waiting for \(name)"
        case .silent(let input): "\(input) is silent; output released"
        case .playing(let input, let output): "\(input) → \(output)"
        case .failed(let message): "Problem: \(message)"
        }
    }

    private func refreshIcon() {
        guard let button = item.button else { return }
        let image: NSImage?
        switch playthrough.status {
        case .playing, .silent, .off, .waitingForInput, .noInputChosen, .awaitingMicrophoneAccess:
            // The meowing cat; dimmed whenever it isn't passing sound through.
            image = NSImage(named: "MenuBarIcon")
            image?.accessibilityDescription = "Purrthrough"
            button.appearsDisabled = !isPlaying
        case .needsMicrophoneAccess, .failed:
            image = NSImage(systemSymbolName: "exclamationmark.triangle", accessibilityDescription: "Purrthrough needs attention")
            button.appearsDisabled = false
        }
        image?.isTemplate = true
        button.image = image
        button.toolTip = updateIssue.map { "\(statusText)\n\($0)" } ?? statusText
    }

    private var isPlaying: Bool {
        if case .playing = playthrough.status { return true }
        return false
    }

    @objc private func togglePlaythrough() {
        playthrough.isEnabled.toggle()
    }

    /// While the output is held, multipoint Bluetooth headphones treat this Mac as
    /// busy and will not switch to another device.
    private func releaseWhenSilentItem() -> NSMenuItem {
        let submenu = NSMenu()
        for (index, choice) in Self.releaseChoices.enumerated() {
            let entry = toggle(choice.title, on: playthrough.releaseWhenSilentAfter == choice.seconds,
                               #selector(chooseReleaseWhenSilent(_:)))
            entry.tag = index
            submenu.addItem(entry)
        }
        let item = NSMenuItem(title: "Release Output When Silent", action: nil, keyEquivalent: "")
        item.submenu = submenu
        return item
    }

    @objc private func chooseReleaseWhenSilent(_ sender: NSMenuItem) {
        guard Self.releaseChoices.indices.contains(sender.tag) else { return }
        playthrough.releaseWhenSilentAfter = Self.releaseChoices[sender.tag].seconds
    }

    @objc private func chooseInput(_ sender: NSMenuItem) {
        guard let uid = sender.representedObject as? String else { return }
        do {
            guard let input = try playthrough.availableInputs().first(where: { $0.uid == uid }) else { return }
            playthrough.selectInput(input)
        } catch {
            present(error, doing: "choose that input")
        }
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled {
                try SMAppService.mainApp.unregister()
            } else {
                try SMAppService.mainApp.register()
            }
        } catch {
            present(error, doing: "change Start at Login")
        }
    }

    @objc private func openLoginItemsSettings() {
        SMAppService.openSystemSettingsLoginItems()
    }

    @objc private func toggleUpdates() {
        updater.updatesAutomatically.toggle()
    }

    @objc private func checkForUpdates() {
        updater.checkForUpdates()
    }

    @objc private func openMicrophoneSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Microphone") {
            NSWorkspace.shared.open(url)
        }
    }

    @objc private func showAbout() {
        issueReport.showAbout()
    }

    @objc private func reportIssue() {
        issueReport.show()
    }

    @objc private func quit() {
        NSApp.terminate(nil)
    }

    private func present(_ error: Error, doing task: String) {
        let alert = NSAlert(error: error)
        alert.messageText = "Purrthrough could not \(task)."
        NSApp.activate()
        alert.runModal()
    }

    private func disabled(_ title: String) -> NSMenuItem {
        let entry = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        entry.isEnabled = false
        return entry
    }

    private func action(_ title: String, _ selector: Selector, key: String = "") -> NSMenuItem {
        let entry = NSMenuItem(title: title, action: selector, keyEquivalent: key)
        entry.target = self
        return entry
    }

    private func toggle(_ title: String, on: Bool, _ selector: Selector) -> NSMenuItem {
        let entry = action(title, selector)
        entry.state = on ? .on : .off
        return entry
    }
}
