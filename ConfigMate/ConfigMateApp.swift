import AppKit
import Darwin
import Foundation
import SwiftUI

/// An `fcntl` record lock is released by the kernel even if the owner crashes,
/// so a stale lock file never prevents the next launch. The descriptor lives
/// for the App. The explicit system call also avoids Swift's `flock` type /
/// function name collision in the macOS SDK.
private final class SingleInstanceGate: @unchecked Sendable {
    private let descriptor: Int32

    private init(descriptor: Int32) {
        self.descriptor = descriptor
    }

    static func acquire() -> SingleInstanceGate? {
        let directory = StateStore.defaultDirectory
        try? FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let lockURL = directory.appendingPathComponent("instance.lock")
        let descriptor = lockURL.path.withCString { path in
            Darwin.open(path, O_CREAT | O_RDWR | O_NOFOLLOW, S_IRUSR | S_IWUSR)
        }
        guard descriptor >= 0 else { return nil }
        var lock = Darwin.flock()
        lock.l_type = Int16(F_WRLCK)
        lock.l_whence = Int16(SEEK_SET)
        lock.l_start = 0
        lock.l_len = 0
        guard Darwin.fcntl(descriptor, F_SETLK, &lock) == 0 else {
            _ = Darwin.close(descriptor)
            return nil
        }
        _ = Darwin.ftruncate(descriptor, 0)
        let pid = "\(ProcessInfo.processInfo.processIdentifier)\n"
        if let data = pid.data(using: .utf8) {
            _ = data.withUnsafeBytes { bytes in
                Darwin.write(descriptor, bytes.baseAddress, data.count)
            }
        }
        return SingleInstanceGate(descriptor: descriptor)
    }

    deinit {
        var lock = Darwin.flock()
        lock.l_type = Int16(F_UNLCK)
        lock.l_whence = Int16(SEEK_SET)
        _ = Darwin.fcntl(descriptor, F_SETLK, &lock)
        _ = Darwin.close(descriptor)
    }
}

@MainActor
private final class MainWindowDelegateProxy: NSObject, NSWindowDelegate {
    nonisolated(unsafe) weak var originalDelegate: NSWindowDelegate?
    weak var state: AppState?

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        if let state, state.isBusy {
            state.showBusyExitWarning()
            return false
        }
        return originalDelegate?.windowShouldClose?(sender) ?? true
    }

    override func responds(to selector: Selector!) -> Bool {
        if super.responds(to: selector) { return true }
        guard let originalDelegate, originalDelegate !== self else { return false }
        return originalDelegate.responds(to: selector)
    }

    override func forwardingTarget(for selector: Selector!) -> Any? {
        if let originalDelegate, originalDelegate !== self,
           originalDelegate.responds(to: selector) {
            return originalDelegate
        }
        return super.forwardingTarget(for: selector)
    }
}

@MainActor
final class ConfigMateAppDelegate: NSObject, NSApplicationDelegate {
    weak var state: AppState?
    private var mainWindowProxy: MainWindowDelegateProxy?
    private weak var mainWindow: NSWindow?

    func installMainWindow(_ window: NSWindow, state: AppState) {
        self.state = state
        if let mainWindowProxy, mainWindow === window {
            mainWindowProxy.state = state
            if window.delegate !== mainWindowProxy {
                mainWindowProxy.originalDelegate = window.delegate
                window.delegate = mainWindowProxy
            }
            return
        }
        let proxy = MainWindowDelegateProxy()
        proxy.state = state
        proxy.originalDelegate = window.delegate
        window.delegate = proxy
        mainWindowProxy = proxy
        mainWindow = window
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if let state, state.isBusy {
            state.showBusyExitWarning()
            return .terminateCancel
        }
        state?.prepareForTermination()
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        state?.prepareForTermination()
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    @discardableResult
    func applicationShouldHandleReopen(
        _ sender: NSApplication, hasVisibleWindows flag: Bool
    ) -> Bool {
        if let mainWindow {
            if mainWindow.isMiniaturized { mainWindow.deminiaturize(nil) }
            mainWindow.makeKeyAndOrderFront(nil)
        }
        // Never ask AppKit/SwiftUI to create another main window.
        return false
    }
}

@MainActor
private final class WindowAttachmentView: NSView {
    var onWindow: ((NSWindow) -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        if let window { onWindow?(window) }
    }
}

@MainActor
private struct MainWindowAttachment: NSViewRepresentable {
    let state: AppState

    func makeNSView(context: Context) -> WindowAttachmentView {
        let view = WindowAttachmentView()
        view.onWindow = attach
        return view
    }

    func updateNSView(_ view: WindowAttachmentView, context: Context) {
        view.onWindow = attach
        if let window = view.window { attach(window) }
    }

    private func attach(_ window: NSWindow) {
        (NSApplication.shared.delegate as? ConfigMateAppDelegate)?
            .installMainWindow(window, state: state)
    }
}

@main
struct ConfigMateApp: App {
    @NSApplicationDelegateAdaptor(ConfigMateAppDelegate.self)
    private var appDelegate: ConfigMateAppDelegate
    @StateObject private var state: AppState
    private let instanceGate: SingleInstanceGate?

    init() {
        #if DEBUG
        // Verification modes are deliberately absent from Release binaries.
        let arguments = CommandLine.arguments
        if arguments.contains("--self-test") {
            Foundation.exit(SelfTest.run())
        }
        if arguments.contains("--scan-only") {
            Foundation.exit(SelfTest.scanOnly())
        }
        #endif

        if Self.isTestHost {
            instanceGate = nil
        } else if let gate = SingleInstanceGate.acquire() {
            instanceGate = gate
        } else {
            Self.activateExistingInstance()
            // The second process has created no window or operation, so an
            // immediate successful exit cannot interrupt user data writes.
            Foundation.exit(EXIT_SUCCESS)
        }
        _state = StateObject(wrappedValue: AppState())
    }

    private static var isTestHost: Bool {
        let environment = ProcessInfo.processInfo.environment
        return environment["XCTestBundlePath"] != nil
            || environment["XCTestConfigurationFilePath"] != nil
            || environment["XCInjectBundleInto"] != nil
            || CommandLine.arguments.contains("-XCTest")
            || NSClassFromString("XCTestCase") != nil
    }

    private static func activateExistingInstance() {
        guard let bundleID = Bundle.main.bundleIdentifier else { return }
        let currentPID = ProcessInfo.processInfo.processIdentifier
        NSRunningApplication.runningApplications(withBundleIdentifier: bundleID)
            .first { $0.processIdentifier != currentPID }?
            .activate(options: [.activateAllWindows])
    }

    var body: some Scene {
        Window(state.t("appName"), id: "main") {
            ContentView(state: state)
                .background(MainWindowAttachment(state: state))
                .onAppear { appDelegate.state = state }
        }
        .defaultSize(width: 840, height: 640)
        .commands {
            CommandGroup(replacing: .newItem) {}
        }

        Settings {
            SettingsView(state: state)
        }
    }
}
