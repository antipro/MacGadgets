import AppKit
import Combine

/// Menu bar gadget that independently reverses mouse scroll wheel and trackpad
/// scrolling directions using a native CoreGraphics event tap.
@MainActor
final class ScrollReverserModule: BaseGadgetModule, ObservableObject {
    override var identifier: String { "scroll-reverser" }
    override var displayName: String { L10n.tr("scroll.title") }

    private enum DefaultsKey {
        static let moduleEnabled = "ScrollReverser.moduleEnabled"
        static let invertMouseWheel = "ScrollReverser.invertMouseWheel"
        static let invertTrackpad = "ScrollReverser.invertTrackpad"
        static let invertHorizontal = "ScrollReverser.invertHorizontal"
    }

    private let defaults = UserDefaults.standard
    private let eventTap = ScrollEventTap()
    private var permissionPollTimer: Timer?
    private var permissionPollLowPower = false
    private var isSleeping = false
    private var isDisplaySleeping = false
    private var hasPromptedThisSession = false

    @Published var isModuleEnabled: Bool {
        didSet {
            defaults.set(isModuleEnabled, forKey: DefaultsKey.moduleEnabled)
            applyConfig(promptIfNeeded: false)
        }
    }

    @Published var invertMouseWheel: Bool {
        didSet {
            defaults.set(invertMouseWheel, forKey: DefaultsKey.invertMouseWheel)
            applyConfig(promptIfNeeded: invertMouseWheel)
        }
    }

    @Published var invertTrackpad: Bool {
        didSet {
            defaults.set(invertTrackpad, forKey: DefaultsKey.invertTrackpad)
            applyConfig(promptIfNeeded: invertTrackpad)
        }
    }

    @Published var invertHorizontal: Bool {
        didSet {
            defaults.set(invertHorizontal, forKey: DefaultsKey.invertHorizontal)
            applyConfig(promptIfNeeded: false)
        }
    }

    @Published private(set) var isTapRunning: Bool = false

    private var currentConfig: ScrollReversalConfig {
        ScrollReversalConfig(
            invertMouseWheel: invertMouseWheel,
            invertTrackpad: invertTrackpad,
            invertHorizontal: invertHorizontal
        )
    }

    override var statusBarSymbolName: String? {
        isActiveAndRunning ? "arrow.up.arrow.down.circle.fill" : nil
    }

    var isAnyEnabled: Bool {
        currentConfig.isAnyEnabled
    }

    var isActiveAndRunning: Bool {
        isModuleEnabled && isAnyEnabled && isTapRunning
    }

    var needsPermission: Bool {
        isAnyEnabled && !isTapRunning
    }

    var summaryText: String {
        guard isAnyEnabled else { return L10n.tr("scroll.summary.off") }
        if !isTapRunning {
            return L10n.tr("scroll.summary.waiting_permission")
        }
        var targets: [String] = []
        if invertMouseWheel { targets.append(L10n.tr("scroll.mouse_wheel")) }
        if invertTrackpad { targets.append(L10n.tr("scroll.trackpad")) }
        return L10n.tr("scroll.summary.active", targets.joined(separator: L10n.tr("common.list_separator")))
    }

    override init() {
        if UserDefaults.standard.object(forKey: DefaultsKey.moduleEnabled) == nil {
            self.isModuleEnabled = true
        } else {
            self.isModuleEnabled = UserDefaults.standard.bool(forKey: DefaultsKey.moduleEnabled)
        }
        self.invertMouseWheel = UserDefaults.standard.bool(forKey: DefaultsKey.invertMouseWheel)
        self.invertTrackpad = UserDefaults.standard.bool(forKey: DefaultsKey.invertTrackpad)
        self.invertHorizontal = UserDefaults.standard.bool(forKey: DefaultsKey.invertHorizontal)
        super.init()
        eventTap.config = currentConfig
        syncEventTapState(promptIfNeeded: false)
    }

    // MARK: - Actions for UI

    func toggleMouseWheel() {
        invertMouseWheel.toggle()
    }

    func toggleTrackpad() {
        invertTrackpad.toggle()
    }

    func requestPermission() {
        let granted = ScrollEventTap.hasAccessibilityPermission(prompt: true)
        if !granted {
            if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility") {
                NSWorkspace.shared.open(url)
            }
            startPermissionPolling()
        } else {
            syncEventTapState(promptIfNeeded: false)
        }
        onStateChange?()
    }

    override func refreshMenuState() {
        if isModuleEnabled && isAnyEnabled && !eventTap.isRunning {
            _ = eventTap.start()
            isTapRunning = eventTap.isRunning
            if isTapRunning {
                stopPermissionPolling()
            }
        }
    }

    // MARK: - Event tap & persistence

    private func applyConfig(promptIfNeeded: Bool) {
        eventTap.config = currentConfig
        syncEventTapState(promptIfNeeded: promptIfNeeded)
        onStateChange?()
    }

    private func syncEventTapState(promptIfNeeded: Bool) {
        guard isModuleEnabled && isAnyEnabled else {
            stopPermissionPolling()
            eventTap.stop()
            isTapRunning = false
            return
        }

        if eventTap.start() {
            stopPermissionPolling()
            isTapRunning = true
            return
        }

        isTapRunning = false
        if promptIfNeeded && !hasPromptedThisSession {
            hasPromptedThisSession = true
            _ = ScrollEventTap.hasAccessibilityPermission(prompt: true)
        }
        startPermissionPolling()
    }

    override func systemWillSleep() {
        isSleeping = true
        stopPermissionPolling()
    }

    override func systemDidWake() {
        isSleeping = false
        if isAnyEnabled && !isTapRunning {
            checkPermissionAndRetry()
        }
    }

    override func displayDidSleep() {
        isDisplaySleeping = true
        stopPermissionPolling()
    }

    override func displayDidWake() {
        isDisplaySleeping = false
        if isAnyEnabled && !isTapRunning {
            checkPermissionAndRetry()
        }
    }

    override func powerStateDidChange() {
        if permissionPollTimer != nil {
            startPermissionPolling()
        }
    }

    private func startPermissionPolling() {
        guard !isSleeping && !isDisplaySleeping else { return }
        let lowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
        if permissionPollTimer != nil && permissionPollLowPower == lowPower {
            return
        }
        permissionPollTimer?.invalidate()
        permissionPollLowPower = lowPower
        let interval: TimeInterval = lowPower ? 3.0 : 1.5
        let timer = Timer(
            timeInterval: interval,
            target: self,
            selector: #selector(handlePermissionPollTick),
            userInfo: nil,
            repeats: true
        )
        timer.tolerance = lowPower ? 1.0 : 0.5
        RunLoop.main.add(timer, forMode: .common)
        permissionPollTimer = timer
    }

    @objc private func handlePermissionPollTick() {
        checkPermissionAndRetry()
    }

    private func stopPermissionPolling() {
        permissionPollTimer?.invalidate()
        permissionPollTimer = nil
    }

    private func checkPermissionAndRetry() {
        guard isAnyEnabled else {
            stopPermissionPolling()
            isTapRunning = false
            return
        }
        if eventTap.start() {
            stopPermissionPolling()
            isTapRunning = true
            onStateChange?()
        }
    }

    override func shutdown() {
        stopPermissionPolling()
        eventTap.stop()
        isTapRunning = false
    }
}
