import Foundation
import AppKit
import CoreAudio
import AudioToolbox

// MARK: - Models

struct AudioAppInfo: Identifiable, Equatable {
    let id: String                    // Grouping bundle ID, e.g. "com.google.Chrome", "com.spotify.client"
    let name: String                  // Localized user-friendly app name
    let icon: NSImage?
    let processObjectIDs: [AudioObjectID]
    let isPlaying: Bool

    static func == (lhs: AudioAppInfo, rhs: AudioAppInfo) -> Bool {
        lhs.id == rhs.id &&
        lhs.name == rhs.name &&
        lhs.processObjectIDs == rhs.processObjectIDs &&
        lhs.isPlaying == rhs.isPlaying
    }
}

struct LocalOutputDevice: Identifiable, Equatable, Hashable {
    let id: AudioDeviceID
    let uid: String
    let name: String
    let transportType: UInt32
    let isDefault: Bool

    var symbolName: String {
        switch transportType {
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE:
            return "airpodspro"
        case kAudioDeviceTransportTypeUSB:
            return "headphones"
        case kAudioDeviceTransportTypeDisplayPort, kAudioDeviceTransportTypeHDMI:
            return "display"
        default:
            return "laptopcomputer"
        }
    }

    var subtitle: String {
        switch transportType {
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE:
            return "Bluetooth"
        case kAudioDeviceTransportTypeUSB:
            return "USB Audio"
        default:
            return "Built-in Mac Audio"
        }
    }
}

// MARK: - CoreAudio System Monitor (Apps + Local Output Devices)

final class AudioSystemMonitor {
    private static let ignoredBundlePrefixes: [String] = [
        "com.fastspot.",
        "com.apple.controlcenter",
        "com.apple.mediaremoted",
        "com.apple.audiomxd",
        "com.apple.cmio.",
        "com.apple.TelephonyUtilities",
        "com.apple.avconferenced",
        "com.apple.cloudpaird",
        "com.apple.assistantd",
        "com.apple.universalaccessd",
        "com.apple.CoreSpeech",
        "com.apple.accessibility.",
        "com.apple.Siri",
        "com.apple.mediaanalysisd",
        "com.apple.MediaRemoteUIService",
        "com.apple.PowerChime",
        "com.apple.QuickLook",
        "com.apple.quicklook.",
        "com.apple.systemuiserver",
        "com.apple.notificationcenterui",
        "com.apple.dock",
        "com.apple.finder",
        "com.apple.WindowManager",
        "systemsoundserverd"
    ]

    private static let helperMappings: [(prefix: String, parent: String)] = [
        ("com.google.Chrome.helper", "com.google.Chrome"),
        ("com.google.Chrome.canary.helper", "com.google.Chrome.canary"),
        ("company.thebrowser.Browser.helper", "company.thebrowser.Browser"), // Arc
        ("com.brave.Browser.helper", "com.brave.Browser"),
        ("com.microsoft.edgemac.helper", "com.microsoft.edgemac"),
        ("com.operasoftware.Opera.helper", "com.operasoftware.Opera"),
        ("com.vivaldi.Vivaldi.helper", "com.vivaldi.Vivaldi"),
        ("ru.yandex.desktop.yandex-browser.helper", "ru.yandex.desktop.yandex-browser"),
        ("com.apple.WebKit.", "com.apple.Safari"),
        ("com.spotify.client.", "com.spotify.client"),
        ("com.hnc.Discord.", "com.hnc.Discord"),
        ("org.mozilla.firefox.", "org.mozilla.firefox"),
        ("app.zen-browser.zen.", "app.zen-browser.zen"),
        ("com.readdle.SparkDesktop.", "com.readdle.SparkDesktop"),
        ("us.zoom.xos.", "us.zoom.xos"),
        ("com.tinyspeck.slackmacgap.", "com.tinyspeck.slackmacgap"),
    ]

    private static let priorityBundles: Set<String> = [
        "com.spotify.client",
        "com.google.Chrome",
        "com.apple.Safari",
        "company.thebrowser.Browser",
        "com.apple.Music",
        "org.mozilla.firefox",
        "com.brave.Browser",
        "ru.yandex.desktop.yandex-browser",
        "org.videolan.vlc"
    ]

    /// Persistent icon cache keyed by canonical bundleID so we never hit IconServices/LaunchServices repeatedly.
    private static var iconCache: [String: NSImage] = [:]

    private static func cachedIcon(for bundleID: String, app: NSRunningApplication?) -> NSImage? {
        if let cached = iconCache[bundleID] {
            return cached
        }
        guard let icon = app?.icon else { return nil }
        if iconCache.count > 128 {
            iconCache.removeAll(keepingCapacity: true)
        }
        iconCache[bundleID] = icon
        return icon
    }

    /// Maps helper/renderer bundle IDs to their user-facing parent bundle ID using pre-indexed running-app maps.
    private static func canonicalBundleID(
        for rawBundleID: String,
        pid: pid_t,
        appsByBundle: [String: NSRunningApplication],
        appsByPID: [pid_t: NSRunningApplication]
    ) -> (bundleID: String, app: NSRunningApplication?) {
        for m in helperMappings {
            if rawBundleID == m.prefix || rawBundleID.hasPrefix(m.prefix) {
                return (m.parent, appsByBundle[m.parent])
            }
        }

        if let range = rawBundleID.range(of: ".helper", options: .caseInsensitive) {
            let candidate = String(rawBundleID[..<range.lowerBound])
            if let parentApp = appsByBundle[candidate] {
                return (candidate, parentApp)
            }
        }

        if let exactApp = appsByPID[pid] {
            let bid = exactApp.bundleIdentifier ?? rawBundleID
            return (bid, exactApp)
        }

        return (rawBundleID, appsByBundle[rawBundleID])
    }

    /// Fast string-only canonicalizer used for headless background reconciliation (zero LaunchServices/NSWorkspace IPC).
    private static func fastCanonicalBundleID(for rawBundleID: String) -> String {
        for m in helperMappings {
            if rawBundleID == m.prefix || rawBundleID.hasPrefix(m.prefix) {
                return m.parent
            }
        }
        if let range = rawBundleID.range(of: ".helper", options: .caseInsensitive) {
            return String(rawBundleID[..<range.lowerBound])
        }
        return rawBundleID
    }

    static func defaultOutputDeviceUID() -> String? {
        guard let devID = defaultOutputDeviceID() else { return nil }
        return deviceUID(for: devID)
    }

    static func defaultOutputDeviceID() -> AudioDeviceID? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var devID: AudioDeviceID = kAudioObjectUnknown
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &devID)
        return (status == noErr && devID != kAudioObjectUnknown) ? devID : nil
    }

    static func deviceUID(for deviceID: AudioDeviceID) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceUID,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &cfStr)
        guard status == noErr else { return nil }
        return cfStr?.takeRetainedValue() as String?
    }

    static func deviceName(for deviceID: AudioDeviceID) -> String {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioObjectPropertyName,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var cfStr: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        let status = AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, &cfStr)
        guard status == noErr, let name = cfStr?.takeRetainedValue() as String? else { return "Audio Device" }
        return name
    }

    static func hasOutputStreams(deviceID: AudioDeviceID) -> Bool {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: kAudioDevicePropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(deviceID, &addr, 0, nil, &size) == noErr, size > 0 else { return false }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(deviceID, &addr, 0, nil, &size, raw) == noErr else { return false }
        let abl = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return abl.reduce(0) { $0 + Int($1.mNumberChannels) } > 0
    }

    static func listLocalOutputDevices() -> [LocalOutputDevice] {
        let defaultID = defaultOutputDeviceID()
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr, size > 0 else {
            return []
        }
        let count = Int(size) / MemoryLayout<AudioDeviceID>.size
        var ids = [AudioDeviceID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &ids) == noErr else {
            return []
        }

        var devices: [LocalOutputDevice] = []
        devices.reserveCapacity(count)
        for id in ids {
            guard hasOutputStreams(deviceID: id), let uid = deviceUID(for: id) else { continue }
            if uid.hasPrefix("com.fastspot.tap.") { continue }
            let name = deviceName(for: id)

            var tAddr = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyTransportType,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain
            )
            var transport: UInt32 = 0
            var tSize = UInt32(MemoryLayout<UInt32>.size)
            AudioObjectGetPropertyData(id, &tAddr, 0, nil, &tSize, &transport)

            devices.append(LocalOutputDevice(
                id: id,
                uid: uid,
                name: name,
                transportType: transport,
                isDefault: id == defaultID
            ))
        }
        return devices.sorted { lhs, rhs in
            if lhs.isDefault != rhs.isDefault { return lhs.isDefault }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }

    /// Ultra-lightweight headless query used when popover is hidden: ONLY fetches CoreAudio process IDs
    /// belonging to currently routed bundle IDs. Zero LaunchServices XPC, zero IconServices lookups!
    static func processObjectIDsForRoutedBundles(_ routedBundleIDs: Set<String>) -> [String: [AudioObjectID]] {
        guard !routedBundleIDs.isEmpty else { return [:] }

        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr, size > 0 else {
            return [:]
        }
        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        var procIDs = [AudioObjectID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &procIDs) == noErr else {
            return [:]
        }

        let myPID = ProcessInfo.processInfo.processIdentifier
        var result: [String: [AudioObjectID]] = [:]
        var pidAddr = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyPID, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var bidAddr = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyBundleID, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)

        for objID in procIDs {
            var pid: pid_t = 0
            var ps = UInt32(MemoryLayout<pid_t>.size)
            AudioObjectGetPropertyData(objID, &pidAddr, 0, nil, &ps, &pid)
            if pid == myPID || pid <= 0 { continue }

            var bidCF: Unmanaged<CFString>?
            var bs = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            AudioObjectGetPropertyData(objID, &bidAddr, 0, nil, &bs, &bidCF)
            guard let rawBundle = bidCF?.takeRetainedValue() as String?, !rawBundle.isEmpty else { continue }

            let canon = fastCanonicalBundleID(for: rawBundle)
            if routedBundleIDs.contains(canon) {
                result[canon, default: []].append(objID)
            }
        }

        for k in result.keys {
            result[k]?.sort()
        }
        return result
    }

    /// Lists audio-active and media-capable running apps for the visible popover UI.
    /// Fetches `NSWorkspace.shared.runningApplications` ONCE and reuses cached icons.
    static func listAudioApps(currentlyRoutedBundleIDs: Set<String>) -> [AudioAppInfo] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyProcessObjectList,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size) == noErr, size > 0 else {
            return []
        }
        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        var procIDs = [AudioObjectID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &procIDs) == noErr else {
            return []
        }

        // Snapshot NSWorkspace running apps ONCE (avoids N*M LaunchServices XPC calls!)
        let runningApps = NSWorkspace.shared.runningApplications
        var appsByBundle: [String: NSRunningApplication] = [:]
        var appsByPID: [pid_t: NSRunningApplication] = [:]
        appsByBundle.reserveCapacity(runningApps.count)
        appsByPID.reserveCapacity(runningApps.count)
        for app in runningApps {
            appsByPID[app.processIdentifier] = app
            if let bid = app.bundleIdentifier, appsByBundle[bid] == nil {
                appsByBundle[bid] = app
            }
        }

        let myPID = ProcessInfo.processInfo.processIdentifier

        struct Bucket {
            var name: String
            var icon: NSImage?
            var objectIDs: [AudioObjectID]
            var isPlaying: Bool
        }
        var grouped: [String: Bucket] = [:]
        var pidAddr = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyPID, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var bidAddr = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyBundleID, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var runAddr = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyIsRunningOutput, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)

        for objID in procIDs {
            var pid: pid_t = 0
            var ps = UInt32(MemoryLayout<pid_t>.size)
            AudioObjectGetPropertyData(objID, &pidAddr, 0, nil, &ps, &pid)
            if pid == myPID || pid <= 0 { continue }

            var bidCF: Unmanaged<CFString>?
            var bs = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
            AudioObjectGetPropertyData(objID, &bidAddr, 0, nil, &bs, &bidCF)
            let rawBundle = (bidCF?.takeRetainedValue() as String?) ?? ""
            if rawBundle.isEmpty { continue }

            if ignoredBundlePrefixes.contains(where: { rawBundle.hasPrefix($0) }) { continue }

            var running: UInt32 = 0
            var rs = UInt32(MemoryLayout<UInt32>.size)
            AudioObjectGetPropertyData(objID, &runAddr, 0, nil, &rs, &running)

            let (canonID, runningApp) = canonicalBundleID(
                for: rawBundle,
                pid: pid,
                appsByBundle: appsByBundle,
                appsByPID: appsByPID
            )
            if ignoredBundlePrefixes.contains(where: { canonID.hasPrefix($0) }) { continue }

            if var existing = grouped[canonID] {
                if !existing.objectIDs.contains(objID) { existing.objectIDs.append(objID) }
                existing.isPlaying = existing.isPlaying || (running != 0)
                grouped[canonID] = existing
                continue
            }

            // Only query activationPolicy (LaunchServices IPC) if not currently playing and not routed
            if running == 0 && !currentlyRoutedBundleIDs.contains(canonID) {
                guard runningApp?.activationPolicy == .regular else { continue }
            }

            let displayName = runningApp?.localizedName ?? rawBundle.components(separatedBy: ".").last ?? rawBundle
            let icon = cachedIcon(for: canonID, app: runningApp)

            grouped[canonID] = Bucket(
                name: displayName,
                icon: icon,
                objectIDs: [objID],
                isPlaying: running != 0
            )
        }

        // Surface well-known media apps even before they open an audio stream
        for bid in priorityBundles where grouped[bid] == nil {
            guard let app = appsByBundle[bid] else { continue }
            grouped[bid] = Bucket(
                name: app.localizedName ?? bid,
                icon: cachedIcon(for: bid, app: app),
                objectIDs: [],
                isPlaying: false
            )
        }

        return grouped.map { (bid, b) in
            AudioAppInfo(
                id: bid,
                name: b.name,
                icon: b.icon,
                processObjectIDs: b.objectIDs.sorted(),
                isPlaying: b.isPlaying
            )
        }
        .sorted { lhs, rhs in
            let lRouted = currentlyRoutedBundleIDs.contains(lhs.id)
            let rRouted = currentlyRoutedBundleIDs.contains(rhs.id)
            if lRouted != rRouted { return lRouted }
            if lhs.isPlaying != rhs.isPlaying { return lhs.isPlaying }
            return lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
        }
    }
}

// MARK: - Per-App CoreAudio Process Tap (Direct RT C Callback, Zero Dispatch Hop)

private let kAudioBufferListBuffersOffset = MemoryLayout<AudioBufferList>.offset(of: \.mBuffers)!

/// Captures a specific app's audio via CoreAudio Process Tap (`.mutedWhenTapped`) into a `StereoResamplingRingBuffer`.
final class AppProcessTap: @unchecked Sendable {
    let bundleID: String
    let appName: String
    let ringBuffer = StereoResamplingRingBuffer(capacityFrames: 32768)

    private let lock = UnfairLock()
    private var tapID: AudioObjectID = kAudioObjectUnknown
    private var aggregateDeviceID: AudioDeviceID = kAudioObjectUnknown
    private var ioProcID: AudioDeviceIOProcID?
    private(set) var tappedObjectIDs: [AudioObjectID] = []
    private var gainValue: Float = 1.0
    private var mutedValue: Bool = false

    private(set) var hasObservedNonZeroAudio: Bool = false

    var volume: Float {
        get { lock.lock(); let v = gainValue; lock.unlock(); return v }
        set { lock.lock(); gainValue = max(0, min(1.5, newValue)); lock.unlock() }
    }

    var isMuted: Bool {
        get { lock.lock(); let v = mutedValue; lock.unlock(); return v }
        set { lock.lock(); mutedValue = newValue; lock.unlock() }
    }

    var effectiveGain: Float {
        lock.lock()
        let g = mutedValue ? 0.0 : gainValue
        lock.unlock()
        return g
    }

    init(bundleID: String, appName: String) {
        self.bundleID = bundleID
        self.appName = appName
    }

    deinit {
        stop()
    }

    /// Direct C-convention AudioDeviceIOProc running inline on CoreAudio's RT thread (zero GCD queue hop, zero allocations).
    private static let rtIOProc: AudioDeviceIOProc = { _, _, inInputData, _, outOutputData, _, inClientData -> OSStatus in
        guard let inClientData else { return noErr }
        let me = Unmanaged<AppProcessTap>.fromOpaque(inClientData).takeUnretainedValue()

        // Zero any output buffers on the private aggregate so nothing leaks to Mac speakers
        let numOut = Int(outOutputData.pointee.mNumberBuffers)
        if numOut > 0 {
            let outBufs = UnsafeMutableRawPointer(outOutputData)
                .advanced(by: kAudioBufferListBuffersOffset)
                .assumingMemoryBound(to: AudioBuffer.self)
            for i in 0..<numOut {
                if let ptr = outBufs[i].mData {
                    memset(ptr, 0, Int(outBufs[i].mDataByteSize))
                }
            }
        }

        let numIn = Int(inInputData.pointee.mNumberBuffers)
        guard numIn > 0 else { return noErr }
        let inBufs = UnsafeRawPointer(inInputData)
            .advanced(by: kAudioBufferListBuffersOffset)
            .assumingMemoryBound(to: AudioBuffer.self)

        var sawAudio = false
        if numIn >= 2 {
            // Non-interleaved Float32 stereo
            let b0 = inBufs[0]
            let b1 = inBufs[1]
            let frames = min(Int(b0.mDataByteSize), Int(b1.mDataByteSize)) / MemoryLayout<Float>.size
            if frames > 0,
               let p0 = b0.mData?.assumingMemoryBound(to: Float.self),
               let p1 = b1.mData?.assumingMemoryBound(to: Float.self) {
                sawAudio = me.ringBuffer.write(leftSrc: p0, leftStride: 1, rightSrc: p1, rightStride: 1, frameCount: frames)
            }
        } else {
            // Interleaved Float32 (stereo or mono)
            let b0 = inBufs[0]
            let ch = max(1, Int(b0.mNumberChannels))
            let frames = Int(b0.mDataByteSize) / (MemoryLayout<Float>.size * ch)
            if frames > 0, let p = b0.mData?.assumingMemoryBound(to: Float.self) {
                if ch >= 2 {
                    sawAudio = me.ringBuffer.write(leftSrc: p, leftStride: ch, rightSrc: p.advanced(by: 1), rightStride: ch, frameCount: frames)
                } else {
                    sawAudio = me.ringBuffer.write(leftSrc: p, leftStride: 1, rightSrc: p, rightStride: 1, frameCount: frames)
                }
            }
        }

        if sawAudio && !me.hasObservedNonZeroAudio {
            me.hasObservedNonZeroAudio = true
        }
        return noErr
    }

    func start(processObjectIDs: [AudioObjectID]) throws {
        stop()
        guard !processObjectIDs.isEmpty else {
            lock.lock()
            tappedObjectIDs = []
            lock.unlock()
            return
        }

        guard let defaultOutUID = AudioSystemMonitor.defaultOutputDeviceUID() else {
            throw NSError(domain: "FastSpot.Tap", code: -1, userInfo: [NSLocalizedDescriptionKey: "No default output device found"])
        }

        let desc = CATapDescription(stereoMixdownOfProcesses: processObjectIDs)
        desc.name = "FastSpot Tap - \(appName)"
        desc.isPrivate = true
        desc.muteBehavior = .mutedWhenTapped

        var newTapID: AudioObjectID = kAudioObjectUnknown
        let tapStatus = AudioHardwareCreateProcessTap(desc, &newTapID)
        guard tapStatus == noErr, newTapID != kAudioObjectUnknown else {
            throw NSError(domain: "FastSpot.Tap", code: Int(tapStatus), userInfo: [NSLocalizedDescriptionKey: "AudioHardwareCreateProcessTap failed (\(tapStatus))"])
        }

        var tapFormat = AudioStreamBasicDescription()
        var fmtSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var fmtAddr = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let fmtStatus = AudioObjectGetPropertyData(newTapID, &fmtAddr, 0, nil, &fmtSize, &tapFormat)
        let tapSampleRate = (fmtStatus == noErr && tapFormat.mSampleRate > 8000) ? tapFormat.mSampleRate : 48000.0
        ringBuffer.setInputSampleRate(tapSampleRate)

        let aggUID = "com.fastspot.tap.\(UUID().uuidString)"
        let aggDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey: "FastSpot Tap (\(appName))",
            kAudioAggregateDeviceUIDKey: aggUID,
            kAudioAggregateDeviceMainSubDeviceKey: defaultOutUID,
            kAudioAggregateDeviceIsPrivateKey: true,
            kAudioAggregateDeviceIsStackedKey: false,
            kAudioAggregateDeviceTapAutoStartKey: true,
            kAudioAggregateDeviceSubDeviceListKey: [
                [kAudioSubDeviceUIDKey: defaultOutUID]
            ],
            kAudioAggregateDeviceTapListKey: [
                [
                    kAudioSubTapDriftCompensationKey: true,
                    kAudioSubTapUIDKey: desc.uuid.uuidString
                ]
            ]
        ]

        var newAggID: AudioDeviceID = kAudioObjectUnknown
        let aggStatus = AudioHardwareCreateAggregateDevice(aggDesc as CFDictionary, &newAggID)
        guard aggStatus == noErr, newAggID != kAudioObjectUnknown else {
            AudioHardwareDestroyProcessTap(newTapID)
            throw NSError(domain: "FastSpot.Tap", code: Int(aggStatus), userInfo: [NSLocalizedDescriptionKey: "AudioHardwareCreateAggregateDevice failed (\(aggStatus))"])
        }

        // Direct C IOProc (no GCD DispatchQueue hop on every audio callback)
        var newProcID: AudioDeviceIOProcID?
        let selfPtr = Unmanaged.passUnretained(self).toOpaque()
        let createStatus = AudioDeviceCreateIOProcID(newAggID, Self.rtIOProc, selfPtr, &newProcID)

        guard createStatus == noErr, let procID = newProcID else {
            AudioHardwareDestroyAggregateDevice(newAggID)
            AudioHardwareDestroyProcessTap(newTapID)
            throw NSError(domain: "FastSpot.Tap", code: Int(createStatus), userInfo: [NSLocalizedDescriptionKey: "AudioDeviceCreateIOProcID failed (\(createStatus))"])
        }

        let startStatus = AudioDeviceStart(newAggID, procID)
        guard startStatus == noErr else {
            AudioDeviceDestroyIOProcID(newAggID, procID)
            AudioHardwareDestroyAggregateDevice(newAggID)
            AudioHardwareDestroyProcessTap(newTapID)
            throw NSError(domain: "FastSpot.Tap", code: Int(startStatus), userInfo: [NSLocalizedDescriptionKey: "AudioDeviceStart failed (\(startStatus))"])
        }

        lock.lock()
        tapID = newTapID
        aggregateDeviceID = newAggID
        ioProcID = procID
        tappedObjectIDs = processObjectIDs
        lock.unlock()
    }

    func stop() {
        lock.lock()
        let agg = aggregateDeviceID
        let proc = ioProcID
        let tap = tapID
        aggregateDeviceID = kAudioObjectUnknown
        ioProcID = nil
        tapID = kAudioObjectUnknown
        tappedObjectIDs = []
        lock.unlock()

        if agg != kAudioObjectUnknown, let proc {
            AudioDeviceStop(agg, proc)
            AudioDeviceDestroyIOProcID(agg, proc)
        }
        if agg != kAudioObjectUnknown {
            AudioHardwareDestroyAggregateDevice(agg)
        }
        if tap != kAudioObjectUnknown {
            AudioHardwareDestroyProcessTap(tap)
        }
        ringBuffer.reset()
    }
}

// MARK: - Local CoreAudio Output Player (Mac Speakers / AirPods / Headphones)

/// Plays mixed + EQ'd stereo Float32 audio directly to a chosen local CoreAudio output device via AUHAL.
final class LocalAudioOutput: @unchecked Sendable {
    private var audioUnit: AudioComponentInstance?
    private let lock = UnfairLock()
    private(set) var sampleRate: Double = 48000.0
    private(set) var currentDeviceID: AudioDeviceID = kAudioObjectUnknown

    var onPullAudio: ((UnsafeMutablePointer<Float>, Int, Double) -> Void)?

    deinit { stop() }

    func start(deviceID: AudioDeviceID) throws {
        stop()

        var desc = AudioComponentDescription(
            componentType: kAudioUnitType_Output,
            componentSubType: kAudioUnitSubType_HALOutput,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0,
            componentFlagsMask: 0
        )
        guard let comp = AudioComponentFindNext(nil, &desc) else {
            throw NSError(domain: "FastSpot.LocalOut", code: -1, userInfo: [NSLocalizedDescriptionKey: "HALOutput AudioComponent not found"])
        }
        var unit: AudioComponentInstance?
        var status = AudioComponentInstanceNew(comp, &unit)
        guard status == noErr, let au = unit else {
            throw NSError(domain: "FastSpot.LocalOut", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "AudioComponentInstanceNew failed (\(status))"])
        }

        var dev = deviceID
        status = AudioUnitSetProperty(au, kAudioOutputUnitProperty_CurrentDevice, kAudioUnitScope_Global, 0, &dev, UInt32(MemoryLayout<AudioDeviceID>.size))
        guard status == noErr else {
            AudioComponentInstanceDispose(au)
            throw NSError(domain: "FastSpot.LocalOut", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "Set output device failed (\(status))"])
        }

        var srAddr = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyNominalSampleRate, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var sr: Float64 = 48000.0
        var srSize = UInt32(MemoryLayout<Float64>.size)
        _ = AudioObjectGetPropertyData(deviceID, &srAddr, 0, nil, &srSize, &sr)
        let effectiveSR = sr > 8000 ? sr : 48000.0

        var streamFmt = AudioStreamBasicDescription(
            mSampleRate: effectiveSR,
            mFormatID: kAudioFormatLinearPCM,
            mFormatFlags: kAudioFormatFlagIsFloat | kAudioFormatFlagIsPacked,
            mBytesPerPacket: 8,
            mFramesPerPacket: 1,
            mBytesPerFrame: 8,
            mChannelsPerFrame: 2,
            mBitsPerChannel: 32,
            mReserved: 0
        )
        status = AudioUnitSetProperty(au, kAudioUnitProperty_StreamFormat, kAudioUnitScope_Input, 0, &streamFmt, UInt32(MemoryLayout<AudioStreamBasicDescription>.size))
        guard status == noErr else {
            AudioComponentInstanceDispose(au)
            throw NSError(domain: "FastSpot.LocalOut", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "Set AUHAL stream format failed (\(status))"])
        }

        lock.lock()
        sampleRate = effectiveSR
        lock.unlock()

        var cb = AURenderCallbackStruct(
            inputProc: { inRefCon, _, _, _, inNumberFrames, ioData -> OSStatus in
                let me = Unmanaged<LocalAudioOutput>.fromOpaque(inRefCon).takeUnretainedValue()
                guard let ioData, ioData.pointee.mNumberBuffers > 0 else { return noErr }
                let firstBuf = UnsafeMutableRawPointer(ioData)
                    .advanced(by: kAudioBufferListBuffersOffset)
                    .assumingMemoryBound(to: AudioBuffer.self)
                    .pointee
                guard let ptr = firstBuf.mData?.assumingMemoryBound(to: Float.self) else { return noErr }
                let frames = Int(inNumberFrames)
                memset(ptr, 0, frames * 2 * MemoryLayout<Float>.size)
                me.onPullAudio?(ptr, frames, me.sampleRate)
                return noErr
            },
            inputProcRefCon: Unmanaged.passUnretained(self).toOpaque()
        )
        status = AudioUnitSetProperty(au, kAudioUnitProperty_SetRenderCallback, kAudioUnitScope_Input, 0, &cb, UInt32(MemoryLayout<AURenderCallbackStruct>.size))
        guard status == noErr else {
            AudioComponentInstanceDispose(au)
            throw NSError(domain: "FastSpot.LocalOut", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "Set AUHAL render callback failed (\(status))"])
        }

        status = AudioUnitInitialize(au)
        guard status == noErr else {
            AudioComponentInstanceDispose(au)
            throw NSError(domain: "FastSpot.LocalOut", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "AudioUnitInitialize failed (\(status))"])
        }
        status = AudioOutputUnitStart(au)
        guard status == noErr else {
            AudioUnitUninitialize(au)
            AudioComponentInstanceDispose(au)
            throw NSError(domain: "FastSpot.LocalOut", code: Int(status), userInfo: [NSLocalizedDescriptionKey: "AudioOutputUnitStart failed (\(status))"])
        }

        lock.lock()
        audioUnit = au
        currentDeviceID = deviceID
        lock.unlock()
    }

    func stop() {
        lock.lock()
        let au = audioUnit
        audioUnit = nil
        currentDeviceID = kAudioObjectUnknown
        lock.unlock()

        if let au {
            AudioOutputUnitStop(au)
            AudioUnitUninitialize(au)
            AudioComponentInstanceDispose(au)
        }
    }
}
