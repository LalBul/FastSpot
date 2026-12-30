import Foundation
import AppKit
import CoreAudio
import ServiceManagement

enum OutputTarget: Identifiable, Equatable, Hashable {
    case airPlay(AirPlaySpeaker)
    case local(LocalOutputDevice)

    var id: String {
        switch self {
        case .airPlay(let s): return "airplay:\(s.id)"
        case .local(let d): return "local:\(d.uid)"
        }
    }

    var name: String {
        switch self {
        case .airPlay(let s): return s.name
        case .local(let d): return d.name
        }
    }

    var shortName: String {
        switch self {
        case .airPlay(let s):
            return s.name
        case .local(let d):
            let lower = d.name.lowercased()
            if lower.contains("macbook") || lower.contains("speakers") || lower.contains("динамик") {
                return "MacBook"
            }
            return d.name
        }
    }

    var subtitle: String {
        switch self {
        case .airPlay(let s): return s.subtitle
        case .local(let d): return d.subtitle
        }
    }

    var symbolName: String {
        switch self {
        case .airPlay(let s): return s.symbolName
        case .local(let d): return d.symbolName
        }
    }

    var isAirPlay: Bool {
        if case .airPlay = self { return true }
        return false
    }
}

enum EQScope: String, CaseIterable, Identifiable {
    case airPlayOnly = "HomePod"
    case localOnly = "Mac"
    case allOutputs = "All Outputs"

    var id: String { rawValue }

    init?(savedRawValue: String) {
        if let exact = EQScope(rawValue: savedRawValue) {
            self = exact
            return
        }
        if savedRawValue == "Все выходы" {
            self = .allOutputs
            return
        }
        return nil
    }
}

enum RouterStatus: Equatable {
    case idle
    case connecting(String)
    case active(String)
    case error(String)

    var label: String {
        switch self {
        case .idle: return "Ready — pick an output for any app"
        case .connecting(let name): return "Connecting to \(name)…"
        case .active(let summary): return summary
        case .error(let msg): return msg
        }
    }

    var isActive: Bool {
        if case .active = self { return true }
        return false
    }
}

/// Lightweight observable strictly for VU meter bars so meter ticks
/// never trigger full SwiftUI redraws of the popover controls/equalizer.
@MainActor
final class AudioMeterModel: ObservableObject {
    @Published var airPlayLeft: Float = 0.0
    @Published var airPlayRight: Float = 0.0
}

@MainActor
final class AudioRouterEngine: ObservableObject {
    // MARK: - Published UI State

    let meter = AudioMeterModel()

    @Published var status: RouterStatus = .idle
    @Published var airPlaySpeakers: [AirPlaySpeaker] = []
    @Published var localDevices: [LocalOutputDevice] = []

    /// Primary AirPlay speaker (used for quick-send button & HomePod master volume bar).
    @Published var primaryAirPlaySpeaker: AirPlaySpeaker? = nil
    @Published var airPlayConnectedName: String? = nil

    @Published var apps: [AudioAppInfo] = []
    /// Per-app assigned output target (`bundleID -> OutputTarget`). Missing key = untouched system audio.
    @Published var appRoutes: [String: OutputTarget] = [:]
    /// Per-app volume multiplier (`0.0 ... 1.5`, default `1.0`).
    @Published var appVolumes: [String: Float] = [:]
    /// Per-app mute toggle.
    @Published var appMuted: [String: Bool] = [:]

    /// Hardware AirPlay volume for HomePod (`0.0 ... 1.0`).
    @Published var airPlayVolume: Float = 0.65 {
        didSet {
            UserDefaults.standard.set(airPlayVolume, forKey: "airPlayVolume")
            applyAirPlayVolume()
        }
    }
    @Published var isAirPlayMuted: Bool = false {
        didSet { applyAirPlayVolume() }
    }

    @Published var eqEnabled: Bool = true {
        didSet {
            UserDefaults.standard.set(eqEnabled, forKey: "eqEnabled")
            syncEqualizers()
        }
    }
    @Published var eqScope: EQScope = .airPlayOnly {
        didSet {
            UserDefaults.standard.set(eqScope.rawValue, forKey: "eqScope")
            syncEqualizers()
        }
    }
    @Published var eqPreset: EQPreset = .flat {
        didSet {
            UserDefaults.standard.set(eqPreset.rawValue, forKey: "eqPreset")
        }
    }
    @Published var eqGains: [Double] = [Double](repeating: 0.0, count: 10) {
        didSet {
            UserDefaults.standard.set(eqGains, forKey: "eqGains")
            syncEqualizers()
        }
    }

    @Published var airPlayLatency: Double = 0.80 {
        didSet {
            UserDefaults.standard.set(airPlayLatency, forKey: "airPlayLatency")
            airPlayStreamer.setLatencySeconds(airPlayLatency)
        }
    }

    @Published var launchAtLogin: Bool = false {
        didSet { updateLaunchAtLogin(launchAtLogin) }
    }

    @Published var showSettings: Bool = false
    @Published var showLogs: Bool = false
    @Published var draggingBandIndex: Int? = nil
    @Published var needsAudioPermissionHint: Bool = false
    @Published var logs: [String] = []

    var allTargets: [OutputTarget] {
        airPlaySpeakers.map { .airPlay($0) } + localDevices.map { .local($0) }
    }

    var defaultLocalTarget: OutputTarget? {
        if let def = localDevices.first(where: { $0.isDefault }) {
            return .local(def)
        }
        return localDevices.first.map { .local($0) }
    }

    var hasActiveAirPlayApps: Bool {
        appRoutes.values.contains(where: { $0.isAirPlay })
    }

    // MARK: - Audio Pipeline Internals

    private let discovery = AirPlay2Discovery()
    private let airPlayStreamer = AirPlay2Streamer()
    private let airPlayEQ = Equalizer10Band(sampleRate: AirPlay2Streamer.sampleRate)

    private final class LocalBus: @unchecked Sendable {
        let output: LocalAudioOutput
        let equalizer: Equalizer10Band
        let lock = UnfairLock()
        var taps: [AppProcessTap] = []
        var silentTailBlocks: Int = 10

        init(output: LocalAudioOutput, equalizer: Equalizer10Band) {
            self.output = output
            self.equalizer = equalizer
        }
    }
    private var localBuses: [AudioDeviceID: LocalBus] = [:]

    private let routingLock = UnfairLock()
    private var activeTaps: [String: AppProcessTap] = [:]
    /// Pre-built flat snapshot for AirPlay bus (zero dictionary lookup or heap alloc on audio thread!).
    private var airPlayTapsSnapshot: [AppProcessTap] = []
    private var airPlayMutedAtomic: Bool = false
    private var meterActiveAtomic: Bool = false
    private var airPlaySilentTailBlocks: Int = 10
    private var lastAirPlayMeterL: Float = 0.0
    private var lastAirPlayMeterR: Float = 0.0

    // Event-driven CoreAudio & Workspace listeners (zero background polling when popover is closed!)
    private var processListListener: AudioObjectPropertyListenerBlock?
    private var devicesListener: AudioObjectPropertyListenerBlock?
    private var defaultDeviceListener: AudioObjectPropertyListenerBlock?
    private var terminateObserver: NSObjectProtocol?
    private var pendingProcessCoalesce: DispatchWorkItem?
    private var pendingDeviceCoalesce: DispatchWorkItem?

    // Timers ONLY active while popover is visible
    private var popoverRefreshTimer: Timer?
    private var meterTimer: Timer?
    private var isPopoverVisible: Bool = false

    private var powerActivity: NSObjectProtocol?
    private var connectGeneration: UInt64 = 0
    private var reconnectAttempts: Int = 0
    private var silentWhilePlayingTicks: Int = 0

    private let logFileURL: URL = {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Logs/FastSpot.log")
    }()

    private static let logDateFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    init() {
        let d = UserDefaults.standard
        if d.object(forKey: "airPlayVolume") != nil {
            self.airPlayVolume = max(0.0, min(1.0, d.float(forKey: "airPlayVolume")))
        } else if d.object(forKey: "masterVolume") != nil {
            self.airPlayVolume = max(0.0, min(1.0, d.float(forKey: "masterVolume")))
        }
        if d.object(forKey: "eqEnabled") != nil {
            self.eqEnabled = d.bool(forKey: "eqEnabled")
        }
        if let savedScope = d.string(forKey: "eqScope"), let scope = EQScope(savedRawValue: savedScope) {
            self.eqScope = scope
        }
        if let savedPreset = d.string(forKey: "eqPreset"), let preset = EQPreset(savedRawValue: savedPreset) {
            self.eqPreset = preset
        }
        if let savedGains = d.array(forKey: "eqGains") as? [Double], savedGains.count == 10 {
            self.eqGains = savedGains
        }
        let savedLat = d.double(forKey: "airPlayLatency")
        if savedLat >= 0.4 && savedLat <= 1.5 {
            self.airPlayLatency = savedLat
        }
        self.launchAtLogin = (SMAppService.mainApp.status == .enabled)

        airPlayStreamer.setLatencySeconds(airPlayLatency)
        syncEqualizers()
        wireCallbacks()
    }

    func start() {
        try? "".write(to: logFileURL, atomically: true, encoding: .utf8)
        appendLog("FastSpot 2.2 started — event-driven mixer + Accelerate EQ + zero-alloc E-core AirPlay 2")
        discovery.start()
        installSystemListeners()
        refreshSystemState()
    }

    func setPopoverVisible(_ visible: Bool) {
        isPopoverVisible = visible
        routingLock.lock()
        meterActiveAtomic = visible
        routingLock.unlock()

        if visible {
            refreshSystemState()
            if popoverRefreshTimer == nil {
                popoverRefreshTimer = Timer.scheduledTimer(withTimeInterval: 2.5, repeats: true) { [weak self] _ in
                    Task { @MainActor in
                        self?.refreshSystemState()
                    }
                }
            }
            if meterTimer == nil {
                meterTimer = Timer.scheduledTimer(withTimeInterval: 0.080, repeats: true) { [weak self] _ in
                    Task { @MainActor in
                        self?.pollMeters()
                    }
                }
            }
        } else {
            popoverRefreshTimer?.invalidate()
            popoverRefreshTimer = nil
            meterTimer?.invalidate()
            meterTimer = nil
            if meter.airPlayLeft != 0 { meter.airPlayLeft = 0 }
            if meter.airPlayRight != 0 { meter.airPlayRight = 0 }
        }
    }

    func stopAll() {
        popoverRefreshTimer?.invalidate()
        popoverRefreshTimer = nil
        meterTimer?.invalidate()
        meterTimer = nil
        pendingProcessCoalesce?.cancel()
        pendingDeviceCoalesce?.cancel()
        removeSystemListeners()

        discovery.stop()
        airPlayStreamer.disconnect()
        stopAllLocalBuses()
        stopAllTaps()
        endPowerActivity()
    }

    func rescan() {
        appendLog("Rescanning AirPlay 2 speakers, local devices, and audio apps…")
        discovery.start()
        refreshSystemState()
    }

    // MARK: - Event-Driven CoreAudio & Workspace Listeners

    private func installSystemListeners() {
        let sysObj = AudioObjectID(kAudioObjectSystemObject)

        var procAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let procBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor in
                self?.scheduleProcessListSync()
            }
        }
        if AudioObjectAddPropertyListenerBlock(sysObj, &procAddr, DispatchQueue.main, procBlock) == noErr {
            processListListener = procBlock
        }

        var devAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let devBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor in
                self?.scheduleDeviceListSync()
            }
        }
        if AudioObjectAddPropertyListenerBlock(sysObj, &devAddr, DispatchQueue.main, devBlock) == noErr {
            devicesListener = devBlock
        }

        var defAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let defBlock: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor in
                self?.scheduleDeviceListSync()
            }
        }
        if AudioObjectAddPropertyListenerBlock(sysObj, &defAddr, DispatchQueue.main, defBlock) == noErr {
            defaultDeviceListener = defBlock
        }

        terminateObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didTerminateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] note in
            guard let app = note.userInfo?[NSWorkspace.applicationUserInfoKey] as? NSRunningApplication,
                  let bid = app.bundleIdentifier else { return }
            Task { @MainActor in
                self?.handleAppTerminated(bundleID: bid)
            }
        }
    }

    private func removeSystemListeners() {
        let sysObj = AudioObjectID(kAudioObjectSystemObject)
        if let b = processListListener {
            var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            AudioObjectRemovePropertyListenerBlock(sysObj, &addr, DispatchQueue.main, b)
            processListListener = nil
        }
        if let b = devicesListener {
            var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDevices, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            AudioObjectRemovePropertyListenerBlock(sysObj, &addr, DispatchQueue.main, b)
            devicesListener = nil
        }
        if let b = defaultDeviceListener {
            var addr = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyDefaultOutputDevice, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
            AudioObjectRemovePropertyListenerBlock(sysObj, &addr, DispatchQueue.main, b)
            defaultDeviceListener = nil
        }
        if let obs = terminateObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(obs)
            terminateObserver = nil
        }
    }

    private func scheduleProcessListSync() {
        pendingProcessCoalesce?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                if self.isPopoverVisible {
                    self.refreshSystemState()
                } else {
                    self.reconcileRoutedTapsHeadless()
                }
            }
        }
        pendingProcessCoalesce = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    private func scheduleDeviceListSync() {
        pendingDeviceCoalesce?.cancel()
        let work = DispatchWorkItem { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                if self.isPopoverVisible {
                    self.refreshSystemState()
                } else {
                    self.reconcileLocalDevicesHeadless()
                }
            }
        }
        pendingDeviceCoalesce = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35, execute: work)
    }

    private func handleAppTerminated(bundleID: String) {
        if appRoutes[bundleID] != nil {
            appRoutes.removeValue(forKey: bundleID)
            removeTap(for: bundleID)
            syncBusTapSnapshots()
            reconcileAllOutputs()
        }
        if isPopoverVisible {
            refreshSystemState()
        }
    }

    // MARK: - Per-App Routing & Volume Controls

    func setRoute(for app: AudioAppInfo, target: OutputTarget?) {
        let oldTarget = appRoutes[app.id]
        if oldTarget == target { return }

        if let target {
            appRoutes[app.id] = target
            if appVolumes[app.id] == nil {
                appVolumes[app.id] = 1.0
            }
            if case .airPlay(let sp) = target {
                if primaryAirPlaySpeaker != sp { primaryAirPlaySpeaker = sp }
            }
            installOrUpdateTap(for: app)
            appendLog("Routed \(app.name) → \(target.name)")
        } else {
            appRoutes.removeValue(forKey: app.id)
            if appMuted[app.id] != false { appMuted[app.id] = false }
            if appVolumes[app.id] != 1.0 { appVolumes[app.id] = 1.0 }
            removeTap(for: app.id)
            appendLog("Released \(app.name) back to system audio")
        }

        silentWhilePlayingTicks = 0
        if needsAudioPermissionHint { needsAudioPermissionHint = false }
        reconcileAllOutputs()
        syncBusTapSnapshots()
        if isPopoverVisible {
            refreshSystemState()
        }
    }

    func setAppVolume(for app: AudioAppInfo, volume: Float) {
        let clamped = max(0.0, min(1.5, volume))
        appVolumes[app.id] = clamped
        if appMuted[app.id] == true && clamped > 0.01 {
            appMuted[app.id] = false
        }

        if appRoutes[app.id] == nil, let local = defaultLocalTarget {
            appRoutes[app.id] = local
            installOrUpdateTap(for: app)
            appendLog("Auto-tapped \(app.name) on \(local.name) for volume control")
            reconcileAllOutputs()
            syncBusTapSnapshots()
        }

        routingLock.lock()
        if let tap = activeTaps[app.id] {
            tap.volume = clamped
            tap.isMuted = appMuted[app.id] ?? false
        }
        routingLock.unlock()
    }

    func toggleAppMute(for app: AudioAppInfo) {
        let newMuted = !(appMuted[app.id] ?? false)
        appMuted[app.id] = newMuted

        if appRoutes[app.id] == nil, let local = defaultLocalTarget {
            appRoutes[app.id] = local
            if appVolumes[app.id] == nil { appVolumes[app.id] = 1.0 }
            installOrUpdateTap(for: app)
            appendLog("Auto-tapped \(app.name) on \(local.name) for mute")
            reconcileAllOutputs()
            syncBusTapSnapshots()
        }

        routingLock.lock()
        activeTaps[app.id]?.isMuted = newMuted
        routingLock.unlock()
    }

    func selectEQPreset(_ preset: EQPreset) {
        eqPreset = preset
        if let gains = preset.gains {
            eqGains = gains
        }
    }

    func setEQBand(_ index: Int, gainDB: Double) {
        guard index >= 0 && index < 10 else { return }
        let clamped = max(-12.0, min(12.0, (gainDB * 2.0).rounded() / 2.0))
        if abs(eqGains[index] - clamped) > 0.01 {
            eqGains[index] = clamped
            if eqPreset != .custom {
                eqPreset = .custom
            }
        }
    }

    func resetEQ() {
        eqPreset = .flat
        eqGains = [Double](repeating: 0.0, count: 10)
    }

    func openAudioCaptureSettings() {
        if let url = URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_AudioCapture") {
            NSWorkspace.shared.open(url)
        }
    }

    func appendLog(_ line: String) {
        let entry = "[\(Self.logDateFormatter.string(from: Date()))] \(line)"
        logs.append(entry)
        if logs.count > 120 {
            logs.removeFirst(logs.count - 120)
        }
        if let data = (entry + "\n").data(using: .utf8) {
            if let fh = try? FileHandle(forWritingTo: logFileURL) {
                fh.seekToEndOfFile()
                fh.write(data)
                try? fh.close()
            } else {
                try? data.write(to: logFileURL)
            }
        }
    }

    // MARK: - Wiring & Zero-Allocation Real-Time Bus Mixing

    private func wireCallbacks() {
        discovery.onLog = { [weak self] msg in
            Task { @MainActor in self?.appendLog(msg) }
        }
        discovery.onSpeakersChanged = { [weak self] speakers in
            guard let self else { return }
            if self.airPlaySpeakers != speakers {
                self.airPlaySpeakers = speakers
            }
            if self.primaryAirPlaySpeaker == nil || !speakers.contains(where: { $0.id == self.primaryAirPlaySpeaker?.id }) {
                if self.primaryAirPlaySpeaker != speakers.first {
                    self.primaryAirPlaySpeaker = speakers.first
                }
            }
        }

        airPlayStreamer.onLog = { [weak self] msg in
            Task { @MainActor in self?.appendLog(msg) }
        }
        airPlayStreamer.onStateChange = { [weak self] connected, name in
            Task { @MainActor in
                guard let self else { return }
                let nextName: String? = connected ? name : nil
                if self.airPlayConnectedName != nextName {
                    self.airPlayConnectedName = nextName
                }
                if connected {
                    self.reconnectAttempts = 0
                }
                self.updateStatusSummary()
            }
        }
        airPlayStreamer.onUnexpectedDisconnect = { [weak self] speaker, reason in
            Task { @MainActor in
                guard let self else { return }
                let stillRoutedHere = self.appRoutes.values.contains { target in
                    if case .airPlay(let s) = target { return s.id == speaker.id }
                    return false
                }
                guard stillRoutedHere else { return }
                self.reconnectAttempts += 1
                let delay = min(8.0, 1.5 * Double(self.reconnectAttempts))
                self.appendLog("AirPlay 2 dropped (\(reason)) — reconnecting in \(String(format: "%.1f", delay))s…")
                self.setStatusIfChanged(.connecting(speaker.name))
                let gen = self.connectGeneration
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    guard let self, self.connectGeneration == gen else { return }
                    self.reconcileAllOutputs()
                }
            }
        }

        // AirPlay 2 bus pull callback (44.1 kHz, 1408 frames per micro-burst = 31.9 ms)
        airPlayStreamer.onPullAudio = { [weak self] outPtr, frameCount in
            guard let self else { return false }
            return self.pullAirPlayBus(into: outPtr, frameCount: frameCount)
        }
    }

    private func pullAirPlayBus(into outPtr: UnsafeMutablePointer<Float>, frameCount: Int) -> Bool {
        routingLock.lock()
        let taps = airPlayTapsSnapshot
        let muted = airPlayMutedAtomic
        let computeMeter = meterActiveAtomic
        routingLock.unlock()

        var producedAny = false
        for tap in taps {
            if tap.ringBuffer.mixInto(
                outPtr,
                outFrames: frameCount,
                outputSampleRate: AirPlay2Streamer.sampleRate,
                gain: tap.effectiveGain,
                targetFillSeconds: 0.070
            ) {
                producedAny = true
            }
        }

        if producedAny {
            airPlaySilentTailBlocks = 0
        } else {
            airPlaySilentTailBlocks = min(airPlaySilentTailBlocks + 1, 10)
            if airPlaySilentTailBlocks > 3 {
                // Pure digital silence & EQ filter tail has completely settled — skip DSP!
                return false
            }
        }

        let (mL, mR) = airPlayEQ.processInterleaved(
            outPtr,
            frameCount: frameCount,
            masterGain: muted ? 0.0 : 1.0,
            computeMeter: computeMeter
        )
        if computeMeter {
            routingLock.lock()
            lastAirPlayMeterL = lastAirPlayMeterL * 0.45 + mL * 0.55
            lastAirPlayMeterR = lastAirPlayMeterR * 0.45 + mR * 0.55
            routingLock.unlock()
        }
        return true
    }

    private func pullLocalBus(
        bus: LocalBus,
        into outPtr: UnsafeMutablePointer<Float>,
        frameCount: Int,
        sampleRate: Double
    ) {
        bus.lock.lock()
        let taps = bus.taps
        bus.lock.unlock()

        var producedAny = false
        for tap in taps {
            if tap.ringBuffer.mixInto(
                outPtr,
                outFrames: frameCount,
                outputSampleRate: sampleRate,
                gain: tap.effectiveGain,
                targetFillSeconds: 0.018
            ) {
                producedAny = true
            }
        }

        if producedAny {
            bus.silentTailBlocks = 0
        } else {
            bus.silentTailBlocks = min(bus.silentTailBlocks + 1, 10)
            if bus.silentTailBlocks > 3 {
                return
            }
        }

        bus.equalizer.processInterleaved(outPtr, frameCount: frameCount, masterGain: 1.0, computeMeter: false)
    }

    // MARK: - Headless Background Reconciliation (Zero UI / Zero Icon / Zero LaunchServices Work)

    private func reconcileRoutedTapsHeadless() {
        let routedIDs = Set(appRoutes.keys)
        guard !routedIDs.isEmpty else { return }

        let procMap = AudioSystemMonitor.processObjectIDsForRoutedBundles(routedIDs)
        var changed = false

        for bid in routedIDs {
            let newObjIDs = procMap[bid] ?? []
            routingLock.lock()
            let existing = activeTaps[bid]
            routingLock.unlock()

            if let existing {
                if !newObjIDs.isEmpty && existing.tappedObjectIDs != newObjIDs {
                    appendLog("Updating audio tap for \(existing.appName) (\(newObjIDs.count) proc(s))")
                    do {
                        try existing.start(processObjectIDs: newObjIDs)
                        changed = true
                    } catch {
                        appendLog("Tap update error for \(existing.appName): \(error.localizedDescription)")
                    }
                }
            } else if !newObjIDs.isEmpty {
                let name = apps.first(where: { $0.id == bid })?.name ?? bid
                installOrUpdateTap(bundleID: bid, appName: name, processObjectIDs: newObjIDs)
                changed = true
            }
        }

        if changed {
            syncBusTapSnapshots()
        }
    }

    private func reconcileLocalDevicesHeadless() {
        guard !localBuses.isEmpty else { return }
        let liveIDs = Set(AudioSystemMonitor.listLocalOutputDevices().map(\.id))
        var droppedAny = false

        for (bid, target) in appRoutes {
            if case .local(let dev) = target, !liveIDs.contains(dev.id) {
                appRoutes.removeValue(forKey: bid)
                removeTap(for: bid)
                appendLog("Output device \(dev.name) disconnected — released \(bid)")
                droppedAny = true
            }
        }

        if droppedAny {
            reconcileAllOutputs()
            syncBusTapSnapshots()
        }
    }

    // MARK: - Full UI Device & Process Refresh (Only on Startup or While Popover is Visible)

    private func refreshSystemState() {
        let devices = AudioSystemMonitor.listLocalOutputDevices()
        if devices != localDevices {
            localDevices = devices
        }

        let routedIDs = Set(appRoutes.keys)
        let currentApps = AudioSystemMonitor.listAudioApps(currentlyRoutedBundleIDs: routedIDs)
        if currentApps != apps {
            apps = currentApps
        }

        var anyRoutedAppPlaying = false
        var anyTapObservedAudio = false
        var tapTopologyChanged = false

        for app in currentApps where appRoutes[app.id] != nil {
            if app.isPlaying { anyRoutedAppPlaying = true }
            routingLock.lock()
            let existing = activeTaps[app.id]
            routingLock.unlock()

            if let existing {
                if existing.hasObservedNonZeroAudio { anyTapObservedAudio = true }
                if !app.processObjectIDs.isEmpty && existing.tappedObjectIDs != app.processObjectIDs {
                    appendLog("Updating audio tap for \(app.name) (\(app.processObjectIDs.count) proc(s))")
                    installOrUpdateTap(for: app)
                    tapTopologyChanged = true
                }
            } else {
                installOrUpdateTap(for: app)
                tapTopologyChanged = true
            }
        }

        // Release taps for apps that completely quit
        let liveIDs = Set(currentApps.map(\.id))
        let vanished = routedIDs.subtracting(liveIDs)
        for bid in vanished {
            appRoutes.removeValue(forKey: bid)
            removeTap(for: bid)
            tapTopologyChanged = true
        }
        if !vanished.isEmpty {
            reconcileAllOutputs()
        }
        if tapTopologyChanged {
            syncBusTapSnapshots()
        }

        if anyRoutedAppPlaying && !anyTapObservedAudio {
            silentWhilePlayingTicks += 1
            if silentWhilePlayingTicks >= 2 && !needsAudioPermissionHint {
                needsAudioPermissionHint = true
            }
        } else if anyTapObservedAudio {
            silentWhilePlayingTicks = 0
            if needsAudioPermissionHint {
                needsAudioPermissionHint = false
            }
        }
    }

    // MARK: - Simultaneous Output Reconciliation

    private func reconcileAllOutputs() {
        connectGeneration &+= 1
        let gen = connectGeneration

        let neededAirPlaySpeaker: AirPlaySpeaker? = appRoutes.values.compactMap { target -> AirPlaySpeaker? in
            if case .airPlay(let s) = target { return s }
            return nil
        }.first

        var neededLocalDevices: [AudioDeviceID: LocalOutputDevice] = [:]
        for target in appRoutes.values {
            if case .local(let d) = target {
                neededLocalDevices[d.id] = d
            }
        }

        if neededAirPlaySpeaker != nil || !neededLocalDevices.isEmpty {
            beginPowerActivity()
        } else {
            endPowerActivity()
        }

        // Reconcile Local CoreAudio output buses
        for (devID, bus) in localBuses where neededLocalDevices[devID] == nil {
            bus.output.stop()
            localBuses.removeValue(forKey: devID)
            appendLog("Stopped local output bus (device \(devID))")
        }
        for (devID, dev) in neededLocalDevices where localBuses[devID] == nil {
            let out = LocalAudioOutput()
            let eq = Equalizer10Band(sampleRate: 48000.0)
            eq.setGains(eqGains)
            eq.setEnabled(eqEnabled && (eqScope == .localOnly || eqScope == .allOutputs))
            let bus = LocalBus(output: out, equalizer: eq)
            out.onPullAudio = { [weak self, weak bus] ptr, frames, sr in
                guard let self, let bus else { return }
                self.pullLocalBus(bus: bus, into: ptr, frameCount: frames, sampleRate: sr)
            }
            do {
                try out.start(deviceID: devID)
                eq.setSampleRate(out.sampleRate)
                localBuses[devID] = bus
                appendLog("Started local output bus: \(dev.name)")
            } catch {
                appendLog("Local output bus failed (\(dev.name)): \(error.localizedDescription)")
                setStatusIfChanged(.error("Local output error"))
            }
        }

        syncBusTapSnapshots()

        // Reconcile AirPlay 2 bus
        if let speaker = neededAirPlaySpeaker {
            applyAirPlayVolume()
            if airPlayStreamer.connectedSpeaker != speaker {
                setStatusIfChanged(.connecting(speaker.name))
                let vol = isAirPlayMuted ? 0.0 : airPlayVolume
                let streamer = airPlayStreamer
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    do {
                        try streamer.connect(to: speaker, initialVolumePercent: vol)
                        Task { @MainActor in
                            guard let self, self.connectGeneration == gen else { return }
                            if self.airPlayConnectedName != speaker.name {
                                self.airPlayConnectedName = speaker.name
                            }
                            self.updateStatusSummary()
                        }
                    } catch {
                        Task { @MainActor in
                            guard let self, self.connectGeneration == gen else { return }
                            self.appendLog("AirPlay 2 connect error: \(error.localizedDescription)")
                            self.setStatusIfChanged(.error("AirPlay 2 error"))
                        }
                    }
                }
            }
        } else {
            if airPlayConnectedName != nil { airPlayConnectedName = nil }
            DispatchQueue.global(qos: .utility).async { [weak self] in
                self?.airPlayStreamer.disconnect()
            }
        }

        updateStatusSummary()
    }

    private func setStatusIfChanged(_ next: RouterStatus) {
        if status != next {
            status = next
        }
    }

    private func updateStatusSummary() {
        if appRoutes.isEmpty {
            setStatusIfChanged(.idle)
            return
        }
        var parts: [String] = []
        if let apName = airPlayConnectedName {
            let count = appRoutes.values.filter { $0.isAirPlay }.count
            parts.append(count > 1 ? "\(apName) (\(count))" : apName)
        } else if hasActiveAirPlayApps {
            if let sp = appRoutes.values.compactMap({ target -> String? in
                if case .airPlay(let s) = target { return s.name }
                return nil
            }).first {
                setStatusIfChanged(.connecting(sp))
                return
            }
        }
        let localNames = Set(appRoutes.values.compactMap { target -> String? in
            if case .local = target { return target.shortName }
            return nil
        })
        parts.append(contentsOf: localNames.sorted())
        setStatusIfChanged(.active(parts.joined(separator: " + ")))
    }

    // MARK: - Tap Lifecycle & Zero-Alloc Bus Snapshot Sync

    private func syncBusTapSnapshots() {
        routingLock.lock()
        var apTaps: [AppProcessTap] = []
        var localMap: [AudioDeviceID: [AppProcessTap]] = [:]

        for (bid, target) in appRoutes {
            guard let tap = activeTaps[bid] else { continue }
            switch target {
            case .airPlay:
                apTaps.append(tap)
            case .local(let dev):
                localMap[dev.id, default: []].append(tap)
            }
        }
        airPlayTapsSnapshot = apTaps
        routingLock.unlock()

        for (devID, bus) in localBuses {
            let list = localMap[devID] ?? []
            bus.lock.lock()
            bus.taps = list
            bus.lock.unlock()
        }
    }

    private func installOrUpdateTap(for app: AudioAppInfo) {
        installOrUpdateTap(bundleID: app.id, appName: app.name, processObjectIDs: app.processObjectIDs)
    }

    private func installOrUpdateTap(bundleID: String, appName: String, processObjectIDs: [AudioObjectID]) {
        let vol = appVolumes[bundleID] ?? 1.0
        let muted = appMuted[bundleID] ?? false

        routingLock.lock()
        let tap = activeTaps[bundleID] ?? AppProcessTap(bundleID: bundleID, appName: appName)
        tap.volume = vol
        tap.isMuted = muted
        activeTaps[bundleID] = tap
        routingLock.unlock()

        do {
            try tap.start(processObjectIDs: processObjectIDs)
        } catch {
            appendLog("Tap error for \(appName): \(error.localizedDescription)")
            setStatusIfChanged(.error("Audio access denied (\(appName))"))
            if !needsAudioPermissionHint { needsAudioPermissionHint = true }
        }
    }

    private func removeTap(for bundleID: String) {
        routingLock.lock()
        let tap = activeTaps.removeValue(forKey: bundleID)
        routingLock.unlock()
        tap?.stop()
    }

    private func stopAllTaps() {
        routingLock.lock()
        let all = Array(activeTaps.values)
        activeTaps.removeAll()
        airPlayTapsSnapshot = []
        routingLock.unlock()
        for t in all { t.stop() }
    }

    private func stopAllLocalBuses() {
        for bus in localBuses.values {
            bus.lock.lock()
            bus.taps = []
            bus.lock.unlock()
            bus.output.stop()
        }
        localBuses.removeAll()
    }

    private func syncEqualizers() {
        let applyToAirPlay = eqEnabled && (eqScope == .airPlayOnly || eqScope == .allOutputs)
        let applyToLocal = eqEnabled && (eqScope == .localOnly || eqScope == .allOutputs)

        airPlayEQ.setGains(eqGains)
        airPlayEQ.setEnabled(applyToAirPlay)

        for bus in localBuses.values {
            bus.equalizer.setGains(eqGains)
            bus.equalizer.setEnabled(applyToLocal)
        }
    }

    private func applyAirPlayVolume() {
        let effective = isAirPlayMuted ? 0.0 : airPlayVolume
        routingLock.lock()
        airPlayMutedAtomic = isAirPlayMuted || airPlayVolume <= 0.005
        routingLock.unlock()
        airPlayStreamer.setVolume(percent: effective)
    }

    private func pollMeters() {
        guard isPopoverVisible else { return }
        guard hasActiveAirPlayApps else {
            if meter.airPlayLeft != 0 { meter.airPlayLeft = 0 }
            if meter.airPlayRight != 0 { meter.airPlayRight = 0 }
            return
        }

        routingLock.lock()
        let l = lastAirPlayMeterL
        let r = lastAirPlayMeterR
        lastAirPlayMeterL *= 0.78
        lastAirPlayMeterR *= 0.78
        routingLock.unlock()

        let clampedL: Float = l < 0.004 ? 0.0 : l
        let clampedR: Float = r < 0.004 ? 0.0 : r
        if abs(meter.airPlayLeft - clampedL) > 0.004 {
            meter.airPlayLeft = clampedL
        }
        if abs(meter.airPlayRight - clampedR) > 0.004 {
            meter.airPlayRight = clampedR
        }
    }

    // MARK: - Power Assertion & Launch at Login

    private func beginPowerActivity() {
        guard powerActivity == nil else { return }
        // Prevents App Nap during background playback WITHOUT `.latencyCritical`,
        // allowing Apple Silicon macOS to schedule FastSpot onto Efficiency cores while gaming.
        powerActivity = ProcessInfo.processInfo.beginActivity(
            options: [.userInitiatedAllowingIdleSystemSleep],
            reason: "FastSpot per-app audio routing, equalizer, and AirPlay 2 streaming"
        )
    }

    private func endPowerActivity() {
        if let act = powerActivity {
            ProcessInfo.processInfo.endActivity(act)
            powerActivity = nil
        }
    }

    private func updateLaunchAtLogin(_ enabled: Bool) {
        do {
            if enabled {
                try SMAppService.mainApp.register()
            } else {
                try SMAppService.mainApp.unregister()
            }
        } catch {
            appendLog("Launch at login error: \(error.localizedDescription)")
        }
    }
}
