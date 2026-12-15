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
