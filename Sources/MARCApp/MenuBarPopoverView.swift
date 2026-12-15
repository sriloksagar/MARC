import SwiftUI
import AppKit
import CoreAudio
import MARCCore

public struct MenuBarPopoverView: View {
    @ObservedObject var state: AppState
    @State private var selectedTab: PopoverTab = .volumes
    @State private var showHiddenDevices = false
    @State private var recordingAction: ShortcutActionID?
    @State private var keyMonitor: Any?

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

            ScrollView(.vertical, showsIndicators: true) {
                switch selectedTab {
                case .volumes:
                    volumesSection
                case .spatial:
                    spatialSection
                case .shortcuts:
                    shortcutsSection
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            footerBar
        }
        .padding(14)
        .frame(width: state.popoverSize.width, height: state.popoverSize.height)
        .onDisappear {
            stopRecording()
        }
    }

    // MARK: - Header

    private var headerBar: some View {
        VStack(spacing: 10) {
            HStack(spacing: 10) {
                HStack(spacing: 8) {
                    CamcorderRedLED(isOn: state.isPowerOn)

                    ConvexPowerButton(
                        isOn: state.isPowerOn,
                        onPressDown: {
                            state.performPowerHaptic()
                        },
                        onToggle: {
                            withAnimation(.easeInOut(duration: 0.16)) {
                                state.togglePower()
                            }
                        }
                    )
                }

                Spacer()

                Text("MARC")
                    .font(.system(size: 15, weight: .bold))
                    .fixedSize()
            }

            Picker("", selection: $selectedTab) {
                ForEach(PopoverTab.allCases, id: \.self) { tab in
                    Text(tab.rawValue).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
        }
    }

    // MARK: - Volumes Tab

    private var volumesSection: some View {
        let faderHeight = max(148, min(198, state.popoverSize.height - 320))
        let rightFaderHeight = max(116, faderHeight - 32)
        let leftBoxWidth = max(104, min(122, round(state.popoverSize.width * 0.265)))
        let isLocked = !state.balanceMode.allowsIndividualControl

        return VStack(spacing: 10) {
            HStack(alignment: .bottom, spacing: 10) {
                // Bounded Box 1 (Left): Combined Volume vertical fader
                VStack(spacing: 0) {
                    Spacer(minLength: 0)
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

                // Bounded Box 2 (Right): Audio Modes + Side-by-Side Vertical Faders
                VStack(spacing: 10) {
                    Picker("", selection: Binding(
                        get: { state.balanceMode },
                        set: { state.setBalanceMode($0) }
                    )) {
                        ForEach(BalanceMode.allCases, id: \.self) { mode in
                            Text(mode.label).tag(mode)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .controlSize(.small)
                    .frame(height: 22)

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
                            endpointList(isLocked: isLocked, trackHeight: rightFaderHeight)
                        }
                    } else {
                        endpointList(isLocked: isLocked, trackHeight: rightFaderHeight)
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
                            showHiddenDevices.toggle()
                        }
                    } label: {
                        HStack(spacing: 5) {
                            Image(systemName: showHiddenDevices ? "chevron.down" : "chevron.right")
                                .font(.system(size: 9.5, weight: .semibold))
                            Text("Excluded Headphones / Hidden (\(state.excludedEndpoints.count))")
                                .font(.system(size: 10.5, weight: .medium))
                            Spacer()
                        }
                        .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)

                    if showHiddenDevices {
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
                    Text("Accessibility trust needed for F10/F11/F12. (If MARC is listed, remove it with – and re-add.)")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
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

            // Detect Audio Outputs button
            VStack(spacing: 4) {
                Button {
                    state.detectAudioOutputs()
                } label: {
                    HStack(spacing: 6) {
                        if state.isDetecting {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Image(systemName: "waveform.badge.magnifyingglass")
                                .font(.system(size: 11.5, weight: .semibold))
                        }
                        Text(state.isDetecting ? "Detecting Audio Outputs…" : "Detect Audio Outputs")
                            .font(.system(size: 11.5, weight: .semibold))
                    }
                    .frame(maxWidth: .infinity)
                    .padding(.vertical, 6)
                }
                .buttonStyle(.bordered)
                .disabled(state.isDetecting)

                if !state.discoverySummary.isEmpty {
                    Text(state.discoverySummary)
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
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
        VStack(alignment: .leading, spacing: 10) {
            // Mode Picker: Automatic (Acoustic) vs Manual (+ Grid)
            VStack(alignment: .leading, spacing: 6) {
                HStack {
                    Text("Source Arrangement")
                        .font(.system(size: 12, weight: .semibold))
                    Spacer()
                    Picker("", selection: Binding(
                        get: { state.spatialMode },
                        set: { state.setSpatialMode($0) }
                    )) {
                        ForEach(SpatialArrangementMode.allCases, id: \.self) { m in
                            Text(m.label).tag(m)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                    .frame(width: 170)
                }

                if state.spatialMode == .automatic {
                    HStack(spacing: 6) {
                        Image(systemName: "mic.fill")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                        Text(state.availableMicLabel)
                            .font(.system(size: 10.5))
                            .foregroundStyle(.secondary)
                        Spacer()
                    }

                    Button {
                        state.runAcousticSpatialScan()
                    } label: {
                        HStack(spacing: 6) {
                            if state.isAcousticScanning {
                                ProgressView()
                                    .controlSize(.small)
                            } else {
                                Image(systemName: "waveform.and.mic")
                                    .font(.system(size: 11.5, weight: .semibold))
                            }
                            Text(state.isAcousticScanning ? "Scanning Speakers…" : "Detect Audio Sources")
                                .font(.system(size: 11.5, weight: .semibold))
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 5)
                    }
                    .buttonStyle(.borderedProminent)
                    .disabled(state.isAcousticScanning || state.endpoints.isEmpty)

                    if !state.acousticStatusMessage.isEmpty {
                        Text(state.acousticStatusMessage)
                            .font(.system(size: 10))
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                } else {
                    Text("Click any slot in the + layout to place an audio source relative to you.")
                        .font(.system(size: 10))
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.045)))

            // + Symbol 5-Dropdown Spatial Grid + Human Listener Figure
            VStack(spacing: 8) {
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

                // Human figure at the bottom showing relative listener position
                VStack(spacing: 2) {
                    Image(systemName: "figure.stand")
                        .font(.system(size: 20, weight: .semibold))
                        .foregroundStyle(Color.accentColor)
                    Text("You (Listener)")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.secondary)
                }
                .padding(.top, 4)
            }
            .padding(12)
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
                VStack(spacing: 6) {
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

                            Picker("", selection: Binding(
                                get: { placement.distance },
                                set: { newDist in
                                    if state.spatialMode != .manual { state.setSpatialMode(.manual) }
                                    state.setSpatialDistance(endpointID: ep.id, distance: newDist)
                                }
                            )) {
                                ForEach(SpatialDistance.allCases, id: \.self) { dist in
                                    Text(dist.label).tag(dist)
                                }
                            }
                            .pickerStyle(.segmented)
                            .labelsHidden()
                            .controlSize(.small)
                            .frame(width: 165)
                        }
                    }
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.045)))
            }
        }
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
        VStack(alignment: .leading, spacing: 10) {
                VStack(alignment: .leading, spacing: 6) {
                    Toggle(isOn: Binding(
                        get: { state.magicKeysEnabled },
                        set: { state.setMagicKeysEnabled($0) }
                    )) {
                        Text("Magic Keyboard Keys (F10 / F11 / F12)")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    .toggleStyle(.switch)
                    .controlSize(.small)

                    if state.magicKeysEnabled {
                        Toggle(isOn: Binding(
                            get: { state.magicKeysOnlyForMultiOutput },
                            set: { state.setMagicKeysOnlyForMultiOutput($0) }
                        )) {
                            Text("Only when active output lacks volume")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        .toggleStyle(.checkbox)
                        .controlSize(.small)

                        if !state.mediaKeyTapActive {
                            VStack(alignment: .leading, spacing: 5) {
                                Text(state.accessibilityGranted
                                     ? "Event tap blocked — check Input Monitoring & Accessibility."
                                     : "Needs Accessibility (remove old MARC with – and re-add after rebuilds).")
                                    .font(.system(size: 10))
                                    .foregroundStyle(.orange)
                                HStack(spacing: 6) {
                                    Button("Request Prompt") {
                                        state.requestAccessibilityPrompt()
                                    }
                                    .controlSize(.small)
                                    .buttonStyle(.borderedProminent)
                                    Button("Open Settings") {
                                        state.openAccessibilitySettings()
                                    }
                                    .controlSize(.small)
                                    .buttonStyle(.bordered)
                                }
                            }
                        } else {
                            Label("Magic Keyboard volume keys active", systemImage: "checkmark.circle.fill")
                                .font(.system(size: 10.5, weight: .medium))
                                .foregroundStyle(.green)
                        }
                    }
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.045)))

                shortcutGroupCard(title: "Combined Volume", actions: [.combinedUp, .combinedDown, .combinedMute])
                shortcutGroupCard(title: "Mac Built-in Volume", actions: [.macUp, .macDown, .macMute])
                shortcutGroupCard(title: "Display Speaker Volume", actions: [.desktopUp, .desktopDown, .desktopMute])

                VStack(alignment: .leading, spacing: 6) {
                    Toggle(isOn: Binding(
                        get: { state.showHUD },
                        set: { state.setShowHUD($0) }
                    )) {
                        Text("Show on-screen volume HUD")
                            .font(.system(size: 11.5))
                    }
                    .toggleStyle(.switch)
                    .controlSize(.small)

                    Toggle(isOn: Binding(
                        get: { state.launchAtLogin },
                        set: { state.toggleLaunchAtLogin($0) }
                    )) {
                        Text("Launch MARC at login")
                            .font(.system(size: 11.5))
                    }
                    .toggleStyle(.switch)
                    .controlSize(.small)
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.045)))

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
        VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.system(size: 11.5, weight: .semibold))
                .foregroundStyle(.secondary)

            ForEach(actions) { action in
                HStack {
                    Text(action.title)
                        .font(.system(size: 11.5))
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
                            .font(.system(size: 11, weight: .semibold, design: .rounded))
                            .foregroundStyle(isRecording ? Color.white : Color.primary)
                            .padding(.horizontal, 9)
                            .padding(.vertical, 3.5)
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
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Clear shortcut")
                    }
                }
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 10).fill(Color.primary.opacity(0.045)))
    }

    // MARK: - Footer

    private var footerBar: some View {
        HStack {
            Text("⌃=/- Combined • ⌃./, Mac • ⌃9/8 Display")
                .font(.system(size: 9.5))
                .foregroundStyle(.tertiary)
                .lineLimit(1)

            Spacer()

            Button("Quit") {
                NSApp.terminate(nil)
            }
            .controlSize(.small)
            .buttonStyle(.plain)
            .foregroundStyle(.secondary)
        }
        .padding(.top, 2)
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

/// Camcorder-style hardware LED: glowing bright red when active, dull dark red when OFF.
private struct CamcorderRedLED: View {
    let isOn: Bool

    var body: some View {
        ZStack {
            // Subtle recessed housing ring
            Circle()
                .fill(Color.black.opacity(0.65))
                .frame(width: 12, height: 12)

            Circle()
                .fill(
                    RadialGradient(
                        colors: isOn
                            ? [
                                Color(red: 1.0, green: 0.42, blue: 0.22),
                                Color(red: 0.98, green: 0.12, blue: 0.08),
                                Color(red: 0.68, green: 0.02, blue: 0.02)
                            ]
                            : [
                                Color(red: 0.36, green: 0.06, blue: 0.06),
                                Color(red: 0.24, green: 0.03, blue: 0.03),
                                Color(red: 0.14, green: 0.015, blue: 0.015)
                            ],
                        center: UnitPoint(x: 0.45, y: 0.40),
                        startRadius: 0.5,
                        endRadius: 5.5
                    )
                )
                .frame(width: 9.5, height: 9.5)
                .overlay(
                    Circle()
                        .fill(
                            RadialGradient(
                                colors: [Color.white.opacity(isOn ? 0.42 : 0.14), .clear],
                                center: UnitPoint(x: 0.35, y: 0.28),
                                startRadius: 0,
                                endRadius: 3.2
                            )
                        )
                )
                .overlay(
                    Circle()
                        .strokeBorder(Color.black.opacity(0.55), lineWidth: 0.6)
                )
                .shadow(color: isOn ? Color(red: 1.0, green: 0.16, blue: 0.08).opacity(0.95) : .clear, radius: 4.0)
                .shadow(color: isOn ? Color(red: 1.0, green: 0.10, blue: 0.05).opacity(0.55) : .clear, radius: 8.5)
        }
        .animation(.easeInOut(duration: 0.18), value: isOn)
        .accessibilityLabel(isOn ? "Power LED On" : "Power LED Off")
    }
}

/// Machined circular convex hardware power button with top-left specular dome shading and haptic click feedback.
private struct ConvexPowerButton: View {
    let isOn: Bool
    let onPressDown: () -> Void
    let onToggle: () -> Void

    @State private var isPressed = false
    @State private var isHovering = false

    var body: some View {
        ZStack {
            // Machined recessed well surrounding the convex button
            Circle()
                .fill(
                    LinearGradient(
                        colors: [Color.black.opacity(0.65), Color.black.opacity(0.32)],
                        startPoint: .topLeading,
                        endPoint: .bottomTrailing
                    )
                )
                .frame(width: 30, height: 30)
                .overlay(
                    Circle()
                        .strokeBorder(
                            LinearGradient(
                                colors: [Color.black.opacity(0.5), Color.white.opacity(0.11)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 0.75
                        )
                )

            // Raised convex dome button
            Circle()
                .fill(
                    RadialGradient(
                        colors: isPressed
                            ? [Color(white: 0.22), Color(white: 0.18), Color(white: 0.26)]
                            : (isOn
                                ? [Color(white: isHovering ? 0.48 : 0.44), Color(white: 0.28), Color(white: 0.15)]
                                : [Color(white: isHovering ? 0.39 : 0.35), Color(white: 0.22), Color(white: 0.13)]),
                        center: isPressed ? UnitPoint(x: 0.52, y: 0.54) : UnitPoint(x: 0.34, y: 0.28),
                        startRadius: 0.5,
                        endRadius: 17
                    )
                )
                .frame(width: 26, height: 26)
                .overlay(
                    // Convex top-left catchlight dome glare
                    Circle()
                        .fill(
                            RadialGradient(
                                colors: [Color.white.opacity(isPressed ? 0.05 : 0.24), .clear],
                                center: UnitPoint(x: 0.32, y: 0.26),
                                startRadius: 0,
                                endRadius: 11
                            )
                        )
                )
                .overlay(
                    // Beveled rim catching top-left light and casting bottom-right edge shadow
                    Circle()
                        .strokeBorder(
                            LinearGradient(
                                colors: isPressed
                                    ? [Color.black.opacity(0.55), Color.white.opacity(0.14)]
                                    : [Color.white.opacity(0.42), Color.white.opacity(0.08), Color.black.opacity(0.60)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                            lineWidth: 0.9
                        )
                )
                .shadow(color: .black.opacity(isPressed ? 0.20 : 0.65), radius: isPressed ? 0.6 : 2.5, x: 0, y: isPressed ? 0.4 : 1.6)
                .scaleEffect(isPressed ? 0.94 : 1.0)
                .overlay(
                    Image(systemName: "power")
                        .font(.system(size: 11, weight: .bold))
                        .foregroundStyle(isOn ? Color.white.opacity(0.92) : Color.white.opacity(0.45))
                        .shadow(color: .black.opacity(0.65), radius: 0.6, y: 0.6)
                        .scaleEffect(isPressed ? 0.94 : 1.0)
                )
        }
        .frame(width: 30, height: 30)
        .contentShape(Circle())
        .onHover { hovering in
            isHovering = hovering
        }
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    let inside = hypot(value.location.x - 15, value.location.y - 15) <= 17
                    if inside && !isPressed {
                        isPressed = true
                        onPressDown()
                    } else if !inside && isPressed {
                        isPressed = false
                    }
                }
                .onEnded { value in
                    let inside = hypot(value.location.x - 15, value.location.y - 15) <= 17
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
}
