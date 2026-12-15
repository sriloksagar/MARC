import SwiftUI

public struct VolumeBarSlider: View {
    public let title: String
    public let subtitle: String?
    public let icon: String
    public let mutedIcon: String
    public let useMARCLogo: Bool
    public let value: Double
    public let isMuted: Bool
    public let isAvailable: Bool
    public let isLocked: Bool
    public let embedded: Bool
    public let accentColor: Color
    public let onChange: (Double, Bool) -> Void
    public let onToggleMute: () -> Void

    @State private var isHovering = false
    @State private var isDragging = false

    public init(
        title: String,
        subtitle: String? = nil,
        icon: String,
        mutedIcon: String = "speaker.slash.fill",
        useMARCLogo: Bool = false,
        value: Double,
        isMuted: Bool,
        isAvailable: Bool = true,
        isLocked: Bool = false,
        embedded: Bool = false,
        accentColor: Color = .accentColor,
        onChange: @escaping (Double, Bool) -> Void,
        onToggleMute: @escaping () -> Void
    ) {
        self.title = title
        self.subtitle = subtitle
        self.icon = icon
        self.mutedIcon = mutedIcon
        self.useMARCLogo = useMARCLogo
        self.value = value
        self.isMuted = isMuted
        self.isAvailable = isAvailable
        self.isLocked = isLocked
        self.embedded = embedded
        self.accentColor = accentColor
        self.onChange = onChange
        self.onToggleMute = onToggleMute
    }

    private var isInteractive: Bool {
        isAvailable && !isLocked
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(alignment: .firstTextBaseline, spacing: 6) {
                Text(title)
                    .font(.system(size: 12.5, weight: .semibold))
                    .foregroundStyle(isAvailable ? .primary : .secondary)
                    .lineLimit(1)

                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 10.5, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer()

                if isLocked && isAvailable {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 9.5, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }

                Text(statusText)
                    .font(.system(size: 11.5, weight: .semibold, design: .rounded).monospacedDigit())
                    .foregroundStyle(isMuted || !isAvailable ? .secondary : .primary)
            }

            HStack(spacing: 8) {
                Button(action: onToggleMute) {
                    Group {
                        if useMARCLogo,
                           let nsImg = Bundle.main.image(forResource: NSImage.Name(isMuted ? "MARC-MenuBar-Muted" : "MARC-MenuBar")) {
                            Image(nsImage: nsImg)
                                .renderingMode(.template)
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .frame(width: 15, height: 15)
                        } else {
                            Image(systemName: isMuted ? mutedIcon : icon)
                                .font(.system(size: 12.5, weight: .semibold))
                        }
                    }
                    .foregroundStyle(isMuted || !isInteractive ? Color.secondary : Color.primary)
                    .frame(width: 28, height: 28)
                    .background(
                        Circle()
                            .fill(isMuted || !isInteractive ? Color.primary.opacity(0.08) : accentColor.opacity(0.18))
                    )
                }
                .buttonStyle(.plain)
                .disabled(!isInteractive)
                .help(isLocked ? "Switch Profile to Custom to edit individually" : (isMuted ? "Unmute \(title)" : "Mute \(title)"))

                GeometryReader { geo in
                    let width = max(geo.size.width, 1)
                    let clamped = min(max(value, 0.0), 1.0)
                    let fillFraction = isMuted ? 0.0 : clamped
                    let fillWidth = max(fillFraction > 0 ? 14 : 0, width * CGFloat(fillFraction))

                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color.primary.opacity((isHovering || isDragging) && isInteractive ? 0.14 : 0.10))

                        Capsule()
                            .fill(
                                isAvailable
                                    ? AnyShapeStyle(accentColor.opacity(isMuted ? 0.35 : (isLocked ? 0.55 : 0.92)))
                                    : AnyShapeStyle(Color.secondary.opacity(0.25))
                            )
                            .frame(width: fillWidth)

                        if isAvailable && !isMuted && !isLocked {
                            Circle()
                                .fill(Color.white.opacity(0.95))
                                .shadow(color: .black.opacity(0.18), radius: 2, y: 1)
                                .frame(width: 20, height: 20)
                                .offset(x: min(max(fillWidth - 22, 3), max(width - 23, 3)))
                        }
                    }
                    .clipShape(Capsule())
                    .overlay(
                        Capsule()
                            .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.5)
                    )
                    .contentShape(Capsule())
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { drag in
                                guard isInteractive else { return }
                                isDragging = true
                                let pct = Double(min(max(drag.location.x / width, 0.0), 1.0))
                                onChange(pct, true)
                            }
                            .onEnded { drag in
                                guard isInteractive else { return }
                                let pct = Double(min(max(drag.location.x / width, 0.0), 1.0))
                                isDragging = false
                                onChange(pct, false)
                            }
                    )
                }
                .frame(height: 24)
            }
        }
        .padding(embedded ? 2 : 10)
        .background {
            if !embedded {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .fill(Color.primary.opacity(isLocked ? 0.032 : 0.045))
            }
        }
        .overlay {
            if !embedded {
                RoundedRectangle(cornerRadius: 12, style: .continuous)
                    .strokeBorder(Color.primary.opacity(0.07), lineWidth: 0.75)
            }
        }
        .opacity(isLocked ? 0.84 : 1.0)
        .onHover { hovering in
            isHovering = hovering
        }
    }

    private var statusText: String {
        if !isAvailable { return "Offline" }
        if isMuted { return "Muted" }
        return "\(Int(round(value * 100)))%"
    }
}

public struct VerticalMixerFader: View {
    public let title: String
    public let subtitle: String?
    public let icon: String
    public let mutedIcon: String
    public let useMARCLogo: Bool
    public let value: Double
    public let isMuted: Bool
    public let isAvailable: Bool
    public let isLocked: Bool
    public let trackHeight: CGFloat
    public let accentColor: Color
    public let onChange: (Double, Bool) -> Void
    public let onToggleMute: () -> Void

    @State private var isHovering = false
    @State private var isDragging = false

    public init(
        title: String,
        subtitle: String? = nil,
        icon: String,
        mutedIcon: String = "speaker.slash.fill",
        useMARCLogo: Bool = false,
        value: Double,
        isMuted: Bool,
        isAvailable: Bool = true,
        isLocked: Bool = false,
        trackHeight: CGFloat = 178,
        accentColor: Color = .accentColor,
        onChange: @escaping (Double, Bool) -> Void,
        onToggleMute: @escaping () -> Void
    ) {
        self.title = title
        self.subtitle = subtitle
        self.icon = icon
        self.mutedIcon = mutedIcon
        self.useMARCLogo = useMARCLogo
        self.value = value
        self.isMuted = isMuted
        self.isAvailable = isAvailable
        self.isLocked = isLocked
        self.trackHeight = trackHeight
        self.accentColor = accentColor
        self.onChange = onChange
        self.onToggleMute = onToggleMute
    }

    private var isInteractive: Bool {
        isAvailable && !isLocked
    }

    private let ledGreen = Color(red: 0.14, green: 0.96, blue: 0.38)

    public var body: some View {
        let clamped = min(max(value, 0.0), 1.0)
        let activeLevel = isMuted ? 0.0 : clamped

        VStack(spacing: 8) {
            // Top percentage readout + lock indicator
            HStack(spacing: 3) {
                if isLocked && isAvailable {
                    Image(systemName: "lock.fill")
                        .font(.system(size: 8.5, weight: .semibold))
                        .foregroundStyle(.tertiary)
                }
                Text(statusText)
                    .font(.system(size: 11, weight: .semibold, design: .rounded).monospacedDigit())
                    .foregroundStyle(isMuted || !isAvailable ? .secondary : .primary)
            }
            .frame(height: 15)

            // Recessed vertical fader slot + tactile white circular knob
            GeometryReader { geo in
                let h = max(geo.size.height, 40)
                let knobSize: CGFloat = 20
                let usableH = max(h - knobSize, 1)
                let knobCenterY = (knobSize / 2) + usableH * CGFloat(1.0 - activeLevel)
                let fillHeight = max(knobSize / 2, h - knobCenterY + 3)

                ZStack {
                    // Machined dark recessed groove
                    Capsule()
                        .fill(Color.black.opacity(0.45))
                        .frame(width: 14, height: h)
                        .overlay(
                            Capsule()
                                .strokeBorder(Color.white.opacity((isHovering || isDragging) && isInteractive ? 0.18 : 0.09), lineWidth: 0.75)
                        )

                    // Bottom-up bright green / accent level bar inside groove
                    VStack {
                        Spacer(minLength: 0)
                        Capsule()
                            .fill(
                                isAvailable
                                    ? accentColor.opacity(isMuted ? 0.25 : (isLocked ? 0.45 : 0.85))
                                    : Color.secondary.opacity(0.20)
                            )
                            .frame(width: 8, height: isMuted ? 0 : min(fillHeight, h - 4))
                            .padding(.bottom, 2)
                    }
                    .frame(width: 14, height: h)
                    .clipShape(Capsule())

                    // Tactile white circular knob
                    if isAvailable {
                        Circle()
                            .fill(
                                LinearGradient(
                                    colors: [
                                        Color.white.opacity(isLocked ? 0.72 : 0.98),
                                        Color(white: isLocked ? 0.60 : 0.84)
                                    ],
                                    startPoint: .top,
                                    endPoint: .bottom
                                )
                            )
                            .frame(width: knobSize, height: knobSize)
                            .overlay(
                                Circle()
                                    .strokeBorder(Color.white.opacity(0.55), lineWidth: 0.6)
                            )
                            .shadow(color: .black.opacity(0.45), radius: 2.5, y: 1.5)
                            .position(x: geo.size.width / 2, y: knobCenterY)
                    }
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .contentShape(Rectangle())
                .gesture(
                    DragGesture(minimumDistance: 0)
                        .onChanged { drag in
                            guard isInteractive else { return }
                            isDragging = true
                            let rawY = min(max(drag.location.y - knobSize / 2, 0), usableH)
                            let pct = 1.0 - Double(rawY / usableH)
                            onChange(pct, true)
                        }
                        .onEnded { drag in
                            guard isInteractive else { return }
                            let rawY = min(max(drag.location.y - knobSize / 2, 0), usableH)
                            let pct = 1.0 - Double(rawY / usableH)
                            isDragging = false
                            onChange(pct, false)
                        }
                )
            }
            .frame(width: 34, height: trackHeight)

            // Semi-circle of bright green hardware LED dots wrapping over the mute button (directly on top of device name)
            ZStack {
                ForEach(0..<7, id: \.self) { idx in
                    let angleDeg = -168.0 + Double(idx) * 26.0 // -168° (left) -> -90° (top) -> -12° (right)
                    let rad = angleDeg * Double.pi / 180.0
                    let arcR: CGFloat = 19.5
                    let threshold = 0.05 + Double(idx) * 0.145
                    let lit = isAvailable && !isMuted && activeLevel >= threshold

                    Circle()
                        .fill(lit ? ledGreen : Color.primary.opacity(0.18))
                        .frame(width: 4.5, height: 4.5)
                        .shadow(color: lit ? ledGreen.opacity(0.75) : .clear, radius: 2.5)
                        .position(
                            x: 24.0 + arcR * CGFloat(cos(rad)),
                            y: 25.0 + arcR * CGFloat(sin(rad))
                        )
                }

                Button(action: onToggleMute) {
                    Group {
                        if useMARCLogo,
                           let nsImg = Bundle.main.image(forResource: NSImage.Name(isMuted ? "MARC-MenuBar-Muted" : "MARC-MenuBar")) {
                            Image(nsImage: nsImg)
                                .renderingMode(.template)
                                .resizable()
                                .aspectRatio(contentMode: .fit)
                                .frame(width: 13, height: 13)
                        } else {
                            Image(systemName: isMuted ? mutedIcon : icon)
                                .font(.system(size: 11, weight: .semibold))
                        }
                    }
                    .foregroundStyle(isMuted || !isInteractive ? Color.secondary : Color.primary)
                    .frame(width: 24, height: 24)
                    .background(
                        Circle()
                            .fill(isMuted || !isInteractive ? Color.primary.opacity(0.08) : accentColor.opacity(0.18))
                    )
                }
                .buttonStyle(.plain)
                .disabled(!isInteractive)
                .position(x: 24, y: 25)
                .help(isLocked ? "Switch to Custom to edit individually" : (isMuted ? "Unmute \(title)" : "Mute \(title)"))
            }
            .frame(width: 48, height: 38)

            // Fixed-height bottom device name + capability label so every slider aligns identically
            VStack(spacing: 1) {
                Text(title)
                    .font(.system(size: 10.5, weight: .semibold))
                    .foregroundStyle(isAvailable ? .primary : .secondary)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)

                if let subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.system(size: 9, weight: .medium))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }
            }
            .frame(height: 38, alignment: .top)
        }
        .opacity(isLocked ? 0.85 : 1.0)
        .onHover { hovering in
            isHovering = hovering
        }
    }

    private var statusText: String {
        if !isAvailable { return "Offline" }
        if isMuted { return "Muted" }
        return "\(Int(round(value * 100)))%"
    }
}
