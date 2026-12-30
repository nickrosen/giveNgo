import AppKit
import ApplicationServices
import SwiftUI

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, ObservableObject {
    private var hotkeyManager: HotkeyManager?
    private var didStart = false
    private var mainWindow: NSWindow?
    private var permissionTimer: Timer?
    private var apiKey: String?
    let chat = ChatController()
    lazy var benchmark = Benchmark(chat: chat)
    @Published var accessibilityReady = false
    @Published var shortcutReady = false
    @Published var screenReady = false
    @Published var keyReady = false
    /// The main window shows settings in place of the thread pane.
    @Published var showingSettings = false
    var isReady: Bool { accessibilityReady && keyReady }

    func applicationWillFinishLaunching(_ notification: Notification) {
        Log.info("applicationWillFinishLaunching")
        // Started by the bridge: no Dock icon and no windows until the user opens the app.
        if HostLaunch.headless { NSApp.setActivationPolicy(.accessory) }
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        Log.info("applicationDidFinishLaunching — starting services")
        guard !didStart else { return }
        didStart = true
        HostRuntime.shared.start()

        hotkeyManager = HotkeyManager { [weak self] in
            self?.handleHotkey()
        }
        chat.apiKey = { [weak self] in
            guard let self, AXIsProcessTrusted() else { return nil }
            return self.apiKey
        }
        chat.onTaskFinished = { [weak self] in self?.showMain() }
        chat.onSetupNeeded = { [weak self] in self?.showSetup() }
        chat.onApprovalNeeded = { [weak self] background in
            self?.showingSettings = false
            guard background, !NSApp.isActive else { self?.showMain(); return }
            // The user is working elsewhere: show the question without taking their keyboard.
            self?.mainWindow?.orderFrontRegardless()
            NSApp.requestUserAttention(.criticalRequest)
        }
        chat.catalog.refresh()
        if !HostLaunch.headless { showMain() }
        refreshPermissions()
        permissionTimer = Timer.scheduledTimer(withTimeInterval: 1, repeats: true) { [weak self] _ in
            Task { @MainActor in self?.refreshPermissions() }
        }
        // Read once, outside hotkey handling: a Keychain prompt can steal app focus.
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.apiKey = KeychainHelper.getAPIKey()
            self.keyReady = self.apiKey != nil
            if let key = self.apiKey { self.checkPlannerModel(key) }
            if !self.isReady, !HostLaunch.headless { self.showSetup() }
        }

        Log.info("setup done")
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        if HostLaunch.headless {
            HostLaunch.headless = false
            NSApp.setActivationPolicy(.regular)
        }
        showMain()
        return true
    }

    func showMain() {
        if mainWindow == nil {
            let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 960, height: 640),
                                  styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
                                  backing: .buffered, defer: false)
            window.title = "giveNgo"
            window.titleVisibility = .hidden
            window.titlebarAppearsTransparent = true
            window.appearance = NSAppearance(named: .darkAqua)
            window.backgroundColor = .black
            window.isReleasedWhenClosed = false
            window.contentView = NSHostingView(rootView: MainView(chat: chat, store: chat.store, setup: self))
            window.setFrameAutosaveName("GiveNgoMain")
            if !window.setFrameUsingName("GiveNgoMain") { window.center() }
            mainWindow = window
        }
        mainWindow?.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func showSetup() {
        showingSettings = true
        showMain()
    }

    private var lastPermissionState = ""

    private func refreshPermissions() {
        accessibilityReady = AXIsProcessTrusted()
        screenReady = CGPreflightScreenCaptureAccess()
        let permissionState = "accessibility=\(accessibilityReady) screenRecording=\(screenReady)"
        if permissionState != lastPermissionState { Log.info("Permissions " + permissionState); lastPermissionState = permissionState }
        if accessibilityReady && hotkeyManager?.isRunning == false { hotkeyManager?.start() }
        if !accessibilityReady && hotkeyManager?.isRunning == true { hotkeyManager?.stop() }
        shortcutReady = hotkeyManager?.isRunning == true
    }

    func openPrivacySettings(_ section: String) {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?" + section) {
            NSWorkspace.shared.open(url)
        }
    }

    // MARK: - Hotkey

    /// Opens a new thread with the app that was in front already mentioned.
    @objc func handleHotkey() {
        Log.info("Hotkey fired")
        let front = NSWorkspace.shared.frontmostApplication
        let app = front.flatMap { app -> ChatApp? in
            guard let id = app.bundleIdentifier, !AppTarget.ignoredBundles.contains(id) else { return nil }
            return ChatApp(name: app.localizedName ?? id, bundleID: id)
        }
        Log.info("Hotkey thread app=\(app?.bundleID ?? "none")")
        chat.newThread(app: app)
        showMain()
    }

    // MARK: - Onboarding

    @objc func promptAccessibility() {
        let opts = [kAXTrustedCheckOptionPrompt.takeUnretainedValue() as String: true] as CFDictionary
        if !AXIsProcessTrustedWithOptions(opts) { openPrivacySettings("Privacy_Accessibility") }
        refreshPermissions()
    }

    func promptScreenRecording() {
        if !CGPreflightScreenCaptureAccess() { _ = CGRequestScreenCaptureAccess() }
        if !CGPreflightScreenCaptureAccess() { openPrivacySettings("Privacy_ScreenCapture") }
        refreshPermissions()
    }

    /// Logs whether this API key can use the planner model, so a wrong key or project shows up in the log.
    private func checkPlannerModel(_ key: String) {
        Task {
            do {
                let models = try await CodexClient(apiKey: key).availableModels()
                Log.info("OpenAI models available to this key: \(models.count)")
                if !models.isEmpty, !models.contains(CodexClient.strongModel) {
                    Log.info("Planner model \(CodexClient.strongModel) is not in this API key's model list")
                }
            } catch { Log.info("OpenAI model list failed: \(error.localizedDescription)") }
        }
    }

    @objc func promptAPIKey() {
        let alert = NSAlert()
        alert.messageText = "Enter OpenAI API Key"
        alert.informativeText = "OpenAI API key, stored in macOS Keychain. It pays for planning and for the Decisions API, which finds the control for each step. Your request, observed accessibility text, and recent action results are sent to OpenAI. Screenshots and OCR processing stay on this Mac."
        alert.alertStyle = .informational

        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.placeholderString = "sk-..."
        if let existing = apiKey { field.stringValue = existing }
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")

        NSApp.activate(ignoringOtherApps: true)
        if alert.runModal() == .alertFirstButtonReturn {
            let k = field.stringValue.trimmingCharacters(in: .whitespaces)
            if !k.isEmpty {
                do {
                    try KeychainHelper.saveAPIKey(k)
                    apiKey = k
                    keyReady = true
                    checkPlannerModel(k)
                }
                catch {
                    let failure = NSAlert()
                    failure.messageText = "Could not save API key"
                    failure.informativeText = error.localizedDescription
                    failure.runModal()
                }
            }
        }
    }
}
