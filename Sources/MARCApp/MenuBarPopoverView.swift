import SwiftUI
import AppKit
import CoreAudio
import MARCCore

public struct MenuBarPopoverView: View {
    @ObservedObject var state: AppState
    @State private var selectedTab: PopoverTab = .volumes
    @State private var recordingAction: ShortcutActionID?
    @State private var keyMonitor: Any?
    @State private var draggedEndpointID: String?
    @State private var dragStartCenter: CGPoint = .zero
    @State private var dragTranslation: CGSize = .zero
    @State private var hoveredGridCell: SpatialGridCell?
    @State private var endpointPageOffset: Int = 0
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
                    } else {
                        let maxOffset = max(0, state.endpoints.count - 3)
                        let clampedOffset = min(max(endpointPageOffset, 0), maxOffset)
                        let endIdx = min(clampedOffset + 3, state.endpoints.count)
                        let visibleEndpoints = Array(state.endpoints[clampedOffset..<endIdx])
                        endpointList(endpoints: visibleEndpoints, isLocked: isLocked, trackHeight: faderHeight)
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
                .overlay {
                    let maxOffset = max(0, state.endpoints.count - 3)
                    let clampedOffset = min(max(endpointPageOffset, 0), maxOffset)
                    let canScrollLeft = clampedOffset > 0
                    let canScrollRight = clampedOffset < maxOffset

                    HStack {
                        volumePageArrowButton(
                            systemName: "chevron.left",
                            enabled: canScrollLeft
                        ) {
                            guard canScrollLeft else { return }
                            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
                            withAnimation(.easeInOut(duration: 0.18)) {
                                endpointPageOffset = max(0, clampedOffset - 1)
                            }
                        }

                        Spacer()

                        volumePageArrowButton(
                            systemName: "chevron.right",
                            enabled: canScrollRight
                        ) {
                            guard canScrollRight else { return }
                            NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
                            withAnimation(.easeInOut(duration: 0.18)) {
                                endpointPageOffset = min(maxOffset, clampedOffset + 1)
                            }
                        }
                    }
                    .padding(.horizontal, 3)
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
                }
                .onChange(of: state.endpoints.count) { _, newCount in
                    let maxOffset = max(0, newCount - 3)
                    if endpointPageOffset > maxOffset {
                        endpointPageOffset = maxOffset
                    }
                }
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

    private func volumePageArrowButton(
        systemName: String,
        enabled: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Image(systemName: systemName)
                .font(.system(size: 10, weight: .bold))
                .foregroundStyle(enabled ? Color.primary : Color.secondary.opacity(0.5))
                .frame(width: 18, height: 28)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(.ultraThinMaterial)
                        .overlay(
                            RoundedRectangle(cornerRadius: 6, style: .continuous)
                                .fill(Color.primary.opacity(enabled ? 0.08 : 0.03))
                        )
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .strokeBorder(Color.primary.opacity(enabled ? 0.16 : 0.06), lineWidth: 0.6)
                )
                .contentShape(RoundedRectangle(cornerRadius: 6, style: .continuous))
        }
        .buttonStyle(.plain)
        .disabled(!enabled)
        .opacity(enabled ? 0.95 : 0.35)
    }

    private func endpointList(endpoints: [AudioEndpoint], isLocked: Bool, trackHeight: CGFloat) -> some View {
        HStack(alignment: .top, spacing: 8) {
            ForEach(Array(endpoints.enumerated()), id: \.element.id) { index, ep in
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
        VStack(alignment: .leading, spacing: 8) {
            // Top Bounding Box: Spatial Audio DSP Engine
            HStack(spacing: 8) {
                Image(systemName: state.spatialDSPActive ? "waveform.circle.fill" : "waveform.circle")
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(state.spatialDSPActive ? Color(red: 0.14, green: 0.96, blue: 0.38) : .secondary)

                VStack(alignment: .leading, spacing: 1) {
                    Text("Spatial Audio DSP Engine")
                        .font(.system(size: 11.5, weight: .semibold))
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
            .padding(.vertical, 8)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.primary.opacity(0.04))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.75)
            )

            // Bottom Bounding Box: Spatial Arrangement (Header + Mic Badge | Automatic / Manual | 3x3 Grid | Bottom Flexible Status Text)
            VStack(spacing: 7) {
                ZStack {
                    Text("Spatial Arrangement")
                        .font(.system(size: 12, weight: .semibold))
                        .frame(maxWidth: .infinity, alignment: .center)
                        .lineLimit(1)

                    HStack {
                        Spacer()
                        spatialMicStatusBadge
                    }
                }
                .frame(height: 24)

                MagneticSwitchSlider(
                    options: SpatialArrangementMode.allCases,
                    selection: Binding(
                        get: { state.spatialMode },
                        set: { state.setSpatialMode($0, triggerScan: ($0 == .automatic)) }
                    ),
                    title: \.label,
                    height: 25,
                    fontSize: 11.5,
                    trackSpacing: 2.5,
                    innerPadding: 2.5,
                    showMagnetDots: false,
                    uniformFontSize: true,
                    onReselect: { option in
                        if option == .automatic {
                            state.runAcousticSpatialScan()
                        }
                    }
                )
                .frame(maxWidth: .infinity)

                // Movable macOS Displays-style 3x3 Spatial Tile Grid (locked during Automatic)
                spatialTileGrid
                    .allowsHitTesting(state.spatialMode == .manual)
                    .opacity(state.spatialMode == .manual ? 1.0 : 0.78)
                    .padding(.top, 1)
                    .onChange(of: state.spatialMode) { _, newMode in
                        if newMode == .automatic {
                            draggedEndpointID = nil
                            dragTranslation = .zero
                            hoveredGridCell = nil
                        }
                    }

                // Bottom flexible status strip (full width, multi-line, never truncated)
                Text(spatialArrangementStatusText)
                    .font(.system(size: 10, weight: state.isAcousticScanning ? .medium : .regular))
                    .foregroundStyle(state.isAcousticScanning ? .primary : .secondary)
                    .multilineTextAlignment(.leading)
                    .lineLimit(nil)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(.horizontal, 8)
                    .padding(.vertical, 6)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.primary.opacity(0.035))
                    )
            }
            .padding(.horizontal, 10)
            .padding(.vertical, 8)
            .frame(maxWidth: .infinity)
            .background(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.primary.opacity(0.04))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.75)
            )
        }
    }

    private var spatialArrangementStatusText: String {
        if state.isAcousticScanning {
            return state.acousticStatusMessage.isEmpty ? "Running Microphone Test…" : state.acousticStatusMessage
        }
        if state.spatialMode == .automatic {
            if !state.acousticStatusMessage.isEmpty {
                return state.acousticStatusMessage
            }
            return "Automatic layout active — switch to Manual to rearrange."
        }
        return "Drag any speaker tile across the 3×3 grid to arrange"
    }

    private var spatialMicStatusBadge: some View {
        let active = state.isAcousticScanning
        let orangeTop = Color(red: 1.0, green: 0.62, blue: 0.12)
        let orangeBottom = Color(red: 0.96, green: 0.43, blue: 0.04)

        return ZStack {
            if active {
                Circle()
                    .fill(Color.orange.opacity(0.28))
                    .frame(width: 28, height: 28)
                    .blur(radius: 3)
            }

            Circle()
                .fill(
                    active
                        ? LinearGradient(colors: [orangeTop, orangeBottom], startPoint: .top, endPoint: .bottom)
                        : LinearGradient(colors: [Color.primary.opacity(0.08), Color.primary.opacity(0.05)], startPoint: .top, endPoint: .bottom)
                )
                .frame(width: 22, height: 22)
                .overlay(
                    Circle()
                        .strokeBorder(
                            active ? Color.white.opacity(0.38) : Color.primary.opacity(0.14),
                            lineWidth: 0.75
                        )
                )
                .shadow(color: active ? Color.orange.opacity(0.65) : .clear, radius: 5, y: 0)

            Image(systemName: active ? "mic.fill" : "mic.slash.fill")
                .font(.system(size: 10.5, weight: .semibold))
                .foregroundStyle(active ? Color.white : Color.secondary.opacity(0.8))
        }
        .frame(width: 28, height: 28)
        .animation(.easeInOut(duration: 0.2), value: active)
        .help(active ? "Microphone active during acoustic scan" : "Microphone off")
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

    private var spatialTileGrid: some View {
        let cellH: CGFloat = 38
        let colGap: CGFloat = 6
        let rowGap: CGFloat = 5
        let totalH = cellH * 3 + rowGap * 2
        let layout = SpatialPlacement.resolveGridLayout(
            endpoints: state.endpoints,
            placements: state.spatialPlacements
        )
        let activeDragAccent: Color = state.endpoints
            .first(where: { $0.id == draggedEndpointID })
            .map { accentColor(for: $0.role) } ?? .accentColor

        return GeometryReader { geo in
            let cellW = max((geo.size.width - colGap * 2) / 3, 60)

            ZStack(alignment: .topLeading) {
                // Almost-invisible 3x3 target tile grid (reveals guides gently while dragging)
                ForEach(0..<3, id: \.self) { row in
                    ForEach(0..<3, id: \.self) { col in
                        let cell = SpatialGridCell(col: col, row: row)
                        let cx = CGFloat(col) * (cellW + colGap) + cellW / 2
                        let cy = CGFloat(row) * (cellH + rowGap) + cellH / 2
                        let isDragging = (draggedEndpointID != nil)
                        let isHovered = (isDragging && hoveredGridCell == cell)

                        RoundedRectangle(cornerRadius: 10, style: .continuous)
                            .fill(
                                isHovered
                                    ? activeDragAccent.opacity(0.20)
                                    : (isDragging ? Color.primary.opacity(0.038) : Color.primary.opacity(0.016))
                            )
                            .overlay(
                                RoundedRectangle(cornerRadius: 10, style: .continuous)
                                    .strokeBorder(
                                        isHovered
                                            ? activeDragAccent.opacity(0.85)
                                            : (isDragging ? Color.primary.opacity(0.14) : Color.primary.opacity(0.04)),
                                        style: isHovered
                                            ? StrokeStyle(lineWidth: 1.5)
                                            : StrokeStyle(lineWidth: isDragging ? 0.85 : 0.5, dash: isDragging ? [3, 3] : [])
                                    )
                            )
                            .frame(width: cellW, height: cellH)
                            .position(x: cx, y: cy)
                            .animation(.easeOut(duration: 0.14), value: isHovered)
                    }
                }

                // Live detected audio output tiles (macOS Displays-style movable cards)
                if state.endpoints.isEmpty {
                    Text("No controllable audio outputs detected")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .frame(width: geo.size.width, height: totalH)
                } else {
                    ForEach(state.endpoints) { ep in
                        let cell = layout[ep.id] ?? SpatialGridCell(col: 1, row: 1)
                        let baseX = CGFloat(cell.col) * (cellW + colGap) + cellW / 2
                        let baseY = CGFloat(cell.row) * (cellH + rowGap) + cellH / 2
                        let isDraggingThis = (draggedEndpointID == ep.id)
                        let roleAccent = accentColor(for: ep.role)
                        let isInteractive = (state.spatialMode == .manual)

                        VStack(spacing: 3) {
                            Image(systemName: ep.role.defaultSymbol)
                                .font(.system(size: 15, weight: .semibold))
                                .foregroundStyle(roleAccent)
                                .frame(height: 16)

                            Text(shortLabel(ep.name))
                                .font(.system(size: 10, weight: .semibold))
                                .foregroundStyle(.primary)
                                .lineLimit(1)
                                .minimumScaleFactor(0.72)
                        }
                        .padding(.horizontal, 6)
                        .frame(width: cellW - 2, height: cellH - 2)
                        .background(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .fill(.regularMaterial)
                                .overlay(
                                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                                        .fill(roleAccent.opacity(isDraggingThis ? 0.24 : 0.14))
                                )
                        )
                        .overlay(
                            RoundedRectangle(cornerRadius: 9, style: .continuous)
                                .strokeBorder(
                                    roleAccent.opacity(isDraggingThis ? 0.95 : (isInteractive ? 0.58 : 0.35)),
                                    lineWidth: isDraggingThis ? 1.4 : 0.9
                                )
                        )
                        .shadow(
                            color: .black.opacity(isDraggingThis ? 0.28 : 0.10),
                            radius: isDraggingThis ? 7 : 2,
                            y: isDraggingThis ? 3 : 1
                        )
                        .scaleEffect(isDraggingThis ? 1.05 : 1.0)
                        .contentShape(RoundedRectangle(cornerRadius: 9, style: .continuous))
                        .position(
                            x: isDraggingThis ? (dragStartCenter.x + dragTranslation.width) : baseX,
                            y: isDraggingThis ? (dragStartCenter.y + dragTranslation.height) : baseY
                        )
                        .zIndex(isDraggingThis ? 50 : 1)
                        .gesture(
                            DragGesture(minimumDistance: 2, coordinateSpace: .named("spatialGrid3x3"))
                                .onChanged { value in
                                    guard state.spatialMode == .manual else { return }
                                    if draggedEndpointID != ep.id {
                                        draggedEndpointID = ep.id
                                        dragStartCenter = CGPoint(x: baseX, y: baseY)
                                    }
                                    dragTranslation = value.translation
                                    let clampedPt = CGPoint(
                                        x: min(max(dragStartCenter.x + value.translation.width, 0), geo.size.width),
                                        y: min(max(dragStartCenter.y + value.translation.height, 0), totalH)
                                    )
                                    hoveredGridCell = nearestGridCell(
                                        to: clampedPt,
                                        cellW: cellW,
                                        cellH: cellH,
                                        colGap: colGap,
                                        rowGap: rowGap
                                    )
                                }
                                .onEnded { value in
                                    guard state.spatialMode == .manual else {
                                        draggedEndpointID = nil
                                        dragTranslation = .zero
                                        hoveredGridCell = nil
                                        return
                                    }
                                    let origin = (draggedEndpointID == ep.id) ? dragStartCenter : CGPoint(x: baseX, y: baseY)
                                    let clampedPt = CGPoint(
                                        x: min(max(origin.x + value.translation.width, 0), geo.size.width),
                                        y: min(max(origin.y + value.translation.height, 0), totalH)
                                    )
                                    let targetCell = nearestGridCell(
                                        to: clampedPt,
                                        cellW: cellW,
                                        cellH: cellH,
                                        colGap: colGap,
                                        rowGap: rowGap
                                    )
                                    let occupantID = layout.first(where: { $0.value == targetCell && $0.key != ep.id })?.key
                                    NSHapticFeedbackManager.defaultPerformer.perform(.alignment, performanceTime: .now)
                                    withAnimation(.spring(response: 0.22, dampingFraction: 0.80)) {
                                        draggedEndpointID = nil
                                        dragTranslation = .zero
                                        hoveredGridCell = nil
                                    }
                                    state.setSpatialGridPosition(
                                        endpointID: ep.id,
                                        col: targetCell.col,
                                        row: targetCell.row,
                                        swapWithEndpointID: occupantID
                                    )
                                }
                        )
                    }
                }
            }
            .animation(.spring(response: 0.34, dampingFraction: 0.78), value: state.spatialPlacements)
            .coordinateSpace(name: "spatialGrid3x3")
        }
        .frame(height: totalH)
    }

    private func nearestGridCell(
        to point: CGPoint,
        cellW: CGFloat,
        cellH: CGFloat,
        colGap: CGFloat,
        rowGap: CGFloat
    ) -> SpatialGridCell {
        var best = SpatialGridCell(col: 1, row: 1)
        var bestDistSq = CGFloat.greatestFiniteMagnitude
        for row in 0..<3 {
            for col in 0..<3 {
                let cx = CGFloat(col) * (cellW + colGap) + cellW / 2
                let cy = CGFloat(row) * (cellH + rowGap) + cellH / 2
                let dx = point.x - cx
                let dy = point.y - cy
                let distSq = dx * dx + dy * dy
                if distSq < bestDistSq {
                    bestDistSq = distSq
                    best = SpatialGridCell(col: col, row: row)
                }
            }
        }
        return best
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
    var onReselect: ((Option) -> Void)? = nil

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
        if selection == option {
            onReselect?(option)
            return
        }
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
