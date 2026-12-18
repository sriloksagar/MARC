import AppKit
import SwiftUI
import Combine
import CoreText
import MARCCore

@main
struct MARCApplication {
    static func main() {
        let app = NSApplication.shared
        let delegate = AppDelegate()
        app.delegate = delegate
        app.setActivationPolicy(.accessory)
        app.run()
    }
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate {
    private var statusItem: NSStatusItem!
    private var popover: NSPopover!
    private var appState: AppState!
    private var cancellables = Set<AnyCancellable>()
    private var globalClickMonitor: Any?

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)
        registerBundledFonts()

        appState = AppState()
        HotkeyManager.shared.configure(appState: appState)

        setupStatusItem()
        setupPopover()
        observeStateForMenuBarIcon()
    }

    private func registerBundledFonts() {
        guard let fontsDir = Bundle.main.resourceURL?.appendingPathComponent("Fonts"),
              let items = try? FileManager.default.contentsOfDirectory(at: fontsDir, includingPropertiesForKeys: nil) else {
            return
        }
        for url in items where ["ttf", "otf"].contains(url.pathExtension.lowercased()) {
            CTFontManagerRegisterFontsForURL(url as CFURL, .process, nil)
        }
    }

    private func setupStatusItem() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        guard let button = statusItem.button else { return }
        button.target = self
        button.action = #selector(handleStatusBarClick(_:))
        button.sendAction(on: [.leftMouseUp, .rightMouseUp])
        updateStatusBarButton()
    }

    private func setupPopover() {
        popover = NSPopover()
        popover.behavior = .transient
        popover.animates = true
        popover.delegate = self
        popover.contentSize = NSSize(width: appState.popoverSize.width, height: appState.popoverSize.height)
        popover.contentViewController = NSHostingController(rootView: MenuBarPopoverView(state: appState))
    }

    private func observeStateForMenuBarIcon() {
        appState.$combinedVolume
            .combineLatest(appState.$combinedMuted)
            .receive(on: RunLoop.main)
            .sink { [weak self] _, _ in
                self?.updateStatusBarButton()
            }
            .store(in: &cancellables)

        appState.$popoverSize
            .receive(on: RunLoop.main)
            .sink { [weak self] size in
                self?.popover?.contentSize = NSSize(width: size.width, height: size.height)
            }
            .store(in: &cancellables)
    }

    private func updateStatusBarButton() {
        guard let button = statusItem.button else { return }
        let pct = Int(round(appState.combinedVolume * 100))
        let isSilent = appState.combinedMuted || pct == 0
        let customName = isSilent ? "MARC-MenuBar-Muted" : "MARC-MenuBar"

        let img: NSImage
        if let custom = Bundle.main.image(forResource: NSImage.Name(customName)) {
            let targetHeight: CGFloat = 14.0
            let aspect = custom.size.height > 0 ? (custom.size.width / custom.size.height) : (46.0 / 18.0)
            custom.isTemplate = true
            custom.size = NSSize(width: round(targetHeight * aspect * 10) / 10, height: targetHeight)
            img = custom
        } else {
            img = renderFallbackMARCMenuBarImage(muted: isSilent)
        }

        button.image = img
        button.imagePosition = .imageLeading
        button.title = appState.combinedMuted ? " Mute" : " \(pct)%"
        button.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
    }

    private func renderFallbackMARCMenuBarImage(muted: Bool) -> NSImage {
        let size = NSSize(width: 38, height: 15)
        let image = NSImage(size: size, flipped: false) { rect in
            let font = NSFont(name: "Montserrat-BoldItalic", size: 11.5)
                ?? NSFont.boldSystemFont(ofSize: 11.5)
            let attrs: [NSAttributedString.Key: Any] = [
                .font: font,
                .foregroundColor: NSColor.black.withAlphaComponent(muted ? 0.42 : 1.0)
            ]
            let str = NSAttributedString(string: "MARC", attributes: attrs)
            let strSize = str.size()
            let pt = NSPoint(
                x: (rect.width - strSize.width) / 2.0,
                y: (rect.height - strSize.height) / 2.0
            )
            str.draw(at: pt)
            return true
        }
        image.isTemplate = true
        return image
    }

    @objc private func handleStatusBarClick(_ sender: NSStatusBarButton) {
        if let event = NSApp.currentEvent, event.type == .rightMouseUp {
            showContextMenu(from: sender)
            return
        }
        togglePopover(sender)
    }

    private func togglePopover(_ sender: NSStatusBarButton) {
        if popover.isShown {
            closePopover()
        } else {
            let activeScreen = sender.window?.screen ?? NSScreen.main ?? NSScreen.screens.first
            appState.updatePopoverSize(for: activeScreen)
            popover.contentSize = NSSize(width: appState.popoverSize.width, height: appState.popoverSize.height)
            appState.setPopoverOpen(true)
            NSApp.activate(ignoringOtherApps: true)
            popover.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
            popover.contentViewController?.view.window?.makeKey()
            installGlobalClickMonitor()
        }
    }

    private func closePopover() {
        popover.performClose(nil)
        appState.setPopoverOpen(false)
        removeGlobalClickMonitor()
    }

    func popoverDidClose(_ notification: Notification) {
        appState.setPopoverOpen(false)
        removeGlobalClickMonitor()
    }

    private func installGlobalClickMonitor() {
        removeGlobalClickMonitor()
        globalClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            Task { @MainActor in
                if self?.popover.isShown == true {
                    self?.closePopover()
                }
            }
        }
    }

    private func removeGlobalClickMonitor() {
        if let mon = globalClickMonitor {
            NSEvent.removeMonitor(mon)
            globalClickMonitor = nil
        }
    }

    private func showContextMenu(from button: NSStatusBarButton) {
        let menu = NSMenu()
        menu.addItem(withTitle: "Refresh Audio & BenQ Monitor", action: #selector(refreshAction), keyEquivalent: "r")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Mute / Unmute Combined", action: #selector(toggleMuteAction), keyEquivalent: "m")
        menu.addItem(.separator())
        menu.addItem(withTitle: "Quit MARC", action: #selector(quitAction), keyEquivalent: "q")
        for item in menu.items {
            item.target = self
        }
        statusItem.menu = menu
        statusItem.button?.performClick(nil)
        statusItem.menu = nil
    }

    @objc private func refreshAction() {
        appState.refreshAll(probeDDC: true)
    }

    @objc private func toggleMuteAction() {
        appState.performShortcutAction(.combinedMute, showHUDFeedback: true)
    }

    @objc private func quitAction() {
        NSApp.terminate(nil)
    }
}
