import SwiftUI
import AppKit
import CoreAudio
import MARCCore

public struct MenuBarPopoverView: View {
    @ObservedObject var state: AppState
    @State private var selectedTab: PopoverTab = .volumes
    @State private var recordingAction: ShortcutActionID?
    @State private var keyMonitor: Any?
    @Namespace private var tabMagnetNamespace
    @Namespace private var modeMagnetNamespace

    enum PopoverTab: String, CaseIterable {
        case volumes = "Volumes"
        case spatial = "Spatial"
        case shortcuts = "Shortcuts"
    }

    public init(state: AppState) {
        self.state = state
    }

    public var body: some View {
        VStack(spacing: 12) {
            headerBar

            switch selectedTab {
            case .volumes:
                volumesSection
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            case .spatial:
                spatialSection
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
            case .shortcuts:
                LegacyVerticalScrollView {
                    shortcutsSection
                        .padding(.trailing, 4)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .padding(14)
        .frame(width: state.popoverSize.width, height: state.popoverSize.height, alignment: .top)
        .onDisappear {
            stopRecording()
        }
    }

    // MARK: - Header

    private let topControlHeight: CGFloat = 28

    private var headerBar: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                HardwareRedPowerButton(
                    isOn: state.isPowerOn,
                    width: 36,
                    height: topControlHeight,
                    onPressDown: {
                        state.performPowerHaptic()
                    },
                    onToggle: {
                        withAnimation(.easeInOut(duration: 0.16)) {
                            state.togglePower()
                        }
                    }
                )

                Spacer(minLength: 4)

                if !state.discoverySummary.isEmpty {
                    Text(state.discoverySummary)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.85)
                        .frame(height: topControlHeight, alignment: .center)
                }

                Spacer(minLength: 4)

                Text("MARC")
                    .font(.custom("Montserrat-BoldItalic", size: 21))
                    .padding(.vertical, 3)
                    .padding(.horizontal, 6)
                    .fixedSize()
                    .frame(height: topControlHeight, alignment: .center)
            }

            MagneticSwitchSlider(
                options: PopoverTab.allCases,
                selection: $selectedTab,
                title: \.rawValue,
                namespace: tabMagnetNamespace,
                height: 30,
                fontSize: 11.5,
                showMagnetDots: false
            )
        }
    }

    // MARK: - Volumes Tab

    private var volumesSection: some View {
        let faderHeight = state.faderHeight
        let boxControlHeight: CGFloat = 26
        let leftBoxWidth = max(128, min(144, round(state.popoverSize.width * 0.305)))
        let isLocked = !state.balanceMode.allowsIndividualControl

        return VStack(spacing: 10) {
            HStack(alignment: .bottom, spacing: 10) {
                // Bounded Box 1 (Left): Detect Audio Outputs (top) + Combined Volume vertical fader
                VStack(spacing: 10) {
                    brightGreenActionButton(
                        title: state.isDetecting ? "Detecting…" : "Detect Audio Outputs",
                        systemImage: "waveform.badge.magnifyingglass",
                        isBusy: state.isDetecting,
                        isDisabled: state.isDetecting,
                        height: boxControlHeight,
                        fontSize: 10.5
                    ) {
                        state.detectAudioOutputs()
                    }

                    VerticalMixerFader(
                        title: "Combined Volume",
                        subtitle: "Multi-Output",
                        icon: "speaker.wave.3.fill",
                        useMARCLogo: true,
                        value: state.combinedVolume,
                        isMuted: state.combinedMuted,
                        isAvailable: state.endpoints.contains(where: { $0.isControllable }),
                        isLocked: false,
                        trackHeight: faderHeight,
                        accentColor: .accentColor,
                        onChange: { val, editing in
                            state.setCombinedSlider(val, isEditing: editing)
                        },
                        onToggleMute: {
                            state.toggleCombinedMute()
                        }
                    )
                }
                .padding(.vertical, 10)
                .padding(.horizontal, 8)
                .frame(width: leftBoxWidth)
                .frame(maxHeight: .infinity)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.primary.opacity(0.045))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.75)
                )

                // Bounded Box 2 (Right): Magnetic Audio Modes + Side-by-Side Vertical Faders
                VStack(spacing: 10) {
                    MagneticSwitchSlider(
                        options: BalanceMode.allCases,
                        selection: Binding(
                            get: { state.balanceMode },
                            set: { state.setBalanceMode($0) }
                        ),
                        title: \.label,
                        namespace: modeMagnetNamespace,
                        height: boxControlHeight,
                        fontSize: 10.0,
                        dotSize: 3.5,
                        hSpacing: 3.0,
                        trackSpacing: 2,
                        innerPadding: 2.5,
                        showMagnetDots: true,
                        uniformFontSize: true
                    )

                    if state.endpoints.isEmpty {
                        Spacer()
                        Text("No permitted audio outputs detected.")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                            .multilineTextAlignment(.center)
                            .padding(.horizontal, 8)
                        Spacer()
                    } else if state.endpoints.count > 3 {
                        ScrollView(.horizontal, showsIndicators: true) {
                            endpointList(isLocked: isLocked, trackHeight: faderHeight)
                        }
                    } else {
                        endpointList(isLocked: isLocked, trackHeight: faderHeight)
                    }
                }
                .padding(10)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .fill(Color.primary.opacity(0.045))
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 12, style: .continuous)
                        .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.75)
                )
            }
            .fixedSize(horizontal: false, vertical: true)

            if !state.excludedEndpoints.isEmpty {
                VStack(alignment: .leading, spacing: 6) {
                    Button {
                        withAnimation(.easeInOut(duration: 0.15)) {
                            state.showHiddenDevices.toggle()
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: state.showHiddenDevices ? "chevron.down" : "chevron.right")
                                .font(.system(size: 9.5, weight: .semibold))
                            Text("Excluded Headphones / Hidden (\(state.excludedEndpoints.count))")
                                .font(.system(size: 10.5, weight: .medium))
                            Spacer()
                        }
                        .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)

                    if state.showHiddenDevices {
                        ForEach(state.excludedEndpoints) { ex in
                            HStack(spacing: 8) {
                                Image(systemName: "headphones")
                                    .font(.system(size: 11))
                                    .foregroundStyle(.secondary)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(ex.name)
                                        .font(.system(size: 11, weight: .medium))
                                        .lineLimit(1)
                                    Text(ex.exclusionReason ?? "Excluded")
                                        .font(.system(size: 9.5))
                                        .foregroundStyle(.secondary)
                                }
                                Spacer()
                                Button("Include") {
                                    state.toggleEndpointOverride(id: ex.id, include: true)
                                }
                                .controlSize(.mini)
                                .buttonStyle(.bordered)
                            }
                            .padding(.horizontal, 8)
                            .padding(.vertical, 5)
                            .background(RoundedRectangle(cornerRadius: 8).fill(Color.primary.opacity(0.04)))
                        }
                    }
                }
                .padding(.horizontal, 4)
            }

            if !state.isMultiOutputActive && state.endpoints.count >= 2 {
                HStack(spacing: 8) {
                    Image(systemName: "speaker.wave.2.bubble.left.fill")
                        .foregroundStyle(Color.accentColor)
                    Text("Multi-Output is not active. Route to all \(state.endpoints.count) speakers?")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Button("Route") {
                        state.routeToMultiOutput()
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                }
                .padding(8)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.accentColor.opacity(0.10))
                )
            }

            if state.magicKeysEnabled && !state.mediaKeyTapActive {
                HStack(spacing: 8) {
                    Image(systemName: "keyboard.badge.ellipsis")
                        .foregroundStyle(.orange)
                    VStack(alignment: .leading, spacing: 2) {
                        Text("Accessibility trust needed for F10/F11/F12.")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.85)
                        Text("(If MARC is listed, remove it with – and re-add.)")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.82)
                    }
                    Spacer()
                    Button("Settings") {
                        state.openAccessibilitySettings()
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                }
                .padding(8)
                .background(
                    RoundedRectangle(cornerRadius: 10, style: .continuous)
                        .fill(Color.orange.opacity(0.10))
                )
            }
        }
    }

    private func endpointList(isLocked: Bool, trackHeight: CGFloat) -> some View {
        HStack(alignment: .top, spacing: 8) {
            ForEach(Array(state.endpoints.enumerated()), id: \.element.id) { index, ep in
                if index > 0 {
                    Divider()
                        .opacity(0.35)
                        .padding(.vertical, 8)
                }
                VerticalMixerFader(
                    title: ep.name,
                    subtitle: ep.subtitle,
                    icon: ep.role.defaultSymbol,
                    value: ep.volume,
                    isMuted: ep.isMuted,
                    isAvailable: ep.isControllable,
                    isLocked: isLocked,
                    trackHeight: trackHeight,
                    accentColor: accentColor(for: ep.role),
                    onChange: { val, editing in
                        state.setEndpointSlider(id: ep.id, value: val, isEditing: editing)
                    },
                    onToggleMute: {
                        state.toggleEndpointMute(id: ep.id)
                    }
                )
                .frame(maxWidth: .infinity)
            }
        }
    }

    private func brightGreenActionButton(
        title: String,
        systemImage: String,
        isBusy: Bool,
        isDisabled: Bool,
        height: CGFloat? = nil,
        fontSize: CGFloat = 11.5,
        action: @escaping () -> Void
    ) -> some View {
        let ledGreen = Color(red: 0.14, green: 0.96, blue: 0.38)
        return Button(action: action) {
            HStack(spacing: 4) {
                if isBusy {
                    ProgressView()
                        .controlSize(.small)
                } else {
                    Image(systemName: systemImage)
                        .font(.system(size: fontSize, weight: .semibold))
                }
                Text(title)
                    .font(.system(size: fontSize, weight: .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)
            }
            .foregroundStyle(Color.black.opacity(0.90))
            .padding(.horizontal, 6)
            .frame(maxWidth: .infinity)
            .padding(.vertical, height == nil ? 7 : 0)
            .frame(height: height)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(ledGreen.opacity(isDisabled ? 0.55 : 0.94))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.28), lineWidth: 0.75)
            )
            .shadow(color: ledGreen.opacity(isDisabled ? 0.12 : 0.32), radius: 5, y: 1)
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
    }

    private func accentColor(for role: EndpointRole) -> Color {
        switch role {
        case .nearFieldCenter: return .blue
        case .displayStereo: return .indigo
        case .externalFullRange: return .teal
        case .bluetoothSpeaker: return .cyan
        }
    }

    // MARK: - Spatial Tab

    private var spatialSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            // Mode Picker: Automatic (Acoustic) vs Manual (+ Grid) — fixed left-right height so switching modes never resizes
            HStack(alignment: .top, spacing: 10) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Stereo Arrangement")
                        .font(.system(size: 12, weight: .semibold))
                        .lineLimit(1)

                    if state.spatialMode == .automatic {
                        HStack(spacing: 5) {
                            Image(systemName: "mic.fill")
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                            Text(state.availableMicLabel)
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                        }

                        if !state.acousticStatusMessage.isEmpty {
                            Text(state.acousticStatusMessage)
                                .font(.system(size: 9.5))
                                .foregroundStyle(.secondary)
                                .lineLimit(2)
                                .fixedSize(horizontal: false, vertical: true)
                        }
                    } else {
                        Text("Click any slot in the + layout to place an audio source relative to you.")
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                    }

                    Spacer(minLength: 0)
                }
                .frame(maxWidth: .infinity, alignment: .topLeading)
                .frame(height: 56, alignment: .topLeading)

                VStack(spacing: 6) {
                    MagneticSwitchSlider(
                        options: SpatialArrangementMode.allCases,
                        selection: Binding(
                            get: { state.spatialMode },
                            set: { state.setSpatialMode($0) }
                        ),
                        title: \.label,
                        height: 24,
                        fontSize: 11.0,
                        trackSpacing: 2,
                        innerPadding: 2.5,
                        showMagnetDots: false,
                        uniformFontSize: true
                    )
                    .frame(width: 170)

                    brightGreenActionButton(
                        title: state.isAcousticScanning ? "Scanning…" : "Run microphone test",
                        systemImage: "waveform.and.mic",
                        isBusy: state.isAcousticScanning,
                        isDisabled: state.isAcousticScanning || state.endpoints.isEmpty || state.spatialMode != .automatic,
                        height: 26,
                        fontSize: 10.5
                    ) {
                        state.runAcousticSpatialScan()
                    }
                    .frame(width: 170)
                    .opacity(state.spatialMode == .automatic ? 1.0 : 0.45)
                }
            }
            .padding(8)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.045)))

            // + Symbol 5-Dropdown Spatial Grid
            VStack(spacing: 5) {
                // Top: Up
                HStack {
                    Spacer()
                    spatialPlusSlot(direction: .up)
                    Spacer()
                }

                // Middle: Left | Center | Right
                HStack(spacing: 8) {
                    spatialPlusSlot(direction: .left)
                    spatialPlusSlot(direction: .center)
                    spatialPlusSlot(direction: .right)
                }

                // Bottom: Down
                HStack {
                    Spacer()
                    spatialPlusSlot(direction: .down)
                    Spacer()
                }
            }
            .padding(8)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.primary.opacity(0.04))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.75)
            )

            // Compact Distance Row per Speaker
            if !state.endpoints.isEmpty {
                VStack(spacing: 5) {
                    ForEach(state.endpoints) { ep in
                        let placement = state.spatialPlacements[ep.id] ?? .default
                        HStack(spacing: 8) {
                            Image(systemName: ep.role.defaultSymbol)
                                .font(.system(size: 11, weight: .semibold))
                                .foregroundStyle(accentColor(for: ep.role))
                                .frame(width: 14)

                            Text(shortLabel(ep.name))
                                .font(.system(size: 11, weight: .medium))
                                .lineLimit(1)

                            Spacer()

                            MagneticSwitchSlider(
                                options: SpatialDistance.allCases,
                                selection: Binding(
                                    get: { placement.distance },
                                    set: { newDist in
                                        if state.spatialMode != .manual { state.setSpatialMode(.manual) }
                                        state.setSpatialDistance(endpointID: ep.id, distance: newDist)
                                    }
                                ),
                                title: \.label,
                                height: 22,
                                fontSize: 10.5,
                                trackSpacing: 2,
                                innerPadding: 2.5,
                                showMagnetDots: false,
                                uniformFontSize: true
                            )
                            .frame(width: 165)
                        }
                    }
                }
                .padding(8)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.045)))
            }

            // Built-in Virtual Audio HAL + Real-time DSP Router control bar
            HStack(spacing: 8) {
                Image(systemName: state.spatialDSPActive ? "waveform.circle.fill" : "waveform.circle")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(state.spatialDSPActive ? Color(red: 0.14, green: 0.96, blue: 0.38) : .secondary)

                VStack(alignment: .leading, spacing: 1) {
                    Text("Spatial Audio DSP Engine")
                        .font(.system(size: 11, weight: .semibold))
                        .lineLimit(1)
                    Text(spatialDSPStatusText)
                        .font(.system(size: 9.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer()

                if state.spatialDriverInstalled {
                    if state.spatialDriverUpdateAvailable {
                        Button(state.isInstallingDriver ? "Updating…" : "Update Driver") {
                            state.installSpatialDriver()
                        }
                        .controlSize(.small)
                        .buttonStyle(.borderedProminent)
                        .disabled(state.isInstallingDriver)
                    }
                    Toggle("", isOn: Binding(
                        get: { state.spatialDSPEnabled },
                        set: { state.setSpatialDSPEnabled($0) }
                    ))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .controlSize(.small)
                } else {
                    Button(state.isInstallingDriver ? "Installing…" : "Install Driver") {
                        state.installSpatialDriver()
                    }
                    .controlSize(.small)
                    .buttonStyle(.borderedProminent)
                    .disabled(state.isInstallingDriver)
                }
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 6)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.045)))
        }
    }

    private var spatialDSPStatusText: String {
        if !state.spatialDriverInstalled {
            return state.driverStatusMessage.isEmpty
                ? "Install MARCAudio.driver for L/R split & BT delay sync"
                : state.driverStatusMessage
        }
        if state.spatialDriverUpdateAvailable {
            return "Driver update ready (turns off mic indicator when idle)"
        }
        if !state.spatialDSPEnabled {
            return "Direct Multi-Output (DSP bypassed)"
        }
        if !state.spatialDSPNeedsRouting {
            return "Direct Multi-Output (no DSP needed • mic off)"
        }
        if state.spatialDSPStandby {
            return "Standby (idle • mic indicator off)"
        }
        if state.spatialDSPActive {
            let hasBT = state.endpoints.contains(where: { $0.role == .bluetoothSpeaker })
            let hasSide = state.endpoints.contains {
                let dir = state.spatialPlacements[$0.id]?.direction ?? .center
                return dir == .left || dir == .right
            }
            if hasSide && hasBT { return "Active • L/R split & BT sync" }
            if hasSide { return "Active • L/R channel split" }
            if hasBT { return "Active • BT delay sync" }
            return "Active • \(state.endpoints.count) outputs synced"
        }
        return "Installed • waiting for audio routing"
    }

    private func spatialPlusSlot(direction: SpatialDirection) -> some View {
        let assigned = state.endpoints.filter {
            (state.spatialPlacements[$0.id]?.direction ?? .center) == direction
        }
        let hasAssigned = !assigned.isEmpty
        let slotColor: Color = assigned.first.map { accentColor(for: $0.role) } ?? Color.primary
        let boxText = hasAssigned
            ? assigned.map { shortLabel($0.name) }.joined(separator: ", ")
            : "None"
        let boxWidth = max(106, floor((state.popoverSize.width - 74) / 3))

        return Button {
            showSpatialMenu(for: direction, assigned: assigned)
        } label: {
            HStack(spacing: 5) {
                Text(direction.label)
                    .font(.system(size: 11.5, weight: .medium))
                    .foregroundStyle(.primary)
                    .lineLimit(1)

                Spacer(minLength: 4)

                Text(boxText)
                    .font(.system(size: 10.5, weight: hasAssigned ? .semibold : .regular))
                    .foregroundStyle(hasAssigned ? .primary : .secondary)
                    .lineLimit(1)
                    .minimumScaleFactor(0.75)

                Image(systemName: "chevron.up.chevron.down")
                    .font(.system(size: 8, weight: .bold))
                    .foregroundStyle(.secondary)
                    .frame(width: 18, height: 18)
                    .background(Circle().fill(Color.primary.opacity(0.12)))
            }
            .padding(.horizontal, 8)
            .frame(width: boxWidth, height: 32)
            .background(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .fill(hasAssigned ? slotColor.opacity(0.16) : Color.primary.opacity(0.065))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 9, style: .continuous)
                    .strokeBorder(hasAssigned ? slotColor.opacity(0.60) : Color.primary.opacity(0.14), lineWidth: 0.85)
            )
            .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
        }
        .buttonStyle(.plain)
    }

    private func showSpatialMenu(for direction: SpatialDirection, assigned: [AudioEndpoint]) {
        let menu = NSMenu(title: direction.label)

        if direction != .center && !assigned.isEmpty {
            let noneItem = NSMenuItem(title: "None", action: nil, keyEquivalent: "")
            noneItem.representedObject = SpatialMenuAction(handler: { [weak state] in
                guard let state else { return }
                if state.spatialMode != .manual { state.setSpatialMode(.manual) }
                for ep in assigned {
                    state.setSpatialDirection(endpointID: ep.id, direction: .center)
                }
            })
            noneItem.target = SpatialMenuTarget.shared
            noneItem.action = #selector(SpatialMenuTarget.invoke(_:))
            menu.addItem(noneItem)
            menu.addItem(.separator())
        }

        if state.endpoints.isEmpty {
            let emptyItem = NSMenuItem(title: "No audio sources detected", action: nil, keyEquivalent: "")
            emptyItem.isEnabled = false
            menu.addItem(emptyItem)
        } else {
            for ep in state.endpoints {
                let currentDir = state.spatialPlacements[ep.id]?.direction ?? .center
                let item = NSMenuItem(title: ep.name, action: #selector(SpatialMenuTarget.invoke(_:)), keyEquivalent: "")
                item.target = SpatialMenuTarget.shared
                item.state = (currentDir == direction) ? .on : .off
                item.representedObject = SpatialMenuAction(handler: { [weak state] in
                    guard let state else { return }
                    if state.spatialMode != .manual { state.setSpatialMode(.manual) }
                    state.setSpatialDirection(endpointID: ep.id, direction: direction)
                })
                menu.addItem(item)
            }
        }

        if let window = NSApp.keyWindow ?? NSApp.windows.first(where: { $0.isVisible }),
           let contentView = window.contentView {
            let winPt = window.convertPoint(fromScreen: NSEvent.mouseLocation)
            let viewPt = contentView.convert(winPt, from: nil)
            menu.popUp(positioning: nil, at: viewPt, in: contentView)
        } else {
            menu.popUp(positioning: nil, at: NSEvent.mouseLocation, in: nil)
        }
    }

    private func shortLabel(_ name: String) -> String {
        if name.localizedCaseInsensitiveContains("Mac mini") { return "Mac mini" }
        if name.localizedCaseInsensitiveContains("BenQ") { return "BenQ" }
        return String(name.prefix(12))
    }

    // MARK: - Shortcuts Tab

    private var shortcutsSection: some View {
        VStack(alignment: .leading, spacing: 8) {
            // Top Left-Right Bounding Row: Magic Keyboard Keys (Left) | Preferences (Right)
            HStack(alignment: .top, spacing: 8) {
                // Top-Left: Magic Keyboard Keys (F10 / F11 / F12)
                VStack(alignment: .leading, spacing: 6) {
                    HStack(spacing: 6) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Magic Keyboard")
                                .font(.system(size: 11.5, weight: .semibold))
                                .lineLimit(1)
                            Text("F10 / F11 / F12")
                                .font(.system(size: 9.5))
                                .foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 4)
                        Toggle("", isOn: Binding(
                            get: { state.magicKeysEnabled },
                            set: { state.setMagicKeysEnabled($0) }
                        ))
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .controlSize(.small)
                    }

                    if state.magicKeysEnabled {
                        Toggle(isOn: Binding(
                            get: { state.magicKeysOnlyForMultiOutput },
                            set: { state.setMagicKeysOnlyForMultiOutput($0) }
                        )) {
                            Text("Only if output lacks volume")
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.85)
                        }
                        .toggleStyle(.checkbox)
                        .controlSize(.small)

                        if !state.mediaKeyTapActive {
                            VStack(alignment: .leading, spacing: 4) {
                                Text(state.accessibilityGranted
                                     ? "Check Input Monitoring & Accessibility."
                                     : "Remove old MARC (–) & re-add if listed.")
                                    .font(.system(size: 9.5))
                                    .foregroundStyle(.orange)
                                    .lineLimit(1)
                                    .minimumScaleFactor(0.85)
                                HStack(spacing: 5) {
                                    Button("Request") {
                                        state.requestAccessibilityPrompt()
                                    }
                                    .controlSize(.mini)
                                    .buttonStyle(.borderedProminent)
                                    Button("Settings") {
                                        state.openAccessibilitySettings()
                                    }
                                    .controlSize(.mini)
                                    .buttonStyle(.bordered)
                                }
                            }
                        } else {
                            Label("Active", systemImage: "checkmark.circle.fill")
                                .font(.system(size: 10, weight: .medium))
                                .foregroundStyle(.green)
                        }
                    }
                    Spacer(minLength: 0)
                }
                .padding(9)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.045)))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.75))

                // Top-Right: Show on-screen volume HUD + Launch MARC at login
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 6) {
                        Text("Show on-screen volume HUD")
                            .font(.system(size: 11, weight: .medium))
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        Toggle("", isOn: Binding(
                            get: { state.showHUD },
                            set: { state.setShowHUD($0) }
                        ))
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .controlSize(.small)
                    }

                    HStack(spacing: 6) {
                        Text("Launch MARC at login")
                            .font(.system(size: 11, weight: .medium))
                            .lineLimit(2)
                            .fixedSize(horizontal: false, vertical: true)
                        Spacer(minLength: 4)
                        Toggle("", isOn: Binding(
                            get: { state.launchAtLogin },
                            set: { state.toggleLaunchAtLogin($0) }
                        ))
                        .toggleStyle(.switch)
                        .labelsHidden()
                        .controlSize(.small)
                    }

                    Spacer(minLength: 0)
                }
                .padding(9)
                .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.045)))
                .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.75))
            }
            .fixedSize(horizontal: false, vertical: true)

            shortcutGroupCard(title: "Combined Volume", actions: [.combinedUp, .combinedDown, .combinedMute])
            shortcutGroupCard(title: "Mac Built-in Volume", actions: [.macUp, .macDown, .macMute])
            shortcutGroupCard(title: "Display Speaker Volume", actions: [.desktopUp, .desktopDown, .desktopMute])

            HStack {
                Spacer()
                Button("Reset Default Shortcuts") {
                    state.resetDefaultBindings()
                }
                .controlSize(.small)
                .buttonStyle(.bordered)
            }
        }
    }

    private func shortcutGroupCard(title: String, actions: [ShortcutActionID]) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.secondary)

            ForEach(actions) { action in
                HStack {
                    Text(action.title)
                        .font(.system(size: 11))
                    Spacer()

                    let isRecording = (recordingAction == action)
                    Button {
                        if isRecording {
                            stopRecording()
                        } else {
                            startRecording(for: action)
                        }
                    } label: {
                        Text(isRecording ? "Press keys…" : HotkeyManager.displayString(for: state.bindings[action]))
                            .font(.system(size: 10.5, weight: .semibold, design: .rounded))
                            .foregroundStyle(isRecording ? Color.white : Color.primary)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 2.5)
                            .background(
                                RoundedRectangle(cornerRadius: 6, style: .continuous)
                                    .fill(isRecording ? Color.accentColor : Color.primary.opacity(0.08))
                            )
                    }
                    .buttonStyle(.plain)

                    if state.bindings[action] != nil {
                        Button {
                            state.updateBinding(action, combo: nil)
                        } label: {
                            Image(systemName: "xmark.circle.fill")
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Clear shortcut")
                    }
                }
            }
        }
        .padding(8)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.primary.opacity(0.045)))
        .overlay(RoundedRectangle(cornerRadius: 10, style: .continuous).strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.75))
    }

    // MARK: - Inline Shortcut Recorder

    private func startRecording(for action: ShortcutActionID) {
        stopRecording()
        recordingAction = action
        keyMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            let flags = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            if event.keyCode == 53 && flags.isEmpty {
                stopRecording()
                return nil
            }
            let carbonMods = HotkeyManager.carbonModifiers(from: flags)
            guard carbonMods != 0 else {
                NSSound.beep()
                return nil
            }
            let combo = KeyCombo(keyCode: UInt32(event.keyCode), modifiers: carbonMods)
            state.updateBinding(action, combo: combo)
            stopRecording()
            return nil
        }
    }

    private func stopRecording() {
        if let mon = keyMonitor {
            NSEvent.removeMonitor(mon)
            keyMonitor = nil
        }
        recordingAction = nil
    }
}

private final class SpatialMenuAction: NSObject {
    let handler: @MainActor () -> Void
    init(handler: @escaping @MainActor () -> Void) {
        self.handler = handler
    }
}

@MainActor
private final class SpatialMenuTarget: NSObject {
    static let shared = SpatialMenuTarget()

    @objc func invoke(_ sender: NSMenuItem) {
        guard let act = sender.representedObject as? SpatialMenuAction else { return }
        act.handler()
    }
}

/// Machined rounded-rectangular convex red hardware power button combining a camcorder-style backlit dome LED, centered power glyph, and tactile click haptics.
private struct HardwareRedPowerButton: View {
    let isOn: Bool
    var width: CGFloat = 36
    var height: CGFloat = 28
    let onPressDown: () -> Void
    let onToggle: () -> Void

    @State private var isPressed = false
    @State private var isHovering = false

    var body: some View {
        let outerRadius: CGFloat = 7
        let innerWidth = max(width - 4, 20)
        let innerHeight = max(height - 4, 18)
        let innerRadius: CGFloat = 5.5

        ZStack {
            // Subtle machined dark bezel well
            RoundedRectangle(cornerRadius: outerRadius, style: .continuous)
                .fill(
                    LinearGradient(
                        colors: [Color.black.opacity(0.68), Color.black.opacity(0.32)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .frame(width: width, height: height)
                .overlay(
                    RoundedRectangle(cornerRadius: outerRadius, style: .continuous)
                        .strokeBorder(
                            LinearGradient(
                                colors: [Color.black.opacity(0.55), Color.white.opacity(0.10)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 0.75
                        )
                )

            // Raised convex backlit red hardware dome
            RoundedRectangle(cornerRadius: innerRadius, style: .continuous)
                .fill(
                    RadialGradient(
                        colors: domeColors,
                        center: isPressed ? UnitPoint(x: 0.50, y: 0.52) : UnitPoint(x: 0.34, y: 0.28),
                        startRadius: 0.5,
                        endRadius: max(innerWidth, innerHeight) * 0.72
                    )
                )
                .frame(width: innerWidth, height: innerHeight)
                .overlay(
                    // Convex top-left glass specular highlight
                    RoundedRectangle(cornerRadius: innerRadius, style: .continuous)
                        .fill(
                            RadialGradient(
                                colors: [Color.white.opacity(isPressed ? 0.08 : (isOn ? 0.30 : 0.18)), .clear],
                                center: UnitPoint(x: 0.30, y: 0.24),
                                startRadius: 0,
                                endRadius: max(innerWidth, innerHeight) * 0.52
                            )
                        )
                )
                .overlay(
                    // Beveled rim catching top-left light and casting bottom-right shadow
                    RoundedRectangle(cornerRadius: innerRadius, style: .continuous)
                        .strokeBorder(
                            LinearGradient(
                                colors: isPressed
                                    ? [Color.black.opacity(0.55), Color.white.opacity(0.14)]
                                    : [
                                        Color.white.opacity(isOn ? 0.42 : 0.24),
                                        Color.white.opacity(0.06),
                                        Color.black.opacity(0.65)
                                    ],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 0.9
                        )
                )
                // Red camcorder halo when ON; clean hardware drop shadow when OFF
                .shadow(color: isOn ? Color(red: 1.0, green: 0.18, blue: 0.08).opacity(isPressed ? 0.70 : 0.92) : .clear, radius: isPressed ? 3.5 : 5.5)
                .shadow(color: isOn ? Color(red: 1.0, green: 0.10, blue: 0.04).opacity(isPressed ? 0.35 : 0.50) : .clear, radius: 11)
                .shadow(color: .black.opacity(isPressed ? 0.25 : 0.68), radius: isPressed ? 0.6 : 2.4, x: 0, y: isPressed ? 0.4 : 1.5)
                .scaleEffect(isPressed ? 0.95 : 1.0)
                .overlay(
                    // True geometrically centered IEC power symbol
                    CenteredPowerGlyph()
                        .stroke(
                            isOn ? Color.white.opacity(0.95) : Color.white.opacity(0.48),
                            style: StrokeStyle(lineWidth: 1.65, lineCap: .round, lineJoin: .round)
                        )
                        .frame(width: 11, height: 11)
                        .shadow(color: Color.black.opacity(isOn ? 0.35 : 0.55), radius: 0.8, y: 0.5)
                        .scaleEffect(isPressed ? 0.95 : 1.0)
                )
        }
        .frame(width: width, height: height)
        .contentShape(RoundedRectangle(cornerRadius: outerRadius, style: .continuous))
        .animation(.easeInOut(duration: 0.16), value: isOn)
        .onHover { hovering in
            isHovering = hovering
        }
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    let bounds = CGRect(x: -2, y: -2, width: width + 4, height: height + 4)
                    let inside = bounds.contains(value.location)
                    if inside && !isPressed {
                        isPressed = true
                        onPressDown()
                    } else if !inside && isPressed {
                        isPressed = false
                    }
                }
                .onEnded { value in
                    let bounds = CGRect(x: -2, y: -2, width: width + 4, height: height + 4)
                    let inside = bounds.contains(value.location)
                    isPressed = false
                    if inside {
                        onToggle()
                    }
                }
        )
        .help(isOn ? "Power Off (Mute Outputs)" : "Power On (Restore Outputs)")
        .accessibilityAddTraits(.isButton)
        .accessibilityLabel(isOn ? "Power Off" : "Power On")
    }

    private var domeColors: [Color] {
        if isOn {
            if isPressed {
                return [
                    Color(red: 0.96, green: 0.28, blue: 0.14),
                    Color(red: 0.82, green: 0.10, blue: 0.06),
                    Color(red: 0.56, green: 0.03, blue: 0.03)
                ]
            }
            return [
                Color(red: 1.00, green: isHovering ? 0.44 : 0.39, blue: 0.21),
                Color(red: 0.96, green: 0.13, blue: 0.08),
                Color(red: 0.64, green: 0.025, blue: 0.025)
            ]
        } else {
            if isPressed {
                return [
                    Color(red: 0.25, green: 0.045, blue: 0.045),
                    Color(red: 0.18, green: 0.025, blue: 0.025),
                    Color(red: 0.12, green: 0.015, blue: 0.015)
                ]
            }
            return [
                Color(red: isHovering ? 0.42 : 0.37, green: 0.075, blue: 0.075),
                Color(red: 0.24, green: 0.035, blue: 0.035),
                Color(red: 0.13, green: 0.015, blue: 0.015)
            ]
        }
    }
}

/// Pure vector IEC 60417 power glyph whose circular ring center matches the exact center of its bounding frame.
private struct CenteredPowerGlyph: Shape {
    func path(in rect: CGRect) -> Path {
        var p = Path()
        let center = CGPoint(x: rect.midX, y: rect.midY)
        let r = min(rect.width, rect.height) * 0.44
        // Broken circle centered at exact rect midpoint with a symmetric top opening (-128° to -52°)
        p.addArc(
            center: center,
            radius: r,
            startAngle: .degrees(-52),
            endAngle: .degrees(232),
            clockwise: false
        )
        // Vertical stem centered horizontally at midX, slightly overlapping top aperture down to center
        p.move(to: CGPoint(x: center.x, y: center.y - r * 1.12))
        p.addLine(to: CGPoint(x: center.x, y: center.y - r * 0.08))
        return p
    }
}

/// Generic recessed hardware magnetic track switch with per-slot magnet detents, Light/Dark adaptive styling, and spring snap glide.
private struct MagneticSwitchSlider<Option: Hashable>: View {
    let options: [Option]
    @Binding var selection: Option
    let title: (Option) -> String
    var namespace: Namespace.ID? = nil
    var height: CGFloat = 30
    var fontSize: CGFloat = 11.5
    var dotSize: CGFloat = 4.5
    var hSpacing: CGFloat = 5
    var trackSpacing: CGFloat = 3
    var innerPadding: CGFloat = 3
    var showMagnetDots: Bool = true
    var uniformFontSize: Bool = false

    @Environment(\.colorScheme) private var colorScheme
    @Namespace private var internalNamespace
    private let magnetGlow = Color(red: 0.14, green: 0.96, blue: 0.38)

    var body: some View {
        let activeNamespace = namespace ?? internalNamespace
        let isLight = (colorScheme == .light)
        let trackGradient = isLight
            ? LinearGradient(colors: [Color.black.opacity(0.14), Color.black.opacity(0.07)], startPoint: .top, endPoint: .bottom)
            : LinearGradient(colors: [Color.black.opacity(0.46), Color.black.opacity(0.26)], startPoint: .top, endPoint: .bottom)
        let trackBorder = isLight
            ? LinearGradient(colors: [Color.black.opacity(0.18), Color.white.opacity(0.55)], startPoint: .top, endPoint: .bottom)
            : LinearGradient(colors: [Color.black.opacity(0.60), Color.white.opacity(0.11)], startPoint: .top, endPoint: .bottom)
        let carriageGradient = isLight
            ? LinearGradient(colors: [Color.white.opacity(0.98), Color(white: 0.91)], startPoint: .top, endPoint: .bottom)
            : LinearGradient(colors: [Color(white: 0.34), Color(white: 0.21)], startPoint: .top, endPoint: .bottom)
        let carriageBorder = isLight
            ? LinearGradient(colors: [Color.white, Color.black.opacity(0.16)], startPoint: .top, endPoint: .bottom)
            : LinearGradient(colors: [Color.white.opacity(0.32), Color.white.opacity(0.06), Color.black.opacity(0.55)], startPoint: .top, endPoint: .bottom)
        let cornerR: CGFloat = max(height * 0.28, 7)
        let innerR: CGFloat = max(cornerR - 2, 5.5)

        GeometryReader { geo in
            ZStack {
                RoundedRectangle(cornerRadius: cornerR, style: .continuous)
                    .fill(trackGradient)
                    .overlay(
                        RoundedRectangle(cornerRadius: cornerR, style: .continuous)
                            .strokeBorder(trackBorder, lineWidth: 0.85)
                    )

                HStack(spacing: trackSpacing) {
                    ForEach(options, id: \.self) { option in
                        let isSelected = (selection == option)
                        Button {
                            selectOption(option)
                        } label: {
                            HStack(spacing: hSpacing) {
                                if showMagnetDots {
                                    ZStack {
                                        Circle()
                                            .fill(Color.black.opacity(isLight ? 0.25 : 0.55))
                                            .frame(width: dotSize + 2, height: dotSize + 2)
                                        Circle()
                                            .fill(
                                                RadialGradient(
                                                    colors: isSelected
                                                        ? [Color.white.opacity(0.95), magnetGlow]
                                                        : (isLight
                                                            ? [Color(white: 0.72), Color(white: 0.45)]
                                                            : [Color(white: 0.45), Color(white: 0.22)]),
                                                    center: UnitPoint(x: 0.35, y: 0.30),
                                                    startRadius: 0.2,
                                                    endRadius: dotSize * 0.7
                                                )
                                            )
                                            .frame(width: dotSize, height: dotSize)
                                            .shadow(color: isSelected ? magnetGlow.opacity(0.85) : .clear, radius: 2.8)
                                    }
                                }

                                Text(title(option))
                                    .font(.system(size: fontSize, weight: isSelected ? .semibold : .medium))
                                    .lineLimit(1)
                                    .fixedSize(horizontal: uniformFontSize, vertical: false)
                                    .minimumScaleFactor(uniformFontSize ? 1.0 : 0.75)
                                    .foregroundStyle(
                                        isSelected
                                            ? (isLight ? Color.black.opacity(0.90) : Color.white.opacity(0.95))
                                            : (isLight ? Color.black.opacity(0.62) : Color.white.opacity(0.58))
                                    )
                            }
                            .padding(.horizontal, 4)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                            .background {
                                if isSelected {
                                    RoundedRectangle(cornerRadius: innerR, style: .continuous)
                                        .fill(carriageGradient)
                                        .overlay(
                                            RoundedRectangle(cornerRadius: innerR, style: .continuous)
                                                .strokeBorder(carriageBorder, lineWidth: 0.85)
                                        )
                                        .shadow(color: .black.opacity(isLight ? 0.16 : 0.45), radius: 2.2, y: 1.2)
                                        .matchedGeometryEffect(id: "magneticSwitchCarriage", in: activeNamespace)
                                }
                            }
                            .contentShape(RoundedRectangle(cornerRadius: innerR, style: .continuous))
                        }
                        .buttonStyle(.plain)
                    }
                }
                .padding(innerPadding)
            }
            .contentShape(RoundedRectangle(cornerRadius: cornerR, style: .continuous))
            .gesture(
                DragGesture(minimumDistance: 8)
                    .onChanged { drag in
                        let slotW = max(geo.size.width / CGFloat(max(options.count, 1)), 1)
                        let idx = min(max(Int(drag.location.x / slotW), 0), options.count - 1)
                        let target = options[idx]
                        if selection != target {
                            selectOption(target)
                        }
                    }
            )
        }
        .frame(height: height)
    }

    private func selectOption(_ option: Option) {
        guard selection != option else { return }
        NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
        withAnimation(.spring(response: 0.28, dampingFraction: 0.74, blendDuration: 0.08)) {
            selection = option
        }
    }
}

/// AppKit-backed vertical scroll view that always shows the vertical scrollbar along the right edge
/// aligned flush with the parent container's trailing edge, shifting scrolled content cleanly left.
private struct LegacyVerticalScrollView<Content: View>: NSViewRepresentable {
    @ViewBuilder let content: Content

    final class FlippedClipView: NSClipView {
        override var isFlipped: Bool { true }
    }

    final class Coordinator {
        var hostingView: NSHostingView<AnyView>?
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        let clipView = FlippedClipView()
        clipView.drawsBackground = false
        scrollView.contentView = clipView
        scrollView.drawsBackground = false
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = false
        scrollView.autohidesScrollers = false
        scrollView.scrollerStyle = .legacy
        scrollView.verticalScrollElasticity = .allowed

        let hosting = NSHostingView(rootView: AnyView(content))
        hosting.translatesAutoresizingMaskIntoConstraints = false
        scrollView.documentView = hosting
        context.coordinator.hostingView = hosting

        NSLayoutConstraint.activate([
            hosting.topAnchor.constraint(equalTo: clipView.topAnchor),
            hosting.leadingAnchor.constraint(equalTo: clipView.leadingAnchor),
            hosting.widthAnchor.constraint(equalTo: clipView.widthAnchor)
        ])
        DispatchQueue.main.async {
            scrollView.tile()
            scrollView.reflectScrolledClipView(clipView)
        }
        return scrollView
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        scrollView.hasVerticalScroller = true
        scrollView.autohidesScrollers = false
        scrollView.scrollerStyle = .legacy
        context.coordinator.hostingView?.rootView = AnyView(content)
        context.coordinator.hostingView?.invalidateIntrinsicContentSize()
        scrollView.tile()
        scrollView.reflectScrolledClipView(scrollView.contentView)
    }
}
