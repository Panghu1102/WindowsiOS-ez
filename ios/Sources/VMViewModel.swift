// SPDX-License-Identifier: GPL-2.0-or-later
import Combine
import Foundation
import OSLog
import SafariServices
import SwiftUI
import UIKit

struct IdentifiableURL: Identifiable {
    let id = UUID()
    let url: URL
}

struct SafariSheet: UIViewControllerRepresentable {
    let url: URL
    func makeUIViewController(context: Context) -> SFSafariViewController {
        let vc = SFSafariViewController(url: url)
        vc.preferredBarTintColor = UIColor(red: 0.045, green: 0.058, blue: 0.096, alpha: 1.0)
        vc.preferredControlTintColor = UIColor(red: 0.82, green: 0.90, blue: 1.0, alpha: 1.0)
        vc.dismissButtonStyle = .done
        return vc
    }
    func updateUIViewController(_ uiViewController: SFSafariViewController, context: Context) {}
}

enum PostureMode: String, CaseIterable {
    case auto = "Auto"
    case laptop = "Laptop"
    case fullScreen = "Studio"

    var iconName: String {
        switch self {
        case .auto: return "sparkles"
        case .laptop: return "laptopcomputer"
        case .fullScreen: return "ipad.landscape"
        }
    }
}

enum DeckLayout: String, CaseIterable {
    case split = "Split"
    case trackpad = "Trackpad"
    case keyboard = "Keyboard"

    var iconName: String {
        switch self {
        case .split: return "laptopcomputer"
        case .trackpad: return "rectangle.and.hand.point.up.left"
        case .keyboard: return "keyboard"
        }
    }

    var next: DeckLayout {
        switch self {
        case .split: return .trackpad
        case .trackpad: return .keyboard
        case .keyboard: return .split
        }
    }
}

@MainActor
final class VMViewModel: ObservableObject {
    private let jitLogger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "io.github.hazerbvisor.windowsios-ez",
                                   category: "JIT")
    @Published var isJITLive: Bool = false
    @Published var isDebuggerAttached: Bool = false
    @Published private(set) var jitReadiness: JITReadiness = .unableToDetermine
    @Published var isVMRunning: Bool = false
    @Published var needsRelaunchToStart = false
    @Published private(set) var installationSession: WindowsInstallationMethod?

    var bootActionTitle: String {
        switch installationSession {
        case .direct: "START DISM PROVISIONING"
        case .graphical: "START GRAPHICAL SETUP"
        case nil: "BOOT WINDOWS 11"
        }
    }
    @Published var isUnpacking: Bool = false
    @Published var unpackProgress: Double = 0
    @Published var jitStatusText: String = "Checking JIT..."
    @Published var vmStatusText: String = "Initializing..."
    @Published var fbWidth: UInt32 = 0
    @Published var fbHeight: UInt32 = 0
    @Published var presentedFrames: UInt64 = 0
    @Published var availableMemoryMB: UInt64 = 0

    @Published var usbKeyboardReady: Bool = false
    @Published var usbTabletReady: Bool = false
    @Published var usbEventsDelivered: UInt64 = 0

    // iOS 27.1 UIHinge state (0 = unknown, 1 = closed, 2 = partiallyOpen, 3 = fullyOpen)
    @Published var hingeStatusRaw: Int = 0
    @Published var hingeAngleDegrees: Double? = nil

    @Published var postureMode: PostureMode = .auto
    @Published var deckLayout: DeckLayout = .split
    @Published var controlBarVisible: Bool = true
    @Published var trackpadMode: Bool = false
    @Published var rightClickArmed: Bool = false
    @Published var systemKeyboardVisible: Bool = false
    @Published var activeSafariURL: IdentifiableURL? = nil
    @Published var clipboardError: String?
    @Published var useSafariForOAuth: Bool = WinIOSBridge.shared.useSafariForGuestLinks

    private var bootDirectory: URL?
    private var bootInstaller: URL?
    private var bootUsesTPM = false
    private var bootHardware: VMHardware?
    private var jitActivationAttempted = false
    private var oauthPollTimer: Timer? = nil
    private var clipboardTask: Task<Void, Never>?

    init() {
        let bridge = WinIOSBridge.shared
        bridge.installTrapGuard()
        bridge.onStateChanged = { [weak self] in
            Task { @MainActor in
                self?.syncFromBridge()
            }
        }
        syncFromBridge()
        startOAuthPoller()
        Task { @MainActor [weak self] in
            self?.onAppBecameActive()
        }
    }

    private func startOAuthPoller() {
        oauthPollTimer?.invalidate()
        oauthPollTimer = Timer.scheduledTimer(withTimeInterval: 0.25, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                guard let self else { return }
                let b = WinIOSBridge.shared
                if b.takeGuestOAuthDone() {
                    if self.activeSafariURL != nil {
                        UINotificationFeedbackGenerator().notificationOccurred(.success)
                        self.activeSafariURL = nil
                    }
                }
                if let urlStr = b.takeGuestOpenURL(), let u = URL(string: urlStr) {
                    UIImpactFeedbackGenerator(style: .medium).impactOccurred()
                    self.activeSafariURL = IdentifiableURL(url: u)
                }
            }
        }
    }

    func toggleOAuthBrowserMode() {
        useSafariForOAuth.toggle()
        WinIOSBridge.shared.useSafariForGuestLinks = useSafariForOAuth
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
    }

    func isLaptopLayoutActive(for size: CGSize) -> Bool {
        switch postureMode {
        case .laptop:
            return true
        case .fullScreen:
            return false
        case .auto:
            // Hardware hinge folded into laptop posture (partiallyOpen == 2, or live hinge angle 30°..166°)
            if hingeStatusRaw == 2 {
                return true
            }
            if let deg = hingeAngleDegrees {
                return deg >= 30.0 && deg <= 166.0
            }
            // Fallback when UIHinge hasn't reported yet: portrait inner screen defaults to Laptop
            let isUnfoldedInner = max(size.width, size.height) > 780 && min(size.width, size.height) > 580
            if hingeStatusRaw == 0 && isUnfoldedInner && size.height > size.width {
                return true
            }
            return false
        }
    }

    func updateHinge(statusRaw: Int, angleDegrees: Double?, viewportSize: CGSize) {
        let wasPartiallyOpen = (hingeStatusRaw == 2)
        hingeStatusRaw = statusRaw
        hingeAngleDegrees = angleDegrees
        if postureMode == .auto && statusRaw == 2 && !wasPartiallyOpen {
            UIImpactFeedbackGenerator(style: .soft).impactOccurred()
            SceneOrientationController.alignForLaptopPostureIfLandscape(size: viewportSize)
        }
    }

    func cyclePostureMode(viewportSize: CGSize) {
        UIImpactFeedbackGenerator(style: .light).impactOccurred()
        switch postureMode {
        case .auto:
            postureMode = .laptop
            SceneOrientationController.alignForLaptopPostureIfLandscape(size: viewportSize)
        case .laptop:
            postureMode = .fullScreen
        case .fullScreen:
            postureMode = .auto
        }
    }

    func launchGuestEdgeBrowser() {
        // Win+R -> "msedge" -> Enter
        WinIOSBridge.shared.sendKeyCombo(withModifiers: [NSNumber(value: 0xe3)], key: 0x15)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.42) {
            let msedgeHids: [UInt8] = [0x10, 0x16, 0x08, 0x07, 0x0a, 0x08, 0x28] // m s e d g e Enter
            for (idx, code) in msedgeHids.enumerated() {
                DispatchQueue.main.asyncAfter(deadline: .now() + Double(idx) * 0.045) {
                    WinIOSBridge.shared.tapKeyHid(code)
                }
            }
        }
    }

    func launchGuestAntigravity() {
        // Win+R -> "antigravity" -> Enter (registered in HKCU\...\App Paths\antigravity.exe)
        WinIOSBridge.shared.sendKeyCombo(withModifiers: [NSNumber(value: 0xe3)], key: 0x15)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.42) {
            // a n t i g r a v i t y Enter
            let agHids: [UInt8] = [0x04, 0x11, 0x17, 0x0c, 0x0a, 0x15, 0x04, 0x19, 0x0c, 0x17, 0x1c, 0x28]
            for (idx, code) in agHids.enumerated() {
                DispatchQueue.main.asyncAfter(deadline: .now() + Double(idx) * 0.040) {
                    WinIOSBridge.shared.tapKeyHid(code)
                }
            }
        }
    }

    func launchGuestPaint() {
        // Win+R -> "mspaint" -> Enter
        WinIOSBridge.shared.sendKeyCombo(withModifiers: [NSNumber(value: 0xe3)], key: 0x15)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.42) {
            // m s p a i n t Enter
            let paintHids: [UInt8] = [0x10, 0x16, 0x13, 0x04, 0x0c, 0x11, 0x17, 0x28]
            for (idx, code) in paintHids.enumerated() {
                DispatchQueue.main.asyncAfter(deadline: .now() + Double(idx) * 0.042) {
                    WinIOSBridge.shared.tapKeyHid(code)
                }
            }
        }
    }

    func syncFromBridge() {
        let b = WinIOSBridge.shared
        isJITLive = b.isJITLive
        let debuggerStatus = b.jitDebuggerStatus
        isDebuggerAttached = debuggerStatus == 1
        jitReadiness = JITReadiness.classify(live: isJITLive, debuggerStatus: debuggerStatus,
                                             activationAttempted: jitActivationAttempted)
        isVMRunning = b.isVMRunning
        needsRelaunchToStart = b.needsRelaunchToStart
        isUnpacking = b.isUnpacking
        unpackProgress = b.unpackProgress
        jitStatusText = b.jitStatusText
        vmStatusText = b.vmStatusText
        fbWidth = b.framebufferWidth
        fbHeight = b.framebufferHeight
        presentedFrames = b.presentedFrames
        availableMemoryMB = b.availableMemoryMB
        usbKeyboardReady = b.usbKeyboardReady
        usbTabletReady = b.usbTabletReady
        usbEventsDelivered = b.usbEventsDelivered
        if jitActivationAttempted, !isJITLive {
            if debuggerStatus == 0 {
                jitStatusText = liveContainerHint(
                    "StikDebug returned without attaching to this process. Verify the app bundle ID and PID, then retry."
                )
            } else if debuggerStatus < 0 {
                jitStatusText = "Could not determine whether this process is debugger-attached. Check Diagnostics and retry."
            }
        }
    }

    func onAppBecameActive() {
        let b = WinIOSBridge.shared
        let debuggerStatus = b.jitDebuggerStatus
        if let bootHardware, !b.isJITLive, debuggerStatus == 1 {
            jitActivationAttempted = true
            jitLogger.info("Foreground JIT check found debugger attached; requesting executable self-test at selected VM capacity.")
            let acquired = b.tryAcquireJIT(detachAfter: true, jitMiB: UInt64(bootHardware.jitMiB),
                                           ramMiB: UInt64(bootHardware.ramMiB))
            if !acquired {
                jitStatusText = b.jitStatusText
                jitLogger.error("Foreground JIT acquisition failed: \(b.jitStatusText, privacy: .public)")
            }
        }
        syncFromBridge()
    }

    private func liveContainerHint(_ message: String) -> String {
        guard StikDebugRequest.isRunningInLiveContainer() else { return message }
        return "\(message) In LiveContainer, enable “Use LiveContainer's Bundle ID” before opening StikDebug."
    }

    func open(directory: URL?, hardware: VMHardware, installer: URL? = nil, useTPM: Bool = false,
              method: WindowsInstallationMethod? = nil) {
        bootDirectory = directory
        bootInstaller = installer
        bootUsesTPM = useTPM || installer != nil
        installationSession = installer == nil ? nil : (method ?? .graphical)
        bootHardware = hardware
        startOrRetry()
    }

    func startOrRetry() {
        guard let bootHardware else { return }
        WinIOSBridge.shared.start(directory: bootDirectory?.path, installer: bootInstaller?.path, useTPM: bootUsesTPM, ramMiB: UInt64(bootHardware.ramMiB),
                                  jitMiB: UInt64(bootHardware.jitMiB), cpus: Int32(bootHardware.vCPUs))
        syncFromBridge()
    }

    func typeClipboardText(_ text: String) {
        guard isVMRunning, usbKeyboardReady, clipboardTask == nil else { return }
        guard text.utf8.count <= 1024, text.utf8.allSatisfy({ (32...126).contains($0) }) else {
            clipboardError = "Choose a single line of up to 1024 printable ASCII characters. The guest uses its active keyboard layout."
            return
        }
        let keys = text.compactMap(MetalCanvasUIView.asciiToHID)
        guard keys.count == text.count else {
            clipboardError = "Some clipboard characters do not have a USB keyboard mapping."
            return
        }

        clipboardTask = Task { @MainActor [weak self] in
            defer { self?.clipboardTask = nil }
            let bridge = WinIOSBridge.shared
            for (key, shift) in keys {
                guard !Task.isCancelled, bridge.isVMRunning else { break }
                if shift { bridge.sendKeyHid(0xe1, down: true) }
                bridge.sendKeyHid(key, down: true)
                try? await Task.sleep(for: .milliseconds(25))
                bridge.sendKeyHid(key, down: false)
                if shift { bridge.sendKeyHid(0xe1, down: false) }
                try? await Task.sleep(for: .milliseconds(25))
            }
        }
    }

    func cancelClipboardTyping() {
        clipboardTask?.cancel()
    }

    func requestStikDebugJIT() {
        jitActivationAttempted = true
        let bridge = WinIOSBridge.shared
        jitReadiness = JITReadiness.classify(live: bridge.isJITLive,
                                             debuggerStatus: bridge.jitDebuggerStatus,
                                             activationAttempted: true)
        let scriptData: Data?
        if #available(iOS 26.0, *) {
            guard let scriptURL = Bundle.main.url(forResource: "henge-jit", withExtension: "js") else {
                jitStatusText = "The bundled TXM JIT debugger script could not be found."
                return
            }
            do {
                scriptData = try Data(contentsOf: scriptURL)
            } catch {
                jitStatusText = "Could not read the bundled JIT debugger script: \(error.localizedDescription)"
                return
            }
        } else {
            scriptData = nil
        }
        guard let url = StikDebugRequest.url(bundleIdentifier: Bundle.main.bundleIdentifier,
                                             processIdentifier: getpid(), script: scriptData) else {
            jitStatusText = "Could not identify this app's bundle ID or process ID for StikDebug."
            jitLogger.error("StikDebug request not created: bundle identifier or process identifier is invalid.")
            return
        }
        jitLogger.info("Opening StikDebug for current process \(getpid(), privacy: .public); TXM script included: \(scriptData != nil, privacy: .public); LiveContainer: \(StikDebugRequest.isRunningInLiveContainer(), privacy: .public).")
        jitStatusText = liveContainerHint(
            "StikDebug request sent. Returning here does not confirm JIT; waiting for the executable self-test."
        )
        UIApplication.shared.open(url, options: [:]) { [weak self] opened in
            Task { @MainActor [weak self] in
                guard let self, !self.isJITLive else { return }
                self.jitStatusText = self.liveContainerHint(StikDebugRequest.launchStatus(opened: opened))
                if opened {
                    self.jitLogger.info("StikDebug accepted the URL handoff; JIT remains unverified until the executable self-test passes.")
                } else {
                    self.jitLogger.error("StikDebug URL handoff failed.")
                }
            }
        }
    }
}
