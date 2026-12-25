/*
Copyright The k3sm Authors.

Licensed under the Apache License, Version 2.0 (the "License");
you may not use this file except in compliance with the License.
You may obtain a copy of the License at

    http://www.apache.org/licenses/LICENSE-2.0

Unless required by applicable law or agreed to in writing, software
distributed under the License is distributed on an "AS IS" BASIS,
WITHOUT WARRANTIES OR CONDITIONS OF ANY KIND, either express or implied.
See the License for the specific language governing permissions and
limitations under the License.
*/

import AppKit
import Combine
import K3smStatus
import SwiftUI

/// MainWindowController owns the console window. While it (or Settings) is
/// open the app is a regular app (Dock icon, app menu, Command-Tab); when
/// both are closed the app returns to an accessory with only the status
/// item (`AppActivation`). The window's frame and its screen are saved on
/// every move, resize and close, and the next open (in this launch or a
/// later one) puts it back through `WindowFrame.restore`.
@MainActor
final class MainWindowController: NSObject, NSWindowDelegate {
    private let model: AppModel
    private var window: NSWindow?
    private var dockFlap: AnyCancellable?
    /// The Delete key monitor, for the selected row's delete action.
    private var deleteKeys: Any?
    /// The observers of the app being hidden or shown, for the Images pause.
    private var appVisibility: [NSObjectProtocol]?
    /// The inspector being shown, for growing a window too narrow for it.
    private var minimumGrow: AnyCancellable?

    init(model: AppModel) {
        self.model = model
    }

    /// The console window, nil until it is first shown.
    var consoleWindow: NSWindow? { window }

    /// Shows the window, creating it on first use, and refreshes the model.
    func show() {
        let window = self.window ?? makeWindow()
        self.window = window
        AppActivation.opened(.console)
        window.makeKeyAndOrderFront(nil)
        window.placeStandardButtons()
        NSApp.activate()
        // While the console is on screen, the Dock icon is drawn here: its
        // own tile, still, with the mark flapping on it at the wordmark's
        // angle. While nothing is installed (`Screen.firstRun`, the set-up flow
        // in the content pane) the Dock keeps the bundle icon. A
        // frame that fails to render leaves the last good one in place.
        // With the Dock animation turned off in Settings the mark stays flat.
        let dockAngle = model.flap.$angle.combineLatest(PreferencesStore.shared.$dockAnimation).map { $1 ? $0 : 0 }
        dockFlap = model.$screen.combineLatest(dockAngle.removeDuplicates()).sink { screen, angle in
            MainActor.assumeIsolated {
                let consoleShown = screen == .status
                let image = consoleShown ? DockIcon.image(angle: angle) : nil
                switch DockFrame.decide(consoleShown: consoleShown, rendered: image != nil) {
                case .bundleIcon: NSApp.applicationIconImage = nil
                case .newFrame: NSApp.applicationIconImage = image
                case .keepLast: break
                }
            }
        }
        if model.screen == .status {
            model.startTabs()
            model.startReportPolling()
            model.flap.start()
        }
        model.setWindowVisible(true)
        syncImagesPause()
        if appVisibility == nil {
            appVisibility = [NSApplication.didHideNotification, NSApplication.didUnhideNotification].map { name in
                NotificationCenter.default.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                    MainActor.assumeIsolated { self?.syncImagesPause() }
                }
            }
        }
        Task { await model.refresh() }
    }

    /// The console polls (its tabs' lists and the full report) only while the
    /// window is on screen: stop both here, not only from the view's
    /// onDisappear, which an ordered-out window may never deliver.
    func windowWillClose(_ notification: Notification) {
        saveFrame()
        // The Dock subscription goes first, so stopping the flap does not
        // render one last frame that is thrown away a line later.
        dockFlap = nil
        // A tour still running ends with the window, so the layout it changed
        // is put back and its key monitor goes.
        model.tour.end()
        model.stopTabs()
        model.stopReportPolling()
        model.setWindowVisible(false)
        model.setImagesPaused(false)
        model.flap.stop()
        NSApp.applicationIconImage = nil
        AppActivation.closed(.console)
    }

    /// The Images tab's timed reads follow whether the window can be seen:
    /// minimized, ordered out or with the app hidden they are held. The same
    /// test as the flap's (`occlusionState` is unreliable here), run on each
    /// change that can alter it.
    func syncImagesPause() {
        guard let window else { return }
        let seen = window.isVisible && !window.isMiniaturized && !NSApp.isHidden
        model.setImagesPaused(!seen)
    }

    func windowDidMiniaturize(_ notification: Notification) { syncImagesPause() }
    func windowDidDeminiaturize(_ notification: Notification) { syncImagesPause() }
    func windowDidChangeOcclusionState(_ notification: Notification) { syncImagesPause() }

    func windowDidMove(_ notification: Notification) {
        saveFrame()
    }

    func windowDidResize(_ notification: Notification) {
        window?.placeStandardButtons()
        saveFrame()
    }

    /// A minimum raised while the window was full screen did not grow it
    /// (`WindowFrame.growRuns`); grow it now that it has its own frame back.
    func windowDidExitFullScreen(_ notification: Notification) {
        guard let window else { return }
        window.placeStandardButtons()
        let size = WindowFrame.Size(width: window.frame.width, height: window.frame.height)
        if WindowFrame.growsOnLeavingFullScreen(frame: size, minimum: minimum()) {
            growToMinimum()
        }
    }

    /// Records the window's frame and its screen in the user defaults. A
    /// window on no screen (fully off every display) records nothing.
    private func saveFrame() {
        guard let window, let screen = window.screen else { return }
        let f = window.frame
        let saved = WindowFrame.Saved(
            frame: WindowFrame.Rect(x: f.origin.x, y: f.origin.y, width: f.width, height: f.height),
            screen: screen.k3smIdentity)
        UserDefaults.standard.set(saved.defaultsValue, forKey: WindowFrame.key)
    }

    /// Puts the saved frame back, clamped onto a connected screen and never
    /// below the console's minimum. When nothing is saved the window opens at
    /// its natural size (`WindowFrame.natural`, at which nothing scrolls) as
    /// far as the main screen holds it, centred there
    /// (`WindowFrame.firstFrame`), or is centred by AppKit when there is no
    /// screen. The minimum counts a shown inspector even while the strip is
    /// hidden (`WindowFrame.inspectorCountsAtPlacement`): the pane starts as
    /// checking, and the tabs showing afterwards must not grow the window.
    private func placeWindow(_ window: NSWindow, saved: WindowFrame.Saved?) {
        let inspector = WindowFrame.inspectorCountsAtPlacement(inspectorShown: model.inspectorShown)
        let minimum = minimum(inspector: inspector)
        let natural = WindowFrame.natural(model.consoleMinimumInputs, inspectorOverride: inspector)
        let screens = NSScreen.k3smScreens()
        let restored = WindowFrame.restore(saved: saved, screens: screens, minimum: minimum)
        guard let frame = restored ?? screens.first.map({
            WindowFrame.firstFrame(minimum: minimum, natural: natural, visible: $0.visible)
        }) else {
            window.center()
            return
        }
        window.setFrame(NSRect(x: frame.x, y: frame.y, width: frame.width, height: frame.height), display: false)
    }

    /// The console's minimum size as `ConsoleView` lays it out, from the
    /// same inputs (`AppModel.consoleMinimumInputs`, `WindowFrame.minimum`):
    /// the inspector counts only while it is drawn
    /// (`WindowFrame.inspectorDrawn`), so not while the set-up flow fills
    /// the content pane. `inspector` overrides that, for the placement.
    private func minimum(inspector: Bool? = nil) -> WindowFrame.Size {
        WindowFrame.minimum(model.consoleMinimumInputs, inspectorOverride: inspector)
    }

    /// The inspector coming to be drawn or the panel shown again raises the
    /// window's minimum, and the content's minimum alone does not widen a
    /// window already on screen: a window narrower than the new minimum grows
    /// to it (`WindowFrame.grown`), kept on its screen, so no pane is squeezed
    /// below its own minimum.
    private func growToMinimum() {
        guard let window else { return }
        guard WindowFrame.growRuns(fullScreen: window.styleMask.contains(.fullScreen),
                                   zoomed: window.isZoomed) else { return }
        let f = window.frame
        let frame = WindowFrame.Rect(x: f.origin.x, y: f.origin.y, width: f.width, height: f.height)
        let visible = window.screen.map { screen -> WindowFrame.Rect in
            let v = screen.visibleFrame
            return WindowFrame.Rect(x: v.origin.x, y: v.origin.y, width: v.width, height: v.height)
        }
        let grown = WindowFrame.grown(frame, minimum: minimum(), visible: visible)
        guard grown != frame else { return }
        window.setFrame(NSRect(x: grown.x, y: grown.y, width: grown.width, height: grown.height), display: true)
    }

    private func makeWindow() -> NSWindow {
        // Read before the window exists: the hosting controller's first
        // sizing resizes the window, and that resize must not overwrite it.
        let saved = WindowFrame.Saved(defaultsValue: UserDefaults.standard.object(forKey: WindowFrame.key))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 560, height: 460),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "k3sm"
        window.isReleasedWhenClosed = false
        window.contentViewController = NSHostingController(rootView: MainView(model: model))
        // The flap asks this when a beat comes due: miniaturized, ordered
        // out or with the app hidden, the window is not visible and the
        // beat is skipped. occlusionState is not used: on macOS 26 it does
        // not report .visible for this window even while it is on screen.
        model.flap.windowVisible = { [weak self] in
            guard let window = self?.window else { return false }
            return window.isVisible && !window.isMiniaturized && !NSApp.isHidden
        }
        window.setConsoleChrome(model.pane.titleBar)
        // Nothing takes the keyboard focus as the window opens: AppKit would
        // otherwise hand it to the first text field, the strip's search.
        window.initialFirstResponder = window.contentView
        // Delete or Forward Delete on this window asks for the selected row's
        // delete action behind the console's confirmation, unless text
        // is being edited, a sheet is up or the tour runs (`DeleteKey`); a
        // row with no such action leaves the key alone.
        deleteKeys = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self, weak window] event in
            let code = event.keyCode
            let modified = !event.modifierFlags.intersection([.command, .option, .control]).isEmpty
            let consumed = MainActor.assumeIsolated { () -> Bool in
                guard let self, let window, event.window === window,
                      DeleteKey.matches(code: code, commandOptionOrControl: modified,
                                        editingText: window.firstResponder is NSText,
                                        sheetShown: window.attachedSheet != nil,
                                        tourShown: self.model.tour.step != nil) else { return false }
                return self.model.deleteKey()
            }
            return consumed ? nil : event
        }
        // The window buttons sit where the transparent title bar put them;
        // the strip clears them while the panel is hidden. The style mask
        // lays them out before any frame is set, so they are measured first
        // and the placement's minimum counts the measured edge, not the
        // fallback.
        window.layoutIfNeeded()
        window.placeStandardButtons()
        model.windowButtonsEdge = window.standardButtonsEdge()
        // The frame is placed after the content and its chrome, so neither
        // resizes it afterwards; the delegate is set last, so only the
        // user's moves and resizes from here on are saved.
        placeWindow(window, saved: saved)
        window.delegate = self
        // The window grows whenever its minimum rises: the inspector coming
        // to be drawn or the panel shown again. The strip's own inputs (the
        // Developer mode badge, the window buttons' edge) scroll the strip
        // instead.
        startMinimumGrow()
        return window
    }

    /// Each change `AppModel.consoleMinimumInputsChanged` publishes triggers a read of the
    /// minimum on the main queue (`MinimumGrow.grows`), paired first with the
    /// minimum the window was placed at, so subscribing does not grow it. The
    /// window is reused, so the subscription lasts the controller's lifetime.
    private func startMinimumGrow() {
        let start = minimum()
        minimumGrow = MinimumGrow.grows(
            on: model.consoleMinimumInputsChanged,
            minimum: { [weak self] in MainActor.assumeIsolated { self?.minimum() } ?? start },
            start: start,
            scheduler: DispatchQueue.main)
            .sink { [weak self] in
                MainActor.assumeIsolated { self?.growToMinimum() }
            }
    }
}

extension NSScreen {
    /// The connected screens as `WindowFrame.restore` takes them, the main
    /// screen first, each with its identity and visible frame.
    @MainActor
    static func k3smScreens() -> [WindowFrame.Screen] {
        let main = NSScreen.main ?? NSScreen.screens.first
        let ordered = (main.map { [$0] } ?? []) + NSScreen.screens.filter { $0 !== main }
        return ordered.map { screen in
            let v = screen.visibleFrame
            return WindowFrame.Screen(id: screen.k3smIdentity,
                                      visible: WindowFrame.Rect(x: v.origin.x, y: v.origin.y, width: v.width, height: v.height))
        }
    }

    /// A stable identity for the display: its CoreGraphics UUID, which
    /// survives a reconnect and a relaunch, or the display number when the
    /// UUID is unavailable.
    @MainActor
    var k3smIdentity: String {
        let number = deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber
        guard let number else { return "unknown" }
        let id = CGDirectDisplayID(number.uint32Value)
        if let uuid = CGDisplayCreateUUIDFromDisplayID(id)?.takeRetainedValue(),
           let text = CFUUIDCreateString(nil, uuid) as String? {
            return text
        }
        return "display-\(id)"
    }
}

extension NSWindow {
    /// Where the close, minimize and zoom buttons end, in points from the
    /// window's leading edge, or nil when the window has none laid out.
    func standardButtonsEdge() -> Double? {
        let buttons: [NSWindow.ButtonType] = [.closeButton, .miniaturizeButton, .zoomButton]
        let edges = buttons.compactMap { standardWindowButton($0) }
            .filter { !$0.isHidden }
            .map { $0.convert($0.bounds, to: nil).maxX }
        guard let edge = edges.max(), edge > 0 else { return nil }
        return Double(edge)
    }

    /// The console draws its own top edge: the title bar is transparent and
    /// the content runs under it, so the traffic lights sit on the panel. It
    /// is set once, when the window is made: the set-up flow runs inside the
    /// console's content pane (`ConsolePane.titleBar`), so no pane restyles it.
    /// No toolbar is added: an empty one centred the buttons but made the
    /// strip's search field take the focus as the window opened, so the
    /// buttons are placed by `placeStandardButtons` instead.
    @MainActor
    func setConsoleChrome(_ titleBar: ConsoleTitleBar) {
        switch titleBar {
        case .transparent:
            titlebarAppearsTransparent = true
            titleVisibility = .hidden
            isMovableByWindowBackground = true
            styleMask.insert(.fullSizeContentView)
        }
    }

    /// Centres the close, minimize and zoom buttons in the strip's row, as
    /// Safari draws them (`WindowButtons`): the title bar's container is made
    /// the row's height and each button moved to its place. AppKit puts the
    /// buttons back at the top of a 32 pt title bar whenever it lays the
    /// title bar out again (a resize, leaving full screen), so the window's
    /// controller calls this again then. In full screen the system owns the
    /// title bar, and nothing is moved.
    @MainActor
    func placeStandardButtons() {
        guard !styleMask.contains(.fullScreen),
              let close = standardWindowButton(.closeButton),
              let minimize = standardWindowButton(.miniaturizeButton),
              let zoom = standardWindowButton(.zoomButton),
              let container = close.superview?.superview else { return }
        let row = WindowButtons.rowHeight
        var titleBar = container.frame
        titleBar.size.height = CGFloat(row)
        titleBar.origin.y = frame.height - CGFloat(row)
        container.frame = titleBar
        let gap = Double(minimize.frame.minX - close.frame.minX)
        for (index, button) in [close, minimize, zoom].enumerated() {
            let origin = WindowButtons.origin(index: index, gap: gap, buttonHeight: Double(button.frame.height))
            button.setFrameOrigin(NSPoint(x: origin.x, y: origin.y))
        }
    }
}
