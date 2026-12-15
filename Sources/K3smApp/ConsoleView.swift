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

import K3smStatus
import SwiftUI

/// ConsoleView is the window, from its first opening: this Mac on the left,
/// and in the content pane the guided first run while nothing is installed
/// (`ConsolePane`), else the chosen tab (`ConsoleSection`) in the middle,
/// the inspector on the right unless the
/// details button has collapsed it. The three are the panes of a split view
/// (`ConsoleSplit`); the inspector opens at its default width and keeps the
/// width the user drags its divider to (`InspectorWidth`). The left panel
/// opens at its natural width, the widest
/// either region needs with nothing compressed (`PanelLayout.naturalWidth`),
/// fixed when the window lays out (`PanelWidth`), so live content never
/// moves the divider; the user drags it between the panel's minimum and that
/// width, and the drag is kept; only the strip's panel button or View > Hide
/// Panel collapses the panel,
/// and while it is hidden the strip starts past the window buttons; both
/// survive a relaunch on `AppModel`. The window's minimum is far below what
/// the panes' content was laid out for: the panel, the inspector and the
/// tab each scroll when the window is too small for them (`OverflowScroll`,
/// the strip too), so no pane holds the window open. Every string from the CLI
/// renders verbatim and clipped. The lifecycle controls are the status
/// panel, a popover from the info button. The console follows the system
/// appearance; only the navy Mac panel keeps its own colours.
struct ConsoleView: View {
    @ObservedObject var app: AppModel
    @ObservedObject var workloads: WorkloadsModel

    init(app: AppModel) {
        self.app = app
        self.workloads = app.workloads
    }

    /// Whether the strip shows the Developer mode badge: the developer-mode
    /// marker counts and this is a developer build.
    @MainActor
    static func developerBadge(_ app: AppModel) -> Bool {
        app.developerModeOn && app.isDeveloperBuild
    }

    /// The tab column's minimum width (`TabStripLayout.columnMinimum`):
    /// below its natural width the strip and the tab scroll sideways.
    static func contentMinWidth() -> CGFloat {
        CGFloat(TabStripLayout.columnMinimum)
    }

    /// The window's minimum size (`WindowFrame.minimum`) for these values,
    /// the strip shown: the panel's minimum, or nothing while it is
    /// collapsed, the tab column's minimum, and the inspector's minimum
    /// while it is shown.
    static func minSize(inspectorShown: Bool, panelCollapsed: Bool, windowButtonsEdge: Double? = nil,
                        developerBadge: Bool = false) -> CGSize {
        let size = WindowFrame.minimum(inputs(inspectorShown: inspectorShown, panelCollapsed: panelCollapsed,
                                              windowButtonsEdge: windowButtonsEdge, developerBadge: developerBadge))
        return CGSize(width: CGFloat(size.width), height: CGFloat(size.height))
    }

    /// The console minimum's inputs for these values, the strip shown.
    private static func inputs(inspectorShown: Bool, panelCollapsed: Bool, windowButtonsEdge: Double?,
                               developerBadge: Bool) -> WindowFrame.ConsoleInputs {
        WindowFrame.ConsoleInputs(inspectorShown: inspectorShown, stripShown: true, panelCollapsed: panelCollapsed,
                                  windowButtonsEdge: windowButtonsEdge, developerBadge: developerBadge,
                                  labels: AppModel.consoleTabLabels)
    }

    var body: some View {
        let panel = MacPanel(app: app, workloads: workloads)
        // The inspector and the log pane follow the tabs: while the set-up
        // flow fills the content pane neither shows.
        let tabs = app.pane.stripShown
        let detailsDrawn = WindowFrame.inspectorDrawn(inspectorShown: app.inspectorShown, stripShown: tabs)
        let inputs = app.consoleMinimumInputs
        let size = WindowFrame.minimum(inputs)
        // Only before the first layout does the content's width reach the split.
        let range = PanelLayout.compactRange
        ConsoleSplit(
            app: app,
            range: range,
            width: PanelLayout.clamp(app.consolePanelWidth.shown(estimate: range.upperBound), to: range),
            collapsed: app.consolePanelCollapsed,
            contentMinimum: TabStripLayout.columnMinimum,
            inspectorWidth: app.inspectorWidth,
            inspectorShown: detailsDrawn,
            // Each pane is hosted on its own; all run under the transparent
            // title bar, as the whole console did before the split.
            panel: panel.ignoresSafeArea(),
            content: ConsoleContent(app: app).ignoresSafeArea(),
            inspector: ConsoleInspector(app: app)
                .frame(maxWidth: .infinity, maxHeight: .infinity)
                .background(Palette.surface)
                .tourTarget(.inspector, app.tour)
                .ignoresSafeArea(),
            logHeight: app.logPaneHeight,
            logOpen: app.logPane.isOpen && tabs,
            logPane: LogPaneView(app: app).ignoresSafeArea())
        .frame(minWidth: CGFloat(size.width), minHeight: CGFloat(size.height))
        .background(Palette.surface)
        .overlay { TourOverlay(tour: app.tour) }
        .ignoresSafeArea()
        .onAppear {
            app.panelOpened(natural: range.upperBound, measured: true)
            if app.pane.readsCluster { startReads() }
        }
        .onDisappear { stopReads() }
        // The install check succeeding flips the pane to the tabs in place:
        // the reads start here, not from a new window.
        .onChange(of: app.pane.readsCluster) { _, reads in reads ? startReads() : stopReads() }

    }

    /// Starts the console's reads: the tabs, the report loop and the flap.
    private func startReads() {
        app.startTabs()
        app.startReportPolling()
        app.flap.start()
    }

    private func stopReads() {
        app.stopTabs()
        app.flap.stop()
        app.stopReportPolling()
    }


}

/// ConsoleContent is the split view's middle pane. While nothing is
/// installed it is the set-up flow (`SetUpPane`) with no strip; once k3sm is
/// installed, the strip, the health banner while the health check finds a
/// problem (`HealthBanner`, which opens the guided panel), and the chosen
/// tab. The inspector (`ConsoleInspector`, following the tab) is the split's
/// third pane. Before the first health check it is empty.
struct ConsoleContent: View {
    @ObservedObject var app: AppModel

    var body: some View {
        switch app.pane {
        case .tabs: tabs
        case .setUp:
            OverflowScroll(minWidth: TabStripLayout.sectionNaturalWidth) { SetUpPane(model: app) }
                .background(Palette.surface)
        case .checking: Palette.surface
        }
    }

    private var tabs: some View {
        VStack(spacing: 0) {
            ConsoleStrip(app: app)
            // Below the width every tab was laid out for, or the height that
            // keeps a few of its rows under the banners, the tab scrolls
            // rather than holding the window open.
            OverflowScroll(minWidth: TabStripLayout.sectionNaturalWidth, minHeight: TabStripLayout.sectionMinimumHeight) {
                VStack(spacing: 0) {
                    if let plan = app.guidedPlan {
                        HealthBanner(app: app, plan: plan)
                    }
                    if let panel = app.updateProgress.panel {
                        UpdateProgressPanel(app: app, panel: panel)
                    }
                    section
                        .overlay { ContentWaitingMark(app: app, waiting: app.waiting) }
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Palette.surface)
        // The one confirmation every tab's actions share, here rather than
        // in the inspector, so a row's menu or the Delete key asks it with
        // the inspector collapsed too.
        .modifier(ActionConfirmationDialog(runner: app.actions))
        // The guided panel the health banner opens, for the plan it was
        // opened with, so its finished line stays after the state changes.
        .sheet(isPresented: Binding(get: { app.guidedPanel != nil }, set: { if !$0 { app.closeGuided() } })) {
            if let plan = app.guidedPanel {
                GuidedPanelView(app: app, plan: plan)
            }
        }
    }

    @ViewBuilder
    private var section: some View {
        switch app.section {
        case .cluster: AlertsSection(app: app)
        case .workloads: WorkloadsTab(app: app).tourTarget(.pods, app.tour)
        case .nodes: NodesSection(app: app, workloads: app.workloads, columns: app.columns)
        case .images:
            if let images = app.registryImages {
                ImagesSection(app: app, images: images, columns: app.columns, store: app.imageStore)
            } else {
                Color.clear
            }
        case .builds:
            if let builds = app.builds, let history = app.buildHistory {
                BuildsSection(app: app, loader: builds, history: history, runner: app.actions, columns: app.columns)
            } else {
                Color.clear
            }
        case .services:
            if let services = app.services {
                ServicesSection(app: app, loader: services, columns: app.columns)
            } else {
                Color.clear
            }
        case .storage:
            if let storage = app.storage, let volume = app.dataVolume {
                StorageSection(app: app, claims: storage, volume: volume, workloads: app.workloads, columns: app.columns)
            } else {
                Color.clear
            }
        case .models:
            if let models = app.models {
                ModelsSection(app: app, loader: models, columns: app.columns)
            } else {
                Color.clear
            }
        case .stats: StatsSection(app: app, workloads: app.workloads)
        }
    }
}

/// ConsoleStrip is the row above the tab, laid out like Safari's toolbar
/// with compact tabs: the panel button that hides or shows the left panel in
/// a capsule of its own, the tabs (`TabStrip`), each at one fixed width and
/// packed at the leading edge, a flexible gap that takes the row's free
/// width, then at the trailing edge the Developer mode badge while the
/// developer-mode marker counts on a developer build, the tab's search
/// field (on a tab with rows to search),
/// and one capsule (`StripButtonGroup`) holding the details button that shows
/// or collapses the inspector, the tour button, the info button that opens
/// the status panel, and the gear that opens Settings. A tab's bulk actions
/// are on the tab's own header row (`TabHeader`), not here. In a column
/// narrower than its natural width (`WindowFrame.stripScrollWidth`) it
/// scrolls sideways, and a tab chosen off screen (by a click or a shortcut)
/// is scrolled into view.
struct ConsoleStrip: View {
    @ObservedObject var app: AppModel
    @ObservedObject var workloads: WorkloadsModel
    /// The appearance button reads and sets the app's appearance preference.
    @ObservedObject var preferences: PreferencesStore

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    init(app: AppModel) {
        self.app = app
        self.workloads = app.workloads
        self.preferences = PreferencesStore.shared
    }

    var body: some View {
        let inputs = app.consoleMinimumInputs
        let natural = WindowFrame.stripScrollWidth(inputs)
        GeometryReader { geo in
            // The search field's width comes out of the gap after the tabs,
            // never from a tab (`TabStripLayout.row`).
            let layout = TabStripLayout.row(labels: inputs.labels, room: Double(geo.size.width), natural: natural,
                                            searchShown: searchShown)
            let searchWidth = layout.search ?? TabStripLayout.searchMinimum
            // Narrower than its labels need, the strip scrolls sideways;
            // otherwise it is drawn as it always was, so the window can be
            // dragged by its background.
            if Overflow.scrolls(room: Double(geo.size.width), natural: natural) {
                ScrollViewReader { proxy in
                    ScrollView(.horizontal) {
                        row(search: searchWidth).frame(width: CGFloat(natural)).frame(maxHeight: .infinity)
                    }
                    .scrollBounceBehavior(.basedOnSize, axes: .horizontal)
                    .onChange(of: app.section) { _, section in
                        if reduceMotion {
                            proxy.scrollTo(section)
                        } else {
                            withAnimation(.easeOut(duration: 0.2)) { proxy.scrollTo(section) }
                        }
                    }
                }
            } else {
                row(search: searchWidth)
                    .frame(width: geo.size.width, height: geo.size.height)
            }
        }
        // While the panel is hidden the strip starts at the window's edge,
        // under the window buttons, and its first tab starts past them. The
        // inset sits outside the scroll, so the buttons never cover a tab.
        .padding(.leading, CGFloat(TabStripLayout.leadingInset(panelCollapsed: app.consolePanelCollapsed,
                                                                windowButtonsEdge: app.windowButtonsEdge)))
        .frame(height: CGFloat(TabStripLayout.height))
        .overlay(alignment: .bottom) { Rectangle().fill(Palette.line).frame(height: 1) }
        // A control can move or be covered without the pointer leaving it (a
        // shortcut changes the tab, the status popover opens over the info
        // button), and no hover exit comes then: clear the highlight.
        .onChange(of: app.section) { app.stripHover.hovered = nil }
        .onChange(of: app.statusPanelShown) { app.stripHover.hovered = nil }
    }

    /// Whether the selected tab shows the search field in the strip: the
    /// tabs with rows to search, the `switch` in `row(search:)`.
    private var searchShown: Bool {
        switch app.section {
        case .workloads: app.workloadsView == .pods
        case .nodes, .images, .services, .storage, .models: true
        case .cluster, .builds, .stats: false
        }
    }

    /// The strip's items: the panel button's group, the tabs at their fixed
    /// widths, the flexible gap, the badge, the search field and the icon
    /// buttons' group, with the strip's trailing half padding. The search
    /// field is `search` wide (`TabStripLayout.searchWidth`); the gap, not a
    /// tab, takes the room past it, so the tabs never move or resize.
    private func row(search searchWidth: Double) -> some View {
        let hover = app.stripHover
        return HStack(spacing: CGFloat(TabStripLayout.itemSpacing)) {
            // The details button's mirror at the strip's start. Its shortcut
            // is View > Hide Panel's (Command-Option-L), so it binds none.
            StripButtonGroup {
                StripGlyphButton(control: .panel, symbol: TabStripLayout.panelSymbol(shown: !app.consolePanelCollapsed),
                                 label: app.consolePanelCollapsed ? "Show panel" : "Hide panel",
                                 help: Help.Strip.panel(shown: !app.consolePanelCollapsed), hover: hover) {
                    app.consolePanelCollapsed.toggle()
                }
            }
            // The tabs keep their fixed widths at the leading edge; the
            // spacer is the gap that takes the row's free width.
            HStack(spacing: 0) {
                TabStrip(selected: app.section, waiting: app.waiting, hover: hover) { app.section = $0 }
                    .tourTarget(.tabs, app.tour)
                Spacer(minLength: 0)
            }
            if ConsoleView.developerBadge(app) {
                Text(verbatim: TabStripLayout.developerBadgeTitle)
                    .font(.system(size: CGFloat(TabStripLayout.badgeFontSize), weight: .semibold))
                    .foregroundStyle(Palette.warn)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 2)
                    .overlay(Capsule().stroke(Palette.warn, lineWidth: 1))
                    .fixedSize()
                    .help(Help.Strip.developerMode)
            }
            switch app.section {
            case .workloads:
                if app.workloadsView == .pods {
                    search($workloads.query, width: searchWidth)
                }
            case .nodes: search($app.nodesQuery, width: searchWidth)
            case .images: search($app.imagesQuery, width: searchWidth)
            case .services: search($app.servicesQuery, width: searchWidth)
            case .storage: search($app.storageQuery, width: searchWidth)
            case .models: search($app.modelsQuery, width: searchWidth)
            case .cluster, .builds, .stats:
                EmptyView()
            }
            StripButtonGroup {
                // One colour in both states: the symbol carries the state.
                StripGlyphButton(control: .details, symbol: TabStripLayout.detailsSymbol(shown: app.inspectorShown),
                                 label: app.inspectorShown ? "Hide details" : "Show details",
                                 help: Help.Strip.details(shown: app.inspectorShown), hover: hover) {
                    app.inspectorShown.toggle()
                }
                .keyboardShortcut("i", modifiers: [.command, .option])
                StripGlyphButton(control: .tour, symbol: "questionmark.circle", label: "Take the tour",
                                 help: Help.Strip.tour, hover: hover) {
                    app.tour.start()
                }
                StripGlyphButton(control: .info, symbol: "info.circle", label: "k3sm status",
                                 help: Help.Strip.status, hover: hover) {
                    app.statusPanelShown.toggle()
                }
                .tourTarget(.info, app.tour)
                .popover(isPresented: $app.statusPanelShown, arrowEdge: .bottom) {
                    StatusPopoverPanel(model: app)
                }
                StripGlyphButton(control: .appearance, symbol: preferences.appearance.symbol,
                                 label: "Appearance: \(preferences.appearance.title)",
                                 help: Help.Strip.appearance(preferences.appearance), hover: hover) {
                    preferences.appearance = preferences.appearance.next
                }
                StripGlyphButton(control: .settings, symbol: "gearshape", label: "Settings",
                                 help: Help.Strip.settings, hover: hover) {
                    SettingsWindowController.shared?.show()
                }
            }
            // A little more room before the glyphs than between the other items.
            .padding(.leading, CGFloat(TabStripLayout.controlsLead))
    }
        .padding(.trailing, CGFloat(TabStripLayout.padding / 2))
        // Keyboard focus rings and pressed controls take k3sm's accent, not the system blue.
        .tint(Palette.controlAccent)
    }

    /// The tab's search field at `width`: its ideal 180 pt when the strip
    /// has room, narrowing to `TabStripLayout.searchMinimum` as the gap after
    /// the tabs closes; a tab is never squeezed for it.
    private func search(_ text: Binding<String>, width: Double) -> some View {
        TextField("Search", text: text).textFieldStyle(.roundedBorder).frame(width: CGFloat(width))
    }
}
