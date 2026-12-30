import SwiftUI

struct MenuBarPopoverView: View {
    @ObservedObject var engine: AudioRouterEngine
    let onQuit: () -> Void

    private let accent = Color(red: 0.11, green: 0.81, blue: 0.44)

    var body: some View {
        VStack(alignment: .leading, spacing: 11) {
            headerSection
            Divider().opacity(0.6)
            homePodMasterSection
            appsMixerSection
            equalizerSection

            if engine.showSettings {
                Divider().opacity(0.6)
                settingsSection
            }

            if engine.showLogs {
                logsSection
            }

            Divider().opacity(0.6)
            footerSection
        }
        .padding(14)
        .frame(width: 376)
    }

    // MARK: - Header

    private var headerSection: some View {
        HStack(spacing: 9) {
            FastSpotBadgeView(active: true)

            VStack(alignment: .leading, spacing: 1) {
                Text("FastSpot")
                    .font(.system(size: 14, weight: .semibold))
                HStack(spacing: 5) {
                    Circle()
                        .fill(statusColor)
                        .frame(width: 6, height: 6)
                    Text(engine.status.label)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer()

            Button {
                engine.rescan()
            } label: {
                Image(systemName: "arrow.clockwise")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundStyle(.secondary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Refresh speakers and apps")

            Button {
                withAnimation(.easeInOut(duration: 0.16)) {
                    engine.showSettings.toggle()
                    if !engine.showSettings { engine.showLogs = false }
                }
            } label: {
                Image(systemName: "gearshape")
                    .font(.system(size: 12.5, weight: .medium))
                    .foregroundStyle(engine.showSettings ? accent : Color.secondary)
                    .frame(width: 24, height: 24)
                    .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help("Settings")
        }
    }

    // MARK: - HomePod / AirPlay 2 Master Card

    private var homePodMasterSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            if let speaker = engine.primaryAirPlaySpeaker {
                let isStreaming = (engine.airPlayConnectedName == speaker.name)
                HStack(spacing: 8) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 7, style: .continuous)
                            .fill(isStreaming ? accent.opacity(0.20) : Color.primary.opacity(0.07))
                            .frame(width: 28, height: 28)
                        Image(systemName: speaker.symbolName)
                            .font(.system(size: 13.5, weight: .medium))
                            .foregroundStyle(isStreaming ? accent : .secondary)
                    }

                    VStack(alignment: .leading, spacing: 1) {
                        HStack(spacing: 6) {
                            Text(speaker.name)
                                .font(.system(size: 12.5, weight: .semibold))
                            Text("AirPlay 2")
                                .font(.system(size: 9, weight: .semibold))
                                .foregroundStyle(isStreaming ? accent : .secondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(
                                    Capsule().fill(isStreaming ? accent.opacity(0.15) : Color.primary.opacity(0.07))
                                )
                        }
                        Text(isStreaming ? "Connected · independent volume" : "Select \"\(speaker.name)\" on any app below")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Spacer()

                    if isStreaming {
                        Image(systemName: "waveform")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(accent)
                    }
                }

                // HomePod master volume + stereo VU meter
                VStack(spacing: 4) {
                    HStack(spacing: 8) {
                        Button {
                            engine.isAirPlayMuted.toggle()
                        } label: {
                            Image(systemName: airPlayVolumeSymbol)
                                .font(.system(size: 11.5))
                                .foregroundStyle(engine.isAirPlayMuted ? .secondary : .primary)
                                .frame(width: 18)
                        }
                        .buttonStyle(.plain)

                        Slider(
                            value: Binding(
                                get: { Double(engine.isAirPlayMuted ? 0 : engine.airPlayVolume) },
                                set: { newVal in
                                    if engine.isAirPlayMuted && newVal > 0 { engine.isAirPlayMuted = false }
                                    engine.airPlayVolume = Float(newVal)
                                }
                            ),
                            in: 0...1
                        )
                        .controlSize(.small)
                        .tint(accent)

                        Text("\(Int(round((engine.isAirPlayMuted ? 0 : engine.airPlayVolume) * 100)))%")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .frame(width: 34, alignment: .trailing)
                    }

                    StereoVUMeterView(meter: engine.meter)
                }
            } else {
                HStack(spacing: 8) {
                    ProgressView().controlSize(.mini)
                    Text("Searching for HomePod & AirPlay 2 speakers…")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Spacer()
                }
                .padding(.vertical, 3)
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(0.045))
        )
    }

    // MARK: - Per-App Mixer (Independent Output + Independent Volume per App!)

    private var appsMixerSection: some View {
        VStack(alignment: .leading, spacing: 7) {
            HStack {
                Text("Apps")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)
                Spacer()
                Text("Per-app output & volume")
                    .font(.system(size: 9.5))
                    .foregroundStyle(.tertiary)
            }

            if engine.needsAudioPermissionHint {
                HStack(spacing: 8) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(.orange)
                    Text("Allow \"System Audio Recording\" for FastSpot in macOS Settings.")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.primary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer(minLength: 4)
                    Button("Open") {
                        engine.openAudioCaptureSettings()
                    }
                    .controlSize(.mini)
                }
                .padding(8)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.orange.opacity(0.14))
                )
            }

            if engine.apps.isEmpty {
                Text("Open Spotify, Chrome, or Safari — they will appear here automatically.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .padding(.vertical, 4)
            } else {
                ScrollView {
                    VStack(spacing: 6) {
                        ForEach(engine.apps) { app in
                            appMixerRow(app)
                        }
                    }
                }
                .frame(maxHeight: 204)
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(0.045))
        )
    }

    private func appMixerRow(_ app: AudioAppInfo) -> some View {
        let assignedTarget = engine.appRoutes[app.id]
        let isRouted = (assignedTarget != nil)
        let isAirPlay = assignedTarget?.isAirPlay ?? false
        let isMuted = engine.appMuted[app.id] ?? false
        let vol = engine.appVolumes[app.id] ?? 1.0

        return VStack(spacing: 5) {
            HStack(spacing: 8) {
                // App Icon
                Group {
                    if let icon = app.icon {
                        Image(nsImage: icon)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                    } else {
                        Image(systemName: "app.fill")
                            .font(.system(size: 15))
                            .foregroundStyle(.secondary)
                    }
                }
                .frame(width: 22, height: 22)

                // App Name + Live Playing Indicator
                HStack(spacing: 5) {
                    Text(app.name)
                        .font(.system(size: 12, weight: isRouted ? .semibold : .regular))
                        .lineLimit(1)
                    if app.isPlaying {
                        Circle()
                            .fill(accent)
                            .frame(width: 5, height: 5)
                    }
                }

                Spacer(minLength: 4)

                // Per-App Output Target Picker Pill
                Menu {
                    if !engine.airPlaySpeakers.isEmpty {
                        Section("AirPlay 2") {
                            ForEach(engine.airPlaySpeakers) { sp in
                                let target = OutputTarget.airPlay(sp)
                                Button {
                                    engine.setRoute(for: app, target: target)
                                } label: {
                                    HStack {
                                        Label(sp.name, systemImage: sp.symbolName)
                                        if assignedTarget == target {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                        }
                    }

                    if !engine.localDevices.isEmpty {
                        Section("Mac Speakers & Headphones") {
                            ForEach(engine.localDevices) { dev in
                                let target = OutputTarget.local(dev)
                                Button {
                                    engine.setRoute(for: app, target: target)
                                } label: {
                                    HStack {
                                        Label(dev.name, systemImage: dev.symbolName)
                                        if assignedTarget == target {
                                            Image(systemName: "checkmark")
                                        }
                                    }
                                }
                            }
                        }
                    }

                    Divider()

                    Button {
                        engine.setRoute(for: app, target: nil)
                    } label: {
                        HStack {
                            Text("System Default (Bypass)")
                            if assignedTarget == nil {
                                Image(systemName: "checkmark")
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: assignedTarget?.symbolName ?? "speaker.wave.2")
                            .font(.system(size: 9.5, weight: .semibold))
                        Text(assignedTarget?.shortName ?? "Mac Speakers")
                            .font(.system(size: 10.5, weight: isRouted ? .semibold : .regular))
                            .lineLimit(1)
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 8))
                            .opacity(0.75)
                    }
                    .foregroundStyle(isAirPlay ? accent : (isRouted ? Color.primary : Color.secondary))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3.5)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(
                                isAirPlay
                                    ? accent.opacity(0.16)
                                    : (isRouted ? Color.blue.opacity(0.16) : Color.primary.opacity(0.06))
                            )
                    )
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("Choose audio output for \(app.name)")
            }

            // Always-accessible Per-App Volume Slider + Mute (dragging auto-taps on Mac speakers if untouched!)
            HStack(spacing: 6) {
                Button {
                    engine.toggleAppMute(for: app)
                } label: {
                    Image(systemName: isMuted || vol <= 0.01 ? "speaker.slash.fill" : "speaker.wave.1.fill")
                        .font(.system(size: 10))
                        .foregroundStyle(isMuted ? .orange : (isRouted ? .primary : .secondary))
                        .frame(width: 16)
                }
                .buttonStyle(.plain)
                .help(isMuted ? "Unmute \(app.name)" : "Mute \(app.name)")

                Slider(
                    value: Binding(
                        get: { Double(isMuted ? 0 : vol) },
                        set: { engine.setAppVolume(for: app, volume: Float($0)) }
                    ),
                    in: 0...1.5
                )
                .controlSize(.mini)
                .tint(isAirPlay ? accent : Color.accentColor)

                Text("\(Int(round((isMuted ? 0 : vol) * 100)))%")
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(isRouted ? .primary : .secondary)
                    .frame(width: 34, alignment: .trailing)
            }
            .padding(.leading, 28)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 6)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(
                    isAirPlay
                        ? accent.opacity(0.07)
                        : (isRouted ? Color.primary.opacity(0.06) : Color.primary.opacity(0.02))
                )
        )
    }

    // MARK: - 10-Band Graphic Equalizer (with Output Scope Picker)

    private var equalizerSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("Equalizer")
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.secondary)

                // Scope menu: HomePod / Mac / All Outputs
                Menu {
                    ForEach(EQScope.allCases) { scope in
                        Button {
                            engine.eqScope = scope
                        } label: {
                            HStack {
                                Text(scope.rawValue)
                                if engine.eqScope == scope {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 3) {
                        Text(engine.eqScope.rawValue)
                            .font(.system(size: 10, weight: .medium))
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 7.5))
                    }
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2.5)
                    .background(
                        RoundedRectangle(cornerRadius: 5, style: .continuous)
                            .fill(Color.primary.opacity(0.06))
                    )
                }
                .menuStyle(.borderlessButton)
                .fixedSize()
                .help("Choose which outputs use the equalizer")

                Spacer()

                Menu {
                    ForEach(EQPreset.selectablePresets) { preset in
                        Button {
                            engine.selectEQPreset(preset)
                        } label: {
                            HStack {
                                Text(preset.rawValue)
                                if engine.eqPreset == preset {
                                    Image(systemName: "checkmark")
                                }
                            }
                        }
                    }
                } label: {
                    HStack(spacing: 3) {
                        Text(engine.eqPreset.rawValue)
                            .font(.system(size: 10.5, weight: .medium))
                        Image(systemName: "chevron.up.chevron.down")
                            .font(.system(size: 8.5))
                    }
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(Color.primary.opacity(0.08))
                    )
                }
                .menuStyle(.borderlessButton)
                .fixedSize()

                if engine.eqGains.contains(where: { abs($0) > 0.05 }) {
                    Button {
                        engine.resetEQ()
                    } label: {
                        Image(systemName: "arrow.uturn.backward")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Reset to 0 dB")
                }

                Toggle("", isOn: $engine.eqEnabled)
                    .labelsHidden()
                    .toggleStyle(.switch)
                    .controlSize(.mini)
                    .tint(accent)
            }

            Equalizer10BandView(
                gains: engine.eqGains,
                enabled: engine.eqEnabled,
                draggingIndex: $engine.draggingBandIndex,
                onChangeBand: { idx, val in
                    engine.setEQBand(idx, gainDB: val)
                }
            )
            .opacity(engine.eqEnabled ? 1.0 : 0.42)
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(0.045))
        )
    }

    // MARK: - Settings & Logs

    private var settingsSection: some View {
        VStack(alignment: .leading, spacing: 9) {
            HStack {
                Text("AirPlay 2 Buffer")
                    .font(.system(size: 11.5))
                Spacer()
                Picker("", selection: $engine.airPlayLatency) {
                    Text("0.5 s").tag(0.50)
                    Text("0.8 s").tag(0.80)
                    Text("1.2 s").tag(1.20)
                }
                .labelsHidden()
                .pickerStyle(.segmented)
                .frame(width: 156)
            }

            Toggle("Launch at login", isOn: $engine.launchAtLogin)
                .font(.system(size: 11.5))
                .toggleStyle(.switch)
                .controlSize(.mini)

            HStack {
                Button {
                    withAnimation(.easeInOut(duration: 0.15)) {
                        engine.showLogs.toggle()
                    }
                } label: {
                    Text(engine.showLogs ? "Hide Logs" : "Show Logs")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)

                Spacer()

                Button("macOS Audio Settings") {
                    engine.openAudioCaptureSettings()
                }
                .buttonStyle(.plain)
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            }
        }
    }

    private var logsSection: some View {
        VStack(alignment: .leading, spacing: 5) {
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 2) {
                    ForEach(Array(engine.logs.suffix(40).enumerated()), id: \.offset) { _, line in
                        Text(line)
                            .font(.system(size: 9.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .textSelection(.enabled)
                    }
                }
                .frame(maxWidth: .infinity, alignment: .leading)
            }
            .frame(height: 96)
            .padding(6)
            .background(
                RoundedRectangle(cornerRadius: 6, style: .continuous)
                    .fill(Color.black.opacity(0.10))
            )

            Button("Copy Logs") {
                NSPasteboard.general.clearContents()
                NSPasteboard.general.setString(engine.logs.joined(separator: "\n"), forType: .string)
            }
            .controlSize(.mini)
        }
    }

    // MARK: - Footer

    private var footerSection: some View {
        HStack {
            Text("Double-click any EQ band to reset to 0 dB")
                .font(.system(size: 10))
                .foregroundStyle(.tertiary)
            Spacer()
            Button("Quit") {
                onQuit()
            }
            .buttonStyle(.plain)
            .font(.system(size: 11.5, weight: .medium))
            .foregroundStyle(.secondary)
        }
    }

    // MARK: - Helpers

    private var statusColor: Color {
        switch engine.status {
        case .idle: return .blue
        case .connecting: return .yellow
        case .active: return accent
        case .error: return .red
        }
    }

    private var airPlayVolumeSymbol: String {
        if engine.isAirPlayMuted || engine.airPlayVolume <= 0.01 { return "speaker.slash.fill" }
        if engine.airPlayVolume < 0.35 { return "speaker.wave.1.fill" }
        if engine.airPlayVolume < 0.72 { return "speaker.wave.2.fill" }
        return "speaker.wave.3.fill"
    }
}

// MARK: - Interactive 10-Band Visual Equalizer with Smooth Curve

struct Equalizer10BandView: View {
    let gains: [Double]
    let enabled: Bool
    @Binding var draggingIndex: Int?
    let onChangeBand: (Int, Double) -> Void

    private let trackHeight: CGFloat = 86
    private let accent = Color(red: 0.11, green: 0.82, blue: 0.45)

    var body: some View {
        VStack(spacing: 4) {
            HStack {
                Text("+12")
                    .font(.system(size: 8.5, design: .monospaced))
                    .foregroundStyle(.tertiary)
                Spacer()
                if let idx = draggingIndex, idx < gains.count {
                    let v = gains[idx]
                    Text("\(Equalizer10Band.bandLabels[idx]) Hz · \(v >= 0 ? "+" : "")\(String(format: "%.1f", v)) dB")
                        .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                        .foregroundStyle(accent)
                } else {
                    Text("0 dB")
                        .font(.system(size: 8.5, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }
                Spacer()
                Text("-12")
                    .font(.system(size: 8.5, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 4)

            GeometryReader { geo in
                let w = geo.size.width
                let h = trackHeight
                let midY = h / 2.0
                let step = w / CGFloat(Equalizer10Band.bandCount)

                ZStack(alignment: .topLeading) {
                    Path { p in
                        p.move(to: CGPoint(x: 4, y: h * 0.25))
                        p.addLine(to: CGPoint(x: w - 4, y: h * 0.25))
                        p.move(to: CGPoint(x: 4, y: h * 0.75))
                        p.addLine(to: CGPoint(x: w - 4, y: h * 0.75))
                    }
                    .stroke(Color.primary.opacity(0.06), style: StrokeStyle(lineWidth: 0.75, dash: [2, 3]))

                    Path { p in
                        p.move(to: CGPoint(x: 4, y: midY))
                        p.addLine(to: CGPoint(x: w - 4, y: midY))
                    }
                    .stroke(Color.primary.opacity(0.16), lineWidth: 1)

                    let points: [CGPoint] = (0..<Equalizer10Band.bandCount).map { i in
                        let x = step * (CGFloat(i) + 0.5)
                        let g = i < gains.count ? gains[i] : 0
                        let y = yForGain(g, height: h)
                        return CGPoint(x: x, y: y)
                    }

                    smoothCurveFillPath(points: points, midY: midY)
                        .fill(
                            LinearGradient(
                                colors: [accent.opacity(0.24), accent.opacity(0.04)],
                                startPoint: .top,
                                endPoint: .bottom
                            )
                        )

                    smoothCurvePath(points: points)
                        .stroke(accent.opacity(0.82), style: StrokeStyle(lineWidth: 1.75, lineCap: .round, lineJoin: .round))

                    HStack(spacing: 0) {
                        ForEach(0..<Equalizer10Band.bandCount, id: \.self) { i in
                            let g = i < gains.count ? gains[i] : 0
                            let y = yForGain(g, height: h)
                            let isDragging = (draggingIndex == i)

                            ZStack {
                                Capsule()
                                    .fill(Color.primary.opacity(0.10))
                                    .frame(width: 2.5, height: h - 10)

                                let segHeight = abs(y - midY)
                                Capsule()
                                    .fill(accent.opacity(isDragging ? 1.0 : 0.85))
                                    .frame(width: 3, height: max(2, segHeight))
                                    .position(x: step / 2, y: (y + midY) / 2)

                                Circle()
                                    .fill(Color.white)
                                    .overlay(
                                        Circle()
                                            .stroke(accent, lineWidth: isDragging ? 2.2 : 1.5)
                                    )
                                    .shadow(color: .black.opacity(0.28), radius: 2, y: 1)
                                    .frame(width: isDragging ? 12 : 10, height: isDragging ? 12 : 10)
                                    .position(x: step / 2, y: y)
                            }
                            .frame(width: step, height: h)
                            .contentShape(Rectangle())
                            .gesture(
                                DragGesture(minimumDistance: 0)
                                    .onChanged { value in
                                        draggingIndex = i
                                        let newGain = gainForY(value.location.y, height: h)
                                        onChangeBand(i, newGain)
                                    }
                                    .onEnded { _ in
                                        draggingIndex = nil
                                    }
                            )
                            .simultaneousGesture(
                                TapGesture(count: 2).onEnded {
                                    onChangeBand(i, 0.0)
                                }
                            )
                        }
                    }
                }
            }
            .frame(height: trackHeight)
            .padding(.horizontal, 4)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .fill(Color.black.opacity(0.10))
            )

            HStack(spacing: 0) {
                ForEach(0..<Equalizer10Band.bandCount, id: \.self) { i in
                    Text(Equalizer10Band.bandLabels[i])
                        .font(.system(size: 8.5, weight: draggingIndex == i ? .bold : .regular, design: .monospaced))
                        .foregroundStyle(draggingIndex == i ? accent : .secondary)
                        .frame(maxWidth: .infinity)
                }
            }
            .padding(.horizontal, 4)
        }
    }

    private func yForGain(_ gain: Double, height: CGFloat) -> CGFloat {
        let pad: CGFloat = 7
        let usable = height - pad * 2
        let norm = (12.0 - max(-12.0, min(12.0, gain))) / 24.0
        return pad + CGFloat(norm) * usable
    }

    private func gainForY(_ y: CGFloat, height: CGFloat) -> Double {
        let pad: CGFloat = 7
        let usable = height - pad * 2
        let clampedY = max(pad, min(height - pad, y))
        let norm = Double((clampedY - pad) / usable)
        return 12.0 - norm * 24.0
    }

    private func smoothCurvePath(points: [CGPoint]) -> Path {
        var path = Path()
        guard points.count >= 2 else { return path }
        path.move(to: points[0])
        for i in 1..<points.count {
            let p0 = points[i - 1]
            let p1 = points[i]
            let midX = (p0.x + p1.x) / 2.0
            path.addCurve(
                to: p1,
                control1: CGPoint(x: midX, y: p0.y),
                control2: CGPoint(x: midX, y: p1.y)
            )
        }
        return path
    }

    private func smoothCurveFillPath(points: [CGPoint], midY: CGFloat) -> Path {
        var path = smoothCurvePath(points: points)
        guard let first = points.first, let last = points.last else { return path }
        path.addLine(to: CGPoint(x: last.x, y: midY))
        path.addLine(to: CGPoint(x: first.x, y: midY))
        path.closeSubpath()
        return path
    }
}

// MARK: - Live Stereo VU Meter

struct StereoVUMeterView: View {
    @ObservedObject var meter: AudioMeterModel

    var body: some View {
        VStack(spacing: 2.5) {
            meterRow(level: meter.airPlayLeft)
            meterRow(level: meter.airPlayRight)
        }
        .padding(.leading, 26)
        .padding(.trailing, 42)
    }

    private func meterRow(level: Float) -> some View {
        GeometryReader { geo in
            let frac = CGFloat(max(0.0, min(1.0, level)))
            ZStack(alignment: .leading) {
                Capsule()
                    .fill(Color.primary.opacity(0.08))
                Capsule()
                    .fill(
                        LinearGradient(
                            colors: [
                                Color(red: 0.10, green: 0.80, blue: 0.44),
                                Color(red: 0.35, green: 0.88, blue: 0.45),
                                Color.yellow,
                                Color.orange
                            ],
                            startPoint: .leading,
                            endPoint: .trailing
                        )
                    )
                    .frame(width: max(0, geo.size.width * frac))
                    .animation(.linear(duration: 0.065), value: frac)
            }
        }
        .frame(height: 3)
    }
}
