import SwiftUI
import Combine
import UserNotifications

@MainActor
final class AppModel: ObservableObject {
    let configStore = ConfigStore()
    let monitor = DiscMonitor()
    let manager: JobManager
    let webServer: WebServer
    let toolManager: ToolManager
    let tagEditor: TagEditor
    let studio: AnalogStudio
    let updates: UpdateChecker
    private var cancellables: Set<AnyCancellable> = []

    init() {
        manager = JobManager(configStore: configStore, monitor: monitor)
        webServer = WebServer(manager: manager)
        toolManager = ToolManager(configStore: configStore)
        tagEditor = TagEditor(configStore: configStore)
        studio = AnalogStudio(configStore: configStore)
        updates = UpdateChecker(configStore: configStore)
        AppDelegate.tagEditor = tagEditor
        AppDelegate.studio = studio
        // The App body reads only the menu bar setting; re-render it just when that changes; any broader
        // forwarding loops, because inserting the menu bar item writes the binding back.
        configStore.$config
            .map(\.showMenuBarIcon)
            .removeDuplicates()
            .dropFirst()
            .sink { [weak self] _ in self?.objectWillChange.send() }
            .store(in: &cancellables)
        applyDockIcon(configStore.config.showDockIcon)
        // @Published emits before the value is stored; hop to the next run loop turn so changes
        // made here (the generated token) apply on top of the new value.
        Publishers.CombineLatest(configStore.$config, configStore.$secretsLoaded)
            .receive(on: DispatchQueue.main)
            .sink { [weak self] cfg, secretsLoaded in
                guard let self else { return }
                if !cfg.showDockIcon, !cfg.showMenuBarIcon {
                    // The app must stay reachable; this also catches the menu bar icon being dragged away.
                    self.configStore.config.showDockIcon = true
                    return
                }
                self.applyDockIcon(cfg.showDockIcon)
                // App-wide, so the inspector, Settings, sheets and menus all follow – not just one SwiftUI hierarchy.
                // This sink runs for every keystroke in Settings; assigning the appearance again would redraw every
                // window each time.
                let appearance = cfg.appearance.nsAppearance
                if NSApplication.shared.appearance?.name != appearance?.name {
                    NSApplication.shared.appearance = appearance
                }
                // The saved token arrives with the Keychain; only create a new one if there is none.
                guard secretsLoaded else { return }
                if cfg.webServerEnabled, cfg.webServerToken.isEmpty {
                    // Re-enters this sink with the generated token.
                    self.configStore.config.webServerToken = WebServer.generateToken()
                    return
                }
                self.webServer.apply(cfg)
            }
            .store(in: &cancellables)
        NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)
            .sink { [weak self] _ in
                self?.manager.cancelAll()
                self?.studio.finishForQuit()
                self?.manager.saveNow()
                self?.configStore.flush()
            }
            .store(in: &cancellables)
        monitor.start()
        Notifier.requestAuthorization()
        updates.start()
        #if DEBUG
        DebugSupport.setUp(manager, tagEditor: tagEditor)
        if let version = ProcessInfo.processInfo.environment["MACRIPPER_UPDATE"] { updates.showForDebugging(version) }
        #endif
    }

    private func applyDockIcon(_ visible: Bool) {
        let policy: NSApplication.ActivationPolicy = visible ? .regular : .accessory
        guard NSApp == nil || NSApp.activationPolicy() != policy else { return }
        NSApplication.shared.setActivationPolicy(policy)
        // Switching to .accessory deactivates the app; keep its windows in front.
        if !visible { NSApplication.shared.activate() }
    }

    var menuBarIconInserted: Binding<Bool> {
        Binding(get: { self.configStore.config.showMenuBarIcon },
                set: { if self.configStore.config.showMenuBarIcon != $0 { self.configStore.config.showMenuBarIcon = $0 } })
    }
}

/// Asks before quitting while the Tag Editor has changes that are not in the files yet, and opens the release page
/// when the notification about a new version is clicked.
final class AppDelegate: NSObject, NSApplicationDelegate, UNUserNotificationCenterDelegate {
    @MainActor static weak var tagEditor: TagEditor?
    @MainActor static weak var studio: AnalogStudio?

    // Set this early, so a click that launches the app is delivered too.
    func applicationWillFinishLaunching(_ notification: Notification) {
        if Bundle.main.bundleIdentifier != nil { UNUserNotificationCenter.current().delegate = self }
    }

    nonisolated func userNotificationCenter(_ center: UNUserNotificationCenter,
                                            didReceive response: UNNotificationResponse) async {
        guard response.actionIdentifier == UNNotificationDefaultActionIdentifier,
              let page = UpdateChecker.page(forNotification: response.notification.request.identifier) else { return }
        await MainActor.run { _ = NSWorkspace.shared.open(page) }
    }

    @MainActor
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if let studio = Self.studio, studio.isRecording {
            let alert = NSAlert()
            alert.messageText = "Stop recording and quit?"
            alert.informativeText = "macRipper is recording. What was recorded so far is saved and can be edited the next time you open macRipper."
            alert.addButton(withTitle: "Stop and Quit")
            alert.addButton(withTitle: "Cancel")
            guard alert.runModal() == .alertFirstButtonReturn else { return .terminateCancel }
            // Only the recording stops here: if quitting is cancelled below, the recorder page stays ready. The input
            // is closed when the app really ends.
            studio.stopRecording(waitForAnalysis: true)
        }
        guard let editor = Self.tagEditor, editor.modifiedCount > 0 else { return .terminateNow }
        let count = editor.modifiedCount
        let alert = NSAlert()
        alert.messageText = "Save the changed tags before quitting?"
        alert.informativeText = "\(count) song\(count == 1 ? " has" : "s have") changes in the Tag Editor that are not saved in the files yet. They are lost when you quit without saving."
        alert.addButton(withTitle: "Save and Quit")
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Quit Without Saving").hasDestructiveAction = true
        switch alert.runModal() {
        case .alertFirstButtonReturn:
            Task { @MainActor in
                await editor.save(editor.modifiedIDs)
                // Files that could not be written keep their changes; the app stays open so nothing is lost.
                sender.reply(toApplicationShouldTerminate: editor.modifiedCount == 0)
            }
            return .terminateLater
        case .alertThirdButtonReturn:
            return .terminateNow
        default:
            return .terminateCancel
        }
    }
}

@main
struct MacRipperApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate
    @StateObject private var model = AppModel()

    var body: some Scene {
        Window("macRipper", id: "main") {
            ContentView()
                .environmentObject(model.manager)
                .environmentObject(model.configStore)
                .environmentObject(model.monitor)
                .environmentObject(model.toolManager)
                .environmentObject(model.tagEditor)
                .environmentObject(model.studio)
                .environmentObject(model.updates)
                // Room for sidebar, a usable viewer and the inspector. Set on the window rather than with a SwiftUI
                // frame: while the sidebar slides in, SwiftUI re-checks a frame minimum against the split view's
                // momentarily larger size and briefly squeezes the toolbar into its overflow menu.
                .background(WindowMinimumSize(width: 1080, height: 620))
        }
        .defaultSize(width: 1320, height: 820)
        .windowToolbarStyle(.unified(showsTitle: false))
        .commands { MacRipperCommands(manager: model.manager, monitor: model.monitor, tagEditor: model.tagEditor,
                                      updates: model.updates) }

        Settings {
            SettingsView()
                .environmentObject(model.configStore)
                .environmentObject(model.webServer)
        }

        MenuBarExtra(isInserted: model.menuBarIconInserted) {
            MenuBarView()
                .environmentObject(model.manager)
                .environmentObject(model.monitor)
        } label: {
            MenuBarIcon(manager: model.manager)
        }
    }
}

private struct MenuBarIcon: View {
    @ObservedObject var manager: JobManager
    var body: some View {
        Image(systemName: manager.activeJobs.isEmpty ? "opticaldiscdrive" : "opticaldiscdrive.fill")
    }
}

/// Sets the minimum content size of the window that hosts this view.
private struct WindowMinimumSize: NSViewRepresentable {
    let width: CGFloat
    let height: CGFloat

    func makeNSView(context: Context) -> NSView { NSView() }

    func updateNSView(_ view: NSView, context: Context) {
        DispatchQueue.main.async {
            view.window?.contentMinSize = NSSize(width: width, height: height)
        }
    }
}
