import AppKit
import SwiftUI

private struct VolumeHUDView: View {
    let title: String
    let volume: Double
    let muted: Bool
    let icon: String

    var body: some View {
        HStack(spacing: 12) {
            Group {
                if title.hasPrefix("Combined"),
                   let nsImg = Bundle.main.image(forResource: NSImage.Name(muted ? "MARC-MenuBar-Muted" : "MARC-MenuBar")) {
                    Image(nsImage: nsImg)
                        .renderingMode(.template)
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                        .frame(width: 20, height: 20)
                } else {
                    Image(systemName: icon)
                        .font(.system(size: 18, weight: .semibold))
                }
            }
            .foregroundStyle(muted ? .secondary : .primary)
            .frame(width: 24)

            VStack(alignment: .leading, spacing: 5) {
                HStack {
                    Text(title)
                        .font(.system(size: 12, weight: .semibold))
                        .foregroundStyle(.primary)
                    Spacer()
                    Text(muted ? "Muted" : "\(Int(round(volume * 100)))%")
                        .font(.system(size: 11, weight: .medium, design: .rounded).monospacedDigit())
                        .foregroundStyle(.secondary)
                }

                GeometryReader { geo in
                    ZStack(alignment: .leading) {
                        Capsule()
                            .fill(Color.primary.opacity(0.14))
                        Capsule()
                            .fill(muted ? Color.secondary.opacity(0.45) : Color.accentColor)
                            .frame(width: max(4, geo.size.width * (muted ? 0 : CGFloat(min(max(volume, 0), 1)))))
                    }
                }
                .frame(height: 7)
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
        .frame(width: 250)
        .background(.ultraThickMaterial, in: RoundedRectangle(cornerRadius: 16, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 16, style: .continuous)
                .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
        )
        .shadow(color: .black.opacity(0.22), radius: 14, y: 6)
        .padding(8)
    }
}

@MainActor
public final class VolumeHUDPanel {
    public static let shared = VolumeHUDPanel()

    private var panel: NSPanel?
    private var hideWorkItem: DispatchWorkItem?

    private init() {}

    public func show(title: String, volume: Double, muted: Bool, icon: String) {
        let contentView = NSHostingView(rootView: VolumeHUDView(
            title: title,
            volume: volume,
            muted: muted,
            icon: icon
        ))
        let size = contentView.fittingSize

        let p: NSPanel
        if let existing = panel {
            p = existing
            p.contentView = contentView
        } else {
            p = NSPanel(
                contentRect: NSRect(origin: .zero, size: size),
                styleMask: [.borderless, .nonactivatingPanel],
                backing: .buffered,
                defer: false
            )
            p.isFloatingPanel = true
            p.level = .statusBar
            p.backgroundColor = .clear
            p.isOpaque = false
            p.hasShadow = false
            p.ignoresMouseEvents = true
            p.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
            p.contentView = contentView
            panel = p
        }

        if let screen = NSScreen.main ?? NSScreen.screens.first {
            let visible = screen.visibleFrame
            let x = visible.midX - size.width / 2
            let y = visible.minY + 84
            p.setFrame(NSRect(x: x, y: y, width: size.width, height: size.height), display: true)
        }

        p.alphaValue = 1.0
        p.orderFrontRegardless()

        hideWorkItem?.cancel()
        let item = DispatchWorkItem { [weak self] in
            guard let self, let panel = self.panel else { return }
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.25
                panel.animator().alphaValue = 0.0
            } completionHandler: {
                Task { @MainActor in
                    if panel.alphaValue <= 0.01 {
                        panel.orderOut(nil)
                    }
                }
            }
        }
        hideWorkItem = item
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.25, execute: item)
    }
}
