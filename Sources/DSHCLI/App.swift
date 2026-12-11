import SwiftUI
import AppKit
import Combine

final class AppDelegate: NSObject, NSApplicationDelegate, NSPopoverDelegate, NSMenuDelegate {
    private var statusItem: NSStatusItem!
    private let popover = NSPopover()
    /// Lazy: the 9 ms path resolve must not sit between launch and the first menu-bar commit.
    private lazy var manager = ServiceManager()
    private var pendingHosting: NSViewController?
    private var hoverProxy: HoverProxy?
    private var outsideMonitor: Any?
    private var sizeCancellable: AnyCancellable?
    private var autoOpenAttempts = 0

    func applicationDidFinishLaunching(_ notification: Notification) {
        // One icon only: a second instance (login agent plus manual open, or a stale loaded job)
        // exits silently before it creates a status item or touches the service.
        let me = ProcessInfo.processInfo.processIdentifier
        let dup = NSRunningApplication.runningApplications(withBundleIdentifier: Bundle.main.bundleIdentifier ?? "")
            .contains { !$0.isTerminated && $0.processIdentifier != me }
        if dup { NSApp.terminate(nil); return }
        NSApp.setActivationPolicy(.accessory)

        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)
        if let button = statusItem.button {
            if let whale = Bundle.main.image(forResource: "dsh-whale") {
                whale.isTemplate = true // follows the menu bar's light/dark appearance
                whale.size = NSSize(width: 18, height: 18)
                button.image = whale
            } else {
                button.image = NSImage(systemSymbolName: "chevron.left.forwardslash.chevron.right", accessibilityDescription: "DSH web")
            }
            // Both buttons reach `statusItemClicked`; the event type picks panel (left) or menu (right).
            // A menu assigned to `button.menu` is not shown on right click on macOS 12, so the menu is popped explicitly.
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            // Hover pre-builds the panel so the click only pays popover.show (~1 ms), not the
            // 15–19 ms hosting init + first layout. Released on exit if the click never came.
            let proxy = HoverProxy()
            proxy.entered = { [weak self] in self?.prewarmPanel() }
            proxy.exited = { [weak self] in
                guard let self = self, !self.popover.isShown else { return }
                self.pendingHosting = nil
            }
            hoverProxy = proxy
            button.addTrackingArea(NSTrackingArea(rect: button.bounds, options: [.mouseEnteredAndExited, .activeAlways], owner: proxy, userInfo: nil))
        }
        statusItem.button?.target = self
        statusItem.button?.action = #selector(statusItemClicked)

        popover.behavior = .transient
        popover.delegate = self

        // ⌘Q while the panel has focus → quit, which stops the service (applicationShouldTerminate).
        NSEvent.addLocalMonitorForEvents(matching: .keyDown) { event in
            if event.modifierFlags.contains(.command), event.charactersIgnoringModifiers == "q" {
                NSApp.terminate(nil)
                return nil
            }
            return event
        }

        // Next runloop tick: the status item is already committed to the menu bar by then.
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            self.popover.contentSize = NSSize(width: PanelView.width, height: PanelView.height(for: self.manager.state))
            self.sizeCancellable = self.manager.$state
                .receive(on: RunLoop.main)
                .sink { [weak self] state in
                    guard let self = self else { return }
                    let h = PanelView.height(for: state)
                    if self.popover.contentSize.height != h {
                        self.popover.contentSize = NSSize(width: PanelView.width, height: h)
                    }
                }

            AutoLaunch.repair(appPath: Bundle.main.bundlePath)

            // Fixed behaviour: the service starts with the app.
            self.manager.start()
            // Fixed behaviour: the panel opens on launch. The menu bar is hidden while another app's
            // full-screen Space is frontmost, so retry briefly until the panel can actually appear.
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
                self?.autoOpen()
            }
        }
    }

    private func prewarmPanel() {
        guard pendingHosting == nil, !popover.isShown else { return }
        let host = NSHostingController(rootView: PanelView().environmentObject(manager))
        host.view.layoutSubtreeIfNeeded() // pay the first layout here, off the click path
        pendingHosting = host
    }

    // MARK: menu bar icon: left click = panel, right click = context menu

    @objc private func statusItemClicked() {
        let type = NSApp.currentEvent?.type
        if type == .rightMouseUp || type == .rightMouseDown {
            showContextMenu()
        } else {
            togglePopover()
        }
    }

    /// Right click: the menu hangs just below the menu bar's bottom edge, under the status item.
    ///
    /// The vertical anchor is the screen's `visibleFrame.maxY` (the menu bar's bottom edge), not the
    /// status item window: while the menu bar is auto-hidden (another app's full-screen Space), the
    /// system parks that window above the screen, and a menu anchored there is pulled back to the
    /// very top of the screen, covering the bar and the icon.
    ///
    /// popUp(positioning: nil) lands the panel top ~5pt ABOVE the given point, so anchoring exactly
    /// at the bar bottom made the menu ride 4pt into the bar. −6pt puts the panel top 1pt below the
    /// bar edge (measured: cg Y=26 with bar bottom 25), matching native tray menus.
    private func showContextMenu() {
        guard let button = statusItem.button, let window = button.window else { return }
        let itemFrame = window.convertToScreen(button.convert(button.bounds, to: nil))
        let mouse = NSEvent.mouseLocation
        let screen = NSScreen.screens.first { NSMouseInRect(mouse, $0.frame, false) } ?? NSScreen.main ?? NSScreen.screens.first
        let anchor = NSPoint(x: itemFrame.minX, y: (screen?.visibleFrame.maxY ?? itemFrame.minY) - 6)
        contextMenu.popUp(positioning: nil, at: anchor, in: nil)
    }

    /// A popover can be "shown" but ordered out (menu bar hidden by a full-screen Space).
    private func popoverIsOnScreen() -> Bool {
        guard let window = popover.contentViewController?.view.window else { return false }
        let list = CGWindowListCopyWindowInfo([.optionOnScreenOnly], kCGNullWindowID) as? [[String: Any]] ?? []
        return list.contains { ($0[kCGWindowNumber as String] as? Int) == window.windowNumber }
    }

    private func togglePopover() {
        if popover.isShown, popoverIsOnScreen() {
            popover.performClose(nil)
            return
        }
        popover.close() // drop an invisible one before showing a fresh panel
        showPopover()
    }

    private func autoOpen() {
        guard autoOpenAttempts < 12 else { return }
        autoOpenAttempts += 1
        if popover.isShown, !popoverIsOnScreen() { popover.close() }
        if !popover.isShown { showPopover() }
        if !popoverIsOnScreen() {
            DispatchQueue.main.asyncAfter(deadline: .now() + 1) { [weak self] in self?.autoOpen() }
        }
    }

    private func showPopover() {
        guard let button = statusItem.button, !popover.isShown else { return }
        // Rebuilt per show unless hover pre-built it: while closed the SwiftUI/CA graph is released.
        if popover.contentViewController == nil {
            popover.contentViewController = pendingHosting ?? NSHostingController(rootView: PanelView().environmentObject(manager))
            pendingHosting = nil
        }
        NSApp.activate(ignoringOtherApps: true)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
        outsideMonitor = NSEvent.addGlobalMonitorForEvents(matching: [.leftMouseDown, .rightMouseDown]) { [weak self] _ in
            self?.popover.performClose(nil)
        }
    }

    func popoverDidClose(_ notification: Notification) {
        if let monitor = outsideMonitor {
            NSEvent.removeMonitor(monitor)
            outsideMonitor = nil
        }
        popover.contentViewController = nil
        pendingHosting = nil
        PanelView.pulseConnect?.cancel()
        PanelView.pulseConnect = nil
    }

    func popoverDidShow(_ notification: Notification) {
        PanelView.pulseConnect = PanelView.pulseClock.connect()
    }

    /// 开机自启 · 退出. The check mark is refreshed each time the menu opens.
    /// 更新 lives on the panel only, where the stage text is visible.
    private lazy var contextMenu: NSMenu = {
        let menu = NSMenu()
        menu.delegate = self
        menu.items = [
            NSMenuItem(title: "开机自启", action: #selector(toggleLaunchAtLogin), keyEquivalent: ""),
            .separator(),
            NSMenuItem(title: "退出", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q"),
        ]
        menu.items[0].target = self
        // 退出 keeps target nil: terminate: lives on NSApplication, and a nil target lets the
        // responder chain reach it (a self target here fails validation and greys the item out).
        return menu
    }()

    func menuWillOpen(_ menu: NSMenu) {
        menu.items[0].state = AutoLaunch.isEnabled() ? .on : .off
        popover.performClose(nil)
    }

    @objc private func toggleLaunchAtLogin() {
        _ = AutoLaunch.setEnabled(!AutoLaunch.isEnabled(), appPath: Bundle.main.bundlePath)
    }

    private var quitConfirmed = false

    /// Fixed behaviour: quitting the app stops the service first. While the service runs, the first
    /// ⌘Q / 退出 asks for confirmation (as Chrome does); idle quits at once.
    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if manager.state == .idle { return .terminateNow }
        popover.performClose(nil)
        if quitConfirmed {
            // stop on a background queue, then terminate from the main queue
            DispatchQueue.global(qos: .userInitiated).async { [manager] in
                manager.stopBlocking()
                DispatchQueue.main.async { NSApp.terminate(nil) }
            }
            return .terminateCancel
        }
        guard NSApp.modalWindow == nil else { return .terminateCancel }
        let name = Bundle.main.infoDictionary?["CFBundleDisplayName"] as? String ?? "DSH CLI"
        let alert = NSAlert()
        alert.messageText = "退出 \(name)？"
        alert.informativeText = "退出后，本机的 dsh web 服务会一并停止，正在进行的会话会断开。"
        alert.alertStyle = .warning
        alert.addButton(withTitle: "取消")
        alert.addButton(withTitle: "退出")
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.async { [weak self] in
            guard let self = self else { return }
            if alert.runModal() == .alertSecondButtonReturn {
                self.quitConfirmed = true
                NSApp.terminate(nil)
            }
        }
        return .terminateCancel
    }
}

// MARK: - controls

/// Tracking-area owner for the status button: the window sends mouseEntered/Exited to the owner,
/// which need not be a view. Keeps the hover callbacks out of the delegate's responder surface.
final class HoverProxy: NSObject {
    var entered: () -> Void = {}
    var exited: () -> Void = {}
    // Explicit selectors: a fresh Swift declaration of mouseEntered(with:) would export
    // mouseEnteredWithEvent:, which the tracking-rect owner check does not recognize.
    @objc(mouseEntered:) func mouseEntered(with event: NSEvent) { entered() }
    @objc(mouseExited:) func mouseExited(with event: NSEvent) { exited() }
}

/// Icon + caption button. Enabled: tinted (filled) or neutral outline; disabled: flat gray.
struct PillButton: View {
    let title: String
    let system: String
    let tint: Color
    var filled = true
    var disabled = false
    let action: () -> Void

    @State private var hovered = false

    var body: some View {
        Button(action: action) {
            Label(title, systemImage: system)
                .font(.system(size: 12, weight: .medium))
                .labelStyle(CompactLabelStyle())
                .lineLimit(1)
                .frame(maxWidth: .infinity)
                .frame(height: 20)
                .foregroundColor(filled && !disabled ? .white : .primary)
                .background(
                    RoundedRectangle(cornerRadius: 5, style: .continuous)
                        .fill(fill)
                )
        }
        .buttonStyle(PressStyle())
        .onHover { hovered = $0 }
        .disabled(disabled)
        .opacity(disabled ? 0.5 : 1)
        .animation(.easeOut(duration: 0.12), value: hovered)
        .help(title)
    }

    private var fill: Color {
        let neutral = Color(nsColor: .quaternaryLabelColor)
        if filled { return disabled ? neutral.opacity(0.25) : tint.opacity(hovered ? 0.85 : 1) }
        return neutral.opacity(hovered ? 0.8 : 0.45)
    }
}

struct CompactLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 3) {
            configuration.icon
            configuration.title
        }
    }
}

/// Pressed feedback for plain buttons: slight shrink and fade.
struct PressStyle: ButtonStyle {
    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .scaleEffect(configuration.isPressed ? 0.96 : 1)
            .opacity(configuration.isPressed ? 0.75 : 1)
            .animation(.easeOut(duration: 0.1), value: configuration.isPressed)
    }
}

// MARK: - panel

struct PanelView: View {
    static let width: CGFloat = 224

    /// Padding 9 · status row 16 · gap 5 · one button row 20 · padding 9.
    static let baseHeight: CGFloat = 9 + 16 + 5 + 20 + 9

    /// Panel height for a state: the upgrade stage and the failure reason add lines under the buttons.
    static func height(for state: ServiceState) -> CGFloat {
        var h = baseHeight
        if case .upgrading = state { h += 4 + 12 }
        if case .failed(_, let detail) = state {
            h += 4 + CGFloat(min(3, detail.split(separator: "\n", omittingEmptySubsequences: false).count)) * 12
        }
        return h
    }

    @EnvironmentObject var m: ServiceManager
    @State private var dotHovered = false
    @State private var pulse = false
    /// One shared clock, connected only while the popover is on screen (popoverDidShow/DidClose):
    /// a closed panel must not wake the main runloop 1.25×/s.
    static let pulseClock = Timer.publish(every: 0.8, on: .main, in: .common)
    static var pulseConnect: (any Cancellable)?

    private var clickable: Bool { m.state == .running }

    var statusColor: Color {
        switch m.state {
        case .running: return Color(nsColor: .systemGreen)
        case .starting, .restarting, .stopping, .upgrading: return Color(nsColor: .systemOrange)
        case .failed: return Color(nsColor: .systemRed)
        case .idle: return Color(nsColor: .systemGray)
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 6) {
                statusDot
                Text(verbatim: m.state.label)
                    .font(.system(size: 12, weight: .semibold))
                    .lineLimit(1)
                Spacer(minLength: 4)
                trailingText
            }
            .frame(height: 16)
            controlRow
            if case .upgrading(let stage) = m.state {
                Text(verbatim: stage)
                    .font(.system(size: 10))
                    .foregroundColor(.secondary)
                    .lineLimit(1)
                    .truncationMode(.tail)
                    .padding(.top, 4)
                    .frame(height: 16, alignment: .topLeading)
            }
            if case .failed(_, let detail) = m.state {
                Text(verbatim: detail)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundColor(Color(nsColor: .systemRed))
                    .lineLimit(3)
                    .padding(.top, 4)
                    .frame(maxWidth: .infinity, alignment: .topLeading)
            }
        }
        .padding(9)
        .frame(width: Self.width, height: Self.height(for: m.state), alignment: .topLeading)
        .onReceive(Self.pulseClock) { _ in if m.state.busy { pulse.toggle() } }
    }

    /// Status dot. Green (running) is a link to the Web UI: hover ring + pointing hand; other states are static.
    private var statusDot: some View {
        ZStack {
            if dotHovered && clickable {
                Circle().strokeBorder(Color.accentColor.opacity(0.6), lineWidth: 1.5)
                    .frame(width: 16, height: 16)
            }
            Circle()
                .fill(statusColor)
                .frame(width: 10, height: 10)
                .opacity(m.state.busy && pulse ? 0.35 : 1)
                .animation(.easeInOut(duration: 0.8), value: pulse)
        }
        .frame(width: 16, height: 16)
        .contentShape(Rectangle())
        .onTapGesture { if clickable { m.openWebUI() } }
        .onHover { over in
            dotHovered = over
            if clickable {
                if over { NSCursor.pointingHand.push() } else { NSCursor.pop() }
            }
        }
        .help(helpText)
    }

    private var helpText: String {
        if case .failed(_, let detail) = m.state { return detail }
        return clickable ? "打开 Web UI" : ""
    }

    /// Address at the right; hidden while upgrading (the stage gets its own line under the buttons).
    @ViewBuilder
    private var trailingText: some View {
        switch m.state {
        case .upgrading:
            EmptyView()
        default:
            Text(verbatim: "127.0.0.1:\(ServiceManager.port)")
                .font(.system(size: 10, design: .monospaced))
                .foregroundColor(clickable ? Color.accentColor : .secondary)
                .lineLimit(1)
                .onTapGesture { if clickable { m.openWebUI() } }
                .help(clickable ? "打开 Web UI" : "")
        }
    }

    /// 启动 · 停止 · 重启 · 更新 in one row; a busy state locks all four.
    private var controlRow: some View {
        HStack(spacing: 5) {
            PillButton(title: "启动", system: "play.fill", tint: Color(nsColor: .systemGreen),
                       disabled: m.state.busy || m.state == .running, action: { m.start() })
            PillButton(title: "停止", system: "stop.fill", tint: Color(nsColor: .systemRed),
                       disabled: m.state.busy || m.state == .idle, action: { m.stop() })
            PillButton(title: "重启", system: "arrow.triangle.2.circlepath", tint: .accentColor, filled: false,
                       disabled: m.state.busy || m.state != .running, action: { m.restart() })
            PillButton(title: "更新", system: "arrow.up.circle", tint: .accentColor, filled: false,
                       disabled: m.state.busy, action: { Upgrader(manager: m).upgrade() })
        }
    }
}

@main
struct DSHCLIApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var delegate

    var body: some Scene {
        Settings { EmptyView() }
    }
}
