import Foundation

/// The window manager: keeps `State` in sync with the OS and executes commands.
///
/// Visibility rule: a window is on screen iff its workspace is the active one on its display and it is
/// either unlinked or linked to the active project. Everything else is parked off-screen.
@MainActor
public final class Engine {
    public private(set) var config: Config
    public private(set) var state: State
    public private(set) var mode = "main"
    /// Submenus entered since leaving `main`, outermost first; the last one is `mode`.
    public private(set) var modePath: [String] = []
    /// A repeat key of `mode` just acted: until another key or `repeat-timeout`, only the repeat keys are bound.
    public private(set) var isRepeating = false
    public private(set) var displays: [Display] = []
    public private(set) var facts: [WindowID: WindowFacts] = [:]

    /// Called when the mode changes or the config reloads: hotkeys must be re-registered.
    public var onBindingsChange: (() -> Void)?
    /// Called after every state change, e.g. to update the menu bar.
    public var onChange: (() -> Void)?
    /// Diagnostics: project/workspace switches and launches, with the reason.
    public var onLog: ((String) -> Void)?

    private let windowSystem: WindowSystem
    private let launcher: Launcher
    private let store: StateStore
    private let configSource: ConfigSource
    private let clock: Clock

    struct PendingLaunch {
        let project: String
        let app: String
        let at: Date
    }
    private var pendingLaunches: [PendingLaunch] = []
    /// New windows of an app launched for a project within this interval are linked to that project.
    static let launchLinkInterval: TimeInterval = 30
    /// A window the OS stops listing (leaving native fullscreen, a Space switch) keeps its record this long. A
    /// record dropped too early comes back as a new window: linked by the rules again, on the app's workspace.
    static let missingWindowGrace: TimeInterval = 10
    private var missingSince: [WindowID: Date] = [:]
    /// Explicit target of the running command, see `run(_:window:)`.
    private var target: WindowID?
    /// Last focused window reported by the OS; a change means the user focused something.
    private var lastSeenFocus: WindowID?
    /// Managed windows by last focus, the focused one first: `focus-back`.
    private var focusHistory: [WindowID] = []
    /// While `focus-back` repeats: the index in `focusHistory` it went to. The history stays as it was until the
    /// repeat ends, then that window comes first, so the next `focus-back` returns to where it started.
    private var browsing: Int?
    /// Displays seen by the last sync, to log changes.
    private var knownDisplays: Set<DisplayID> = []
    /// The focus found at startup is not a user action: it may be a stale focus on a parked window.
    private var hasSeenFocus = false

    public init(
        config: Config, windowSystem: WindowSystem, launcher: Launcher, store: StateStore,
        configSource: ConfigSource, clock: Clock = SystemClock()
    ) {
        self.config = config
        self.windowSystem = windowSystem
        self.launcher = launcher
        self.store = store
        self.configSource = configSource
        self.clock = clock
        self.state = store.load() ?? State()
    }

    // MARK: - Queries

    public var activeProject: String? { state.activeProject }
    public var focusedWorkspace: String { state.focusedWorkspace ?? "" }

    public func display(of workspace: String) -> Display {
        if let id = state.workspaceDisplay[workspace], let d = displays.first(where: { $0.id == id }) { return d }
        if let d = config.workspaces[workspace]?.resolve(in: displays, order: config.displayOrder) { return d }
        return mainDisplay
    }

    public func isVisible(_ r: WindowRecord) -> Bool {
        state.activeWorkspace[display(of: r.workspace).id] == r.workspace
            && (r.owner == nil || r.owner == state.activeProject)
    }

    /// The focused window, if Foci manages it.
    public var focusedRecord: (id: WindowID, record: WindowRecord)? {
        guard let id = windowSystem.focusedWindow(), let r = state.windows[id] else { return nil }
        return (id, r)
    }

    /// The focused window when it is outside the active project: unlinked, or another project's for a moment
    /// before Foci follows it. nil when it is in the active project (or both have none) or not managed.
    public var focusedOutsider: WindowRecord? {
        guard let r = focusedRecord?.record, r.owner != state.activeProject else { return nil }
        return r
    }

    /// The workspace's layout under the active project: what `layout` commands chose, else the config's. The tile
    /// sizes always come from the config; resized windows keep their own, see `tileWeights(in:)`.
    public func layout(of workspace: String) -> Layout {
        let configured = config.layout(of: workspace, project: state.activeProject)
        guard var l = state.layouts[State.focusKey(project: state.activeProject, workspace: workspace)] else {
            return configured
        }
        l.weights = configured.weights
        return l
    }

    /// Sizes of the workspace's tiles, in tile order: the window's own weight, else the layout's for its position.
    private func tileWeights(in ws: String) -> [Double] {
        let layout = layout(of: ws)
        return tiledWindows(in: ws).enumerated().map { state.windows[$1]?.weight ?? layout.weight(at: $0) }
    }

    /// Weights as `layout save` writes them: scaled to an average of 1, two decimals; empty when all are equal.
    static func savedWeights(_ weights: [Double]) -> [Double] {
        guard !weights.isEmpty else { return [] }
        let mean = weights.reduce(0, +) / Double(weights.count)
        let scaled = weights.map { max(($0 / mean * 100).rounded() / 100, 0.01) }
        return scaled.allSatisfy { $0 == 1 } ? [] : scaled
    }

    /// Forgets what was changed at runtime in the workspace under the active project: its layout and the tile sizes.
    private func dropRuntimeLayout(in ws: String) {
        state.layouts[State.focusKey(project: state.activeProject, workspace: ws)] = nil
        for id in tiledWindows(in: ws) { state.windows[id]?.weight = nil }
    }

    /// Writes the workspace's layout and tile sizes to the config, under the active project. The config is then
    /// what decides: the runtime changes are dropped.
    private func saveLayout(of ws: String) -> String? {
        guard let name = state.activeProject, let i = config.projects.firstIndex(where: { $0.name == name }) else {
            return "layout save: no active project"
        }
        var l = layout(of: ws)
        l.weights = Self.savedWeights(tileWeights(in: ws))
        do {
            try configSource.saveLayout(l, project: name, workspace: ws)
        } catch {
            return "layout save: \(error)"
        }
        config.projects[i].layouts[ws] = l
        dropRuntimeLayout(in: ws)
        apply()
        return nil
    }

    /// The window in front of a workspace's accordion: the one last focused there under the active project.
    public func front(of workspace: String) -> WindowID? {
        state.lastFocused[State.focusKey(project: state.activeProject, workspace: workspace)]
    }

    /// Visible windows of a workspace, in workspace order.
    public func visibleWindows(in workspace: String) -> [WindowID] {
        state.windows
            .filter { $0.value.workspace == workspace && isVisible($0.value) && facts[$0.key]?.isFrozen == false }
            .sorted { $0.value.seq < $1.value.seq }
            .map(\.key)
    }

    private var mainDisplay: Display { displays.first(where: \.isMain) ?? displays[0] }

    private var allWorkspaces: [String] {
        Set(config.workspaces.keys)
            .union(state.workspaceDisplay.keys)
            .union(state.windows.values.map(\.workspace))
            .union(state.activeWorkspace.values)
            .sorted()
    }

    public func workspaces(on d: Display) -> [String] { allWorkspaces.filter { display(of: $0).id == d.id } }

    public struct WindowInfo: Equatable, Sendable {
        public let facts: WindowFacts
        public let record: WindowRecord
        /// On screen now: its workspace is shown, its project is active (or it is unlinked), not frozen.
        public let visible: Bool
        public var id: WindowID { facts.id }
    }

    /// Managed windows by workspace, then workspace order.
    public func windowList() -> [WindowInfo] {
        state.windows.compactMap { id, r in
            facts[id].map { WindowInfo(facts: $0, record: r, visible: isVisible(r) && !$0.isFrozen) }
        }
        .sorted { ($0.record.workspace, $0.record.seq) < ($1.record.workspace, $1.record.seq) }
    }

    /// The display's name for people: `built-in`, `ext 1`...`ext N` (see `Display.labels`).
    public func label(of d: Display) -> String { Display.labels(displays)[d.id] ?? d.name }

    /// The displays in the one order used everywhere: `display-order`, then left to right, then top to bottom.
    public var orderedDisplays: [Display] { Display.ordered(displays, by: config.displayOrder) }

    /// The display a display command goes to from `d`; nil if there is none (no display on that side, an
    /// unknown name or number).
    public func display(_ target: DisplayTarget, from d: Display) -> Display? {
        switch target {
        case .cycle(let dir):
            let sorted = orderedDisplays
            let i = sorted.firstIndex { $0.id == d.id } ?? 0
            return sorted[(i + (dir == .next ? 1 : -1) + sorted.count) % sorted.count]
        case .side(let side): return d.neighbour(side, in: displays)
        case .spec(let spec): return spec.resolve(in: displays, order: config.displayOrder)
        }
    }

    // MARK: - Sync

    /// Re-reads the OS state, links new windows, follows user focus changes and applies the layout.
    public func refresh() {
        let before = state
        guard sync() else { return }
        apply()
        finish(before)
    }

    /// Returns false when there are no displays (e.g. during sleep): nothing can be laid out.
    private func sync() -> Bool {
        displays = windowSystem.displays()
        guard !displays.isEmpty else { return false }
        let now = clock.now()
        pendingLaunches.removeAll { now.timeIntervalSince($0.at) > Self.launchLinkInterval }

        let list = windowSystem.windows().sorted { $0.id < $1.id }
        facts = Dictionary(list.map { ($0.id, $0) }, uniquingKeysWith: { a, _ in a })
        missingSince = missingSince.filter { facts[$0.key] == nil }
        for id in state.windows.keys where facts[id] == nil && missingSince[id] == nil { missingSince[id] = now }
        state.windows = state.windows.filter { facts[$0.key] != nil || missingSince[$0.key].map { now.timeIntervalSince($0) <= Self.missingWindowGrace } == true }
        missingSince = missingSince.filter { state.windows[$0.key] != nil }
        dropUnknownProjects()
        normalizeWorkspaces()

        let linker = Linker(config: config)
        let planner = Planner(displays: displays, gap: config.gap)
        for w in list {
            if var r = state.windows[w.id] {
                if r.owner == nil && !r.manual, let p = linker.match(w).project {
                    r.owner = p  // e.g. the window got renamed to match a title rule
                }
                if r.floating && !w.isFrozen && isVisible(r) && planner.isOnScreen(w.frame) {
                    r.floatingFrame = w.frame
                }
                state.windows[w.id] = r
            } else {
                let m = linker.match(w)
                if m.app?.manage == false { continue }
                state.windows[w.id] = newRecord(m, linker: linker, now: now)
            }
        }
        followUserFocus()
        return true
    }

    private func newRecord(_ m: Linker.Match, linker: Linker, now: Date) -> WindowRecord {
        var owner = m.project
        if owner == nil, let app = m.app {
            owner = pendingLaunches.last { $0.app == app.id }?.project
            if owner == nil, app.newWindows == .activeProject, let active = state.activeProject,
                config.project(active)?.ref(app.id) != nil
            {
                owner = active
            }
        }
        let workspace = linker.workspace(app: m.app?.id, project: owner) ?? focusedWorkspace
        ensureKnown(workspace)
        defer { state.nextSeq += 1 }
        return WindowRecord(
            owner: owner, workspace: workspace, app: m.app?.id, floating: m.app?.floating ?? false,
            seq: state.nextSeq)
    }

    private func dropUnknownProjects() {
        let names = Set(config.projects.map(\.name))
        if let a = state.activeProject, !names.contains(a) { state.activeProject = nil }
        state.projectViews = state.projectViews.filter { $0.key.isEmpty || names.contains($0.key) }
        for (id, r) in state.windows where r.owner.map({ !names.contains($0) }) == true {
            state.windows[id]?.owner = nil
        }
    }

    /// Every display shows exactly one workspace; the focused workspace is one of them.
    ///
    /// Displays come and go: the workspaces of a disconnected display live on the main display meanwhile, and
    /// the focused one moves there with its windows. A reconnected display shows what it showed before.
    private func normalizeWorkspaces() {
        let present = Set(displays.map(\.id))
        if present != knownDisplays {
            if !knownDisplays.isEmpty { onLog?("displays: " + orderedDisplays.map { "\(label(of: $0)) (\($0.name))" }.joined(separator: ", ")) }
            knownDisplays = present
        }
        rememberShownWorkspaces()  // as last laid out, before a gone display's entry is dropped
        let focusedDisplay = state.activeWorkspace.first { $0.value == state.focusedWorkspace }?.key
        for (d, ws) in state.activeWorkspace where !present.contains(d) || display(of: ws).id != d {
            state.activeWorkspace[d] = nil
        }
        if let ws = state.focusedWorkspace, let d = focusedDisplay, !present.contains(d) {
            state.activeWorkspace[display(of: ws).id] = ws
        }
        for (i, d) in orderedDisplays.enumerated() where state.activeWorkspace[d.id] == nil {
            let shown = Set(state.activeWorkspace.values)
            let candidates = (state.displayHistory[d.id] ?? []) + workspaces(on: d)
            if let ws = candidates.first(where: { display(of: $0).id == d.id && !shown.contains($0) }) {
                state.activeWorkspace[d.id] = ws
            } else {
                let name = "display-\(i + 1)"
                state.workspaceDisplay[name] = d.id
                state.activeWorkspace[d.id] = name
            }
        }
        if state.focusedWorkspace.map({ !state.activeWorkspace.values.contains($0) }) ?? true {
            state.focusedWorkspace = state.activeWorkspace[mainDisplay.id]
        }
        rememberShownWorkspaces()
    }

    private func rememberShownWorkspaces() {
        for (d, ws) in state.activeWorkspace where state.displayHistory[d]?.first != ws {
            state.displayHistory[d] = Array(([ws] + (state.displayHistory[d] ?? []).filter { $0 != ws }).prefix(8))
        }
    }

    /// Workspaces not in the config live on the display they were first used on.
    private func ensureKnown(_ workspace: String) {
        if config.workspaces[workspace] == nil && state.workspaceDisplay[workspace] == nil {
            state.workspaceDisplay[workspace] = display(of: focusedWorkspace).id
        }
    }

    /// The user focused a window (Cmd-Tab, Dock, click, notification). If it is hidden, bring its project
    /// and workspace forward.
    private func followUserFocus() {
        let f = windowSystem.focusedWindow()
        guard f != lastSeenFocus || !hasSeenFocus else { return }
        lastSeenFocus = f
        guard hasSeenFocus else {
            // At launch Foci itself is frontmost (no focused window); the first real focus is not a user action.
            hasSeenFocus = f != nil
            return
        }
        // Focus reported late for the window `focus-back` went to is not the user's.
        if let i = browsing, i < focusHistory.count, focusHistory[i] == f { return }
        endBrowsing()
        guard let f, let r = state.windows[f] else { return }
        if !isVisible(r) {
            onLog?("focus moved to hidden window \(f) (\(r.app ?? "?"), project \(r.owner ?? "-"), workspace \(r.workspace)): following")
            if let owner = r.owner, owner != state.activeProject { setProject(owner) }
            showWorkspace(r.workspace)
        }
        state.focusedWorkspace = r.workspace
        rememberFocus(f)
    }

    // MARK: - Key bindings

    static let esc = KeyCombo(modifiers: [], key: "esc")
    static let backspace = KeyCombo(modifiers: [], key: "backspace")

    /// Keys of the current mode. Every submenu also has `esc` (close) and `backspace` (up one level) unless
    /// the config binds them. While repeating: only the repeat keys and `esc`; other keys go to the app.
    public var bindings: [KeyCombo: String] {
        var b = config.modes[mode] ?? [:]
        guard mode != "main" else { return b }
        if isRepeating {
            let keys = config.repeatKeys[mode] ?? []
            b = b.filter { keys.contains($0.key) }
        } else if b[Self.backspace] == nil {
            b[Self.backspace] = "mode \(modePath.dropLast().last ?? "main")"
        }
        if b[Self.esc] == nil { b[Self.esc] = "mode main" }
        return b
    }

    public var keyHints: [KeyHint] {
        let hints = config.keyHints(for: mode, bindings: bindings)
        guard mode != "main", config.modes[mode]?[Self.backspace] == nil else { return hints }
        // Going back is not a group.
        return hints.map { $0.combo == Self.backspace ? KeyHint(combo: $0.combo, label: "back", isGroup: false) : $0 }
    }

    /// `Foci › Move`: labels of the submenus entered from `main`.
    public var modeTitle: String { modePath.map { config.modeLabels[$0] ?? $0 }.joined(separator: " › ") }

    /// Runs the script bound to a key of the current mode. A key that leaves the mode as it was returns to
    /// `main`, unless the mode is sticky: one key per submenu, like which-key. A repeat key keeps the mode
    /// with only its repeat keys instead.
    @discardableResult
    public func press(_ combo: KeyCombo) -> [String] {
        guard let script = bindings[combo] else { return [] }
        let before = mode
        let errors = run(script)
        guard mode == before, mode != "main", !config.stickyModes.contains(mode) else { return errors }
        if config.repeatKeys[mode]?.contains(combo) == true {
            if !isRepeating {
                isRepeating = true
                onBindingsChange?()
            }
        } else {
            setMode("main")
        }
        return errors
    }

    /// The window `focus-back` went to becomes the focused one in the history.
    private func endBrowsing() {
        guard let i = browsing else { return }
        browsing = nil
        if i < focusHistory.count { rememberFocus(focusHistory[i]) }
    }

    private func setMode(_ m: String) {
        endBrowsing()
        isRepeating = false
        if m == "main" {
            modePath = []
        } else if let i = modePath.firstIndex(of: m) {
            modePath.removeSubrange((i + 1)...)
        } else {
            modePath.append(m)
        }
        mode = m
        onBindingsChange?()
    }

    // MARK: - Commands

    /// Runs a command script such as `workspace w; mode main`. Returns error messages.
    /// Window commands act on `window` if given (e.g. picked in the menu), else on the focused window.
    @discardableResult
    public func run(_ script: String, window: WindowID? = nil) -> [String] {
        do {
            return run(try Command.parseScript(script), window: window)
        } catch {
            return ["\(error)"]
        }
    }

    @discardableResult
    public func run(_ commands: [Command], window: WindowID? = nil) -> [String] {
        let before = state
        guard sync() else { return ["no displays"] }
        target = window
        defer { target = nil }
        var errors: [String] = []
        for c in commands {
            if c != .focusBack { endBrowsing() }
            if let e = execute(c) { errors.append(e) }
        }
        apply()
        lastSeenFocus = windowSystem.focusedWindow()
        hasSeenFocus = true
        finish(before)
        return errors
    }

    private func execute(_ command: Command) -> String? {
        switch command {
        case .project(let target):
            let names = config.projects.map(\.name)
            let p: String?
            switch target {
            case .named(let n):
                guard names.contains(n) else { return "unknown project '\(n)'" }
                p = n
            case .none: p = nil
            case .cycle(let dir):
                guard !names.isEmpty else { return "no projects configured" }
                if let a = state.activeProject, let i = names.firstIndex(of: a) {
                    p = names[(i + (dir == .next ? 1 : -1) + names.count) % names.count]
                } else {
                    p = dir == .next ? names.first : names.last
                }
            case .backAndForth:
                guard let prev = state.previousProject else { return nil }
                if let n = prev.name, !names.contains(n) { return "unknown project '\(n)'" }
                p = prev.name
            }
            setProject(p)
            apply()
            focusBest(in: focusedWorkspace)
            autostart(in: Set(state.activeWorkspace.values))

        case .workspace(let target):
            guard let ws = workspace(target) else { return nil }
            showWorkspace(ws)
            apply()
            focusBest(in: ws)
            autostart(in: [ws])

        case .moveToWorkspace(let target, let follow):
            guard let id = focusedManagedWindow() else { return "no focused window" }
            guard let ws = workspace(target) else { return nil }
            ensureKnown(ws)
            state.windows[id]?.workspace = ws
            if follow { showWorkspace(ws) }
            apply()
            if follow { focus(id) } else { focusBest(in: focusedWorkspace) }

        case .moveToDisplay(let target, let follow):
            guard let id = focusedManagedWindow() else { return "no focused window" }
            let from = display(of: state.windows[id]?.workspace ?? focusedWorkspace)
            guard let to = display(target, from: from) else { return "no such display" }
            guard to.id != from.id, let ws = state.activeWorkspace[to.id] else { return nil }
            state.windows[id]?.workspace = ws
            if follow { state.focusedWorkspace = ws }
            apply()
            if follow { focus(id) } else { focusBest(in: focusedWorkspace) }

        case .moveWorkspaceToDisplay(let target):
            let ws = focusedWorkspace
            let from = display(of: ws)
            guard let to = display(target, from: from) else { return "no such display" }
            guard to.id != from.id else { return nil }
            state.workspaceDisplay[ws] = to.id
            state.activeWorkspace[from.id] = nil
            state.activeWorkspace[to.id] = ws
            normalizeWorkspaces()
            apply()
            focusBest(in: ws)

        case .focusDisplay(let target):
            guard let to = display(target, from: display(of: focusedWorkspace)) else { return "no such display" }
            guard let ws = state.activeWorkspace[to.id] else { return nil }
            state.focusedWorkspace = ws
            focusBest(in: ws)

        case .focusWindow(let dir):
            let list = visibleWindows(in: focusedWorkspace)
            guard !list.isEmpty else { return nil }
            let i = windowSystem.focusedWindow().flatMap { list.firstIndex(of: $0) }
            let next = i.map { (($0 + (dir == .next ? 1 : -1)) + list.count) % list.count } ?? 0
            focus(list[next])

        case .focusApp(let dir):
            guard let id = windowSystem.focusedWindow(), let bundle = facts[id]?.bundleID else { return nil }
            let list = state.windows
                .filter {
                    facts[$0.key]?.bundleID == bundle && facts[$0.key]?.isFrozen == false
                        && ($0.value.owner == nil || $0.value.owner == state.activeProject)
                }
                .sorted { ($0.value.workspace, $0.value.seq) < ($1.value.workspace, $1.value.seq) }
                .map(\.key)
            guard list.count > 1, let i = list.firstIndex(of: id) else { return nil }
            reveal(list[(i + (dir == .next ? 1 : -1) + list.count) % list.count])

        case .focusBack:
            if browsing == nil {
                focusHistory.removeAll { state.windows[$0] == nil || facts[$0]?.isFrozen != false }
            }
            // Each window once: past the oldest one, the focus stays.
            let i = (browsing ?? 0) + 1
            guard i < focusHistory.count else { return nil }
            browsing = i
            reveal(focusHistory[i])

        case .moveWindow(let dir):
            guard let id = focusedManagedWindow(), state.windows[id]?.floating == false else {
                return "no focused tiled window"
            }
            let list = tiledWindows(in: focusedWorkspace)
            guard list.count > 1, let i = list.firstIndex(of: id) else { return nil }
            let other = list[(i + (dir == .next ? 1 : -1) + list.count) % list.count]
            let seq = state.windows[id]!.seq
            state.windows[id]!.seq = state.windows[other]!.seq
            state.windows[other]!.seq = seq
            apply()
            focus(id)

        case .layout(.save):
            return saveLayout(of: focusedWorkspace)

        case .layout(.reset):
            let ws = focusedWorkspace
            dropRuntimeLayout(in: ws)
            apply()
            focusBest(in: ws)

        case .layout(let change):
            let ws = focusedWorkspace
            var l = layout(of: ws)
            switch change {
            case .set(let kind): l.kind = kind
            case .toggle: l.kind = l.kind == .tiles ? .maximized : .tiles
            case .toggleOrientation:
                let area = display(of: ws).visibleFrame
                let horizontal = Planner(displays: displays, gap: config.gap).isHorizontal(l, area)
                l.kind = .tiles
                l.orientation = horizontal ? .vertical : .horizontal
            case .reset, .save: break
            }
            l.weights = []
            state.layouts[State.focusKey(project: state.activeProject, workspace: ws)] = l
            apply()
            focusBest(in: ws)

        case .resize(let points):
            guard let id = focusedManagedWindow() else { return "no focused window" }
            let ws = focusedWorkspace
            let list = tiledWindows(in: ws)
            guard layout(of: ws).kind == .tiles, list.count > 1, list.contains(id) else { return nil }
            let planner = Planner(displays: displays, gap: config.gap)
            let area = display(of: ws).visibleFrame.insetBy(config.gap)
            let length = planner.tileLength(
                count: list.count, area: area, horizontal: planner.isHorizontal(layout(of: ws), area))
            let weights = tileWeights(in: ws)
            let total = weights.reduce(0, +)
            let w = weights[list.firstIndex(of: id)!]
            // Choose the new weight so that the tile grows by exactly `points` (others shrink proportionally).
            let share = min(max(w / total + points / length, 0.05), 0.95)
            state.windows[id]!.weight = w + (share * total - w) / (1 - share)
            apply()

        case .balance:
            for id in tiledWindows(in: focusedWorkspace) { state.windows[id]?.weight = 1 }
            apply()

        case .reveal:
            // An explicit target must exist; else the focused window, even a parked one.
            guard let id = target ?? windowSystem.focusedWindow(), state.windows[id] != nil else {
                return "no window"
            }
            reveal(id)

        case .link(let name, let follow):
            guard let id = focusedManagedWindow() else { return "no focused window" }
            guard let p = name ?? state.activeProject else { return "no active project" }
            guard config.project(p) != nil else { return "unknown project '\(p)'" }
            state.windows[id]?.owner = p
            state.windows[id]?.manual = true
            if follow {
                reveal(id)
            } else {
                apply()
                if let r = state.windows[id], !isVisible(r) { focusBest(in: focusedWorkspace) }
            }

        case .unlink(let follow):
            guard let id = focusedManagedWindow() else { return "no focused window" }
            state.windows[id]?.owner = nil
            state.windows[id]?.manual = true
            if follow {
                setProject(nil)
                reveal(id)
            }

        case .toggleFloat:
            guard let id = focusedManagedWindow(), var r = state.windows[id] else { return "no focused window" }
            r.floating.toggle()
            if r.floating {
                let a = display(of: r.workspace).visibleFrame
                r.floatingFrame = Rect(
                    x: a.x + a.width * 0.15, y: a.y + a.height * 0.15, width: a.width * 0.7, height: a.height * 0.7)
            }
            state.windows[id] = r
            apply()
            focus(id)

        case .launch(let app):
            guard let def = config.apps[app] else { return "unknown app '\(app)'" }
            let project = state.activeProject.flatMap { p in config.project(p)?.ref(app) != nil ? p : nil }
            if let id = newestWindow(app: app, owner: project) {
                showWorkspace(state.windows[id]!.workspace)
                apply()
                focus(id)
            } else if let project {
                return launch(def, ref: config.project(project)!.ref(app)!, project: project)
            } else if let cmd = def.globalLaunch {
                launcher.run(cmd, environment: [:])
            } else {
                return "app '\(app)' has no global-launch command"
            }

        case .mode(let m):
            guard config.modes[m] != nil else { return "unknown mode '\(m)'" }
            setMode(m)

        case .reloadConfig:
            do {
                config = try configSource.load()
                if config.modes[mode] == nil { mode = "main"; modePath = []; isRepeating = false }
                dropUnknownProjects()
                normalizeWorkspaces()
                onBindingsChange?()
                let problems = config.validate()
                return problems.isEmpty ? nil : problems.joined(separator: "\n")
            } catch {
                return "config: \(error)"
            }

        case .exec(let cmd):
            launcher.run(cmd, environment: state.activeProject.map { ["FOCI_PROJECT": $0] } ?? [:])
        }
        return nil
    }

    // MARK: - URL router

    /// Opens a link in the opener project's browser: the project's first app with `open-url`. Its window is
    /// revealed and focused first, so browsers that open links in their last active window put the tab there.
    /// Without such a project, `config.browser` opens the link in an unlinked window.
    ///
    /// `opener` is the process that asked to open the link followed by its ancestors, e.g. `open`, zsh, kitty.
    @discardableResult
    public func openURL(_ url: String, opener: [Int32] = []) -> [String] {
        let before = state
        guard sync() else { return ["no displays"] }
        let error = routeURL(url, project: openerProject(opener))
        apply()
        lastSeenFocus = windowSystem.focusedWindow()
        hasSeenFocus = true
        finish(before)
        return error.map { [$0] } ?? []
    }

    /// The nearest opener process with managed windows decides: if it owns the focused window, that window's
    /// project; else the project all its windows are linked to. Unlinked or mixed windows, or no opener with
    /// windows, mean the active project.
    func openerProject(_ opener: [Int32]) -> String? {
        let focused = windowSystem.focusedWindow()
        for pid in opener {
            let records = state.windows.filter { facts[$0.key]?.pid == pid }
            if records.isEmpty { continue }
            if let focused, let r = records[focused] { return r.owner ?? state.activeProject }
            let owners = Set(records.values.map(\.owner))
            if owners.count == 1, let owner = owners.first ?? nil { return owner }
            break
        }
        return state.activeProject
    }

    private func routeURL(_ url: String, project: String?) -> String? {
        if let project, let ref = config.project(project)?.apps.first(where: { config.apps[$0.app]?.openURL != nil }),
            let def = config.apps[ref.app], let template = def.openURL
        {
            setProject(project)
            guard let id = browserWindow(app: def.id, owner: project) else {
                onLog?("open \(url): \(def.id) of \(project) has no window, launching")
                if let ws = Linker(config: config).workspace(app: def.id, project: project) { showWorkspace(ws) }
                if def.launch != nil { return launch(def, ref: ref, project: project, url: url) }
                launcher.run(Self.substitute(template, url: url, project: project), environment: ["FOCI_PROJECT": project])
                return nil
            }
            onLog?("open \(url) in \(def.id) window \(id) of \(project)")
            reveal(id)
            launcher.run(Self.substitute(template, url: url, project: project), environment: ["FOCI_PROJECT": project])
            return nil
        }
        guard let app = config.browser, let def = config.apps[app], let template = def.globalOpenURL else {
            return "can't open \(url): \(project.map { "project '\($0)' uses no app with open-url and " } ?? "")"
                + "no 'browser' with global-open-url is configured"
        }
        if let id = browserWindow(app: app, owner: nil) {
            onLog?("open \(url) in unlinked \(app) window \(id)")
            reveal(id)
            launcher.run(Self.substitute(template, url: url, project: nil), environment: [:])
        } else if let cmd = def.globalLaunch {
            onLog?("open \(url): no unlinked \(app) window, launching")
            launcher.run(cmd + " " + Self.shellQuote(url), environment: [:])
        } else {
            launcher.run(Self.substitute(template, url: url, project: nil), environment: [:])
        }
        return nil
    }

    /// The window of `app` last focused on its workspace, else the newest one.
    private func browserWindow(app: String, owner: String?) -> WindowID? {
        guard let newest = newestWindow(app: app, owner: owner) else { return nil }
        let key = State.focusKey(project: state.activeProject, workspace: state.windows[newest]!.workspace)
        if let id = state.lastFocused[key], let r = state.windows[id], r.app == app, r.owner == owner,
            facts[id]?.isFrozen == false
        {
            return id
        }
        return newest
    }

    static func substitute(_ template: String, url: String, project: String?) -> String {
        template
            .replacingOccurrences(of: "{url}", with: shellQuote(url))
            .replacingOccurrences(of: "{project}", with: project ?? "")
    }

    // MARK: - Steps

    /// Shows the window's project and workspace and focuses it.
    private func reveal(_ id: WindowID) {
        guard let r = state.windows[id] else { return }
        if let owner = r.owner { setProject(owner) }
        showWorkspace(r.workspace)
        apply()
        focus(id)
    }

    /// Switches the project and restores what it showed when it was last active: the workspace on each display
    /// and the focused one. Callers that then show a particular workspace override it on that display.
    private func setProject(_ p: String?) {
        guard p != state.activeProject else { return }
        onLog?("project \(state.activeProject ?? "-") -> \(p ?? "-")")
        state.projectViews[state.activeProject ?? ""] = ProjectView(
            activeWorkspace: state.activeWorkspace, focusedWorkspace: state.focusedWorkspace)
        state.previousProject = ProjectSlot(state.activeProject)
        state.activeProject = p
        guard let view = state.projectViews[p ?? ""] else { return }
        let present = Set(displays.map(\.id))
        for (d, ws) in view.activeWorkspace where present.contains(d) && display(of: ws).id == d {
            state.activeWorkspace[d] = ws
        }
        if let ws = view.focusedWorkspace, state.activeWorkspace.values.contains(ws) {
            state.focusedWorkspace = ws
        } else if let ws = state.focusedWorkspace, !state.activeWorkspace.values.contains(ws) {
            state.focusedWorkspace = state.activeWorkspace[display(of: ws).id]
        }
    }

    /// The workspace a target names: `next|prev` cycle the focused display's workspaces, `back` is the previous
    /// workspace (nil before any switch).
    private func workspace(_ target: Command.WorkspaceTarget) -> String? {
        switch target {
        case .named(let n): return n
        case .cycle(let dir):
            let list = workspaces(on: display(of: focusedWorkspace))
            guard !list.isEmpty else { return nil }
            let i = list.firstIndex(of: focusedWorkspace) ?? 0
            return list[(i + (dir == .next ? 1 : -1) + list.count) % list.count]
        case .backAndForth: return state.previousWorkspace
        }
    }

    private func showWorkspace(_ ws: String) {
        ensureKnown(ws)
        if state.focusedWorkspace != ws {
            onLog?("workspace \(focusedWorkspace) -> \(ws)")
            state.previousWorkspace = state.focusedWorkspace
        }
        state.activeWorkspace[display(of: ws).id] = ws
        state.focusedWorkspace = ws
    }

    private func focusedManagedWindow() -> WindowID? {
        if let target { return state.windows[target] != nil ? target : nil }
        guard let id = windowSystem.focusedWindow(), let r = state.windows[id], isVisible(r) else { return nil }
        return id
    }

    private func focus(_ id: WindowID) {
        windowSystem.focus(id)
        rememberFocus(id)
    }

    private func rememberFocus(_ id: WindowID) {
        guard let r = state.windows[id] else { return }
        if browsing == nil {
            focusHistory.removeAll { $0 == id }
            focusHistory = Array(([id] + focusHistory).prefix(config.focusHistory + 1))
        }
        state.lastFocused[State.focusKey(project: state.activeProject, workspace: r.workspace)] = id
    }

    /// The window last focused in this workspace under the active project, else the first one.
    private func focusBest(in ws: String) {
        // A fullscreen window counts too: focusing it switches to its Space.
        let fullscreen = state.windows
            .filter { $0.value.workspace == ws && isVisible($0.value) && facts[$0.key]?.isFullscreen == true }
            .sorted { $0.value.seq < $1.value.seq }.map(\.key)
        let candidates = visibleWindows(in: ws) + fullscreen
        if let id = state.lastFocused[State.focusKey(project: state.activeProject, workspace: ws)],
            candidates.contains(id)
        {
            focus(id)
        } else if let id = candidates.first {
            focus(id)
        }
    }

    /// Visible, non-floating windows of a workspace, in tile order.
    private func tiledWindows(in ws: String) -> [WindowID] {
        visibleWindows(in: ws).filter { state.windows[$0]?.floating == false }
    }

    private func newestWindow(app: String, owner: String?) -> WindowID? {
        state.windows.filter { $0.value.app == app && $0.value.owner == owner && facts[$0.key]?.isFrozen == false }
            .max { $0.value.seq < $1.value.seq }?.key
    }

    /// Launches the active project's autostart apps that belong to one of `workspaces` and have no window yet.
    private func autostart(in workspaces: Set<String>) {
        guard let p = state.activeProject, let project = config.project(p) else { return }
        let linker = Linker(config: config)
        for ref in project.apps where ref.autostart {
            guard let ws = linker.workspace(app: ref.app, project: p), workspaces.contains(ws),
                let def = config.apps[ref.app],
                !state.windows.values.contains(where: { $0.owner == p && $0.app == ref.app })
            else { continue }
            _ = launch(def, ref: ref, project: p)
        }
    }

    /// With `url`, the link is appended to the command, and the launch happens even if one is pending:
    /// the link must not get lost.
    private func launch(_ def: AppDef, ref: ProjectAppRef, project: String, url: String? = nil) -> String? {
        guard let template = def.launch else { return "app '\(def.id)' has no launch command" }
        if url == nil, pendingLaunches.contains(where: { $0.app == def.id && $0.project == project }) { return nil }
        var command = template
            .replacingOccurrences(of: "{project}", with: project)
            .replacingOccurrences(of: "{open}", with: ref.open.map(Self.shellQuote).joined(separator: " "))
        if let url { command += " " + Self.shellQuote(url) }
        onLog?("launch \(def.id) for \(project): \(command)")
        launcher.run(command, environment: ["FOCI_PROJECT": project])
        pendingLaunches.append(PendingLaunch(project: project, app: def.id, at: clock.now()))
        return nil
    }

    static func shellQuote(_ s: String) -> String {
        if s.hasPrefix("~/") {
            let rest = s.dropFirst(2).replacingOccurrences(of: "\"", with: "\\\"")
                .replacingOccurrences(of: "$", with: "\\$").replacingOccurrences(of: "`", with: "\\`")
            return "\"$HOME/\(rest)\""
        }
        return "'" + s.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    /// Moves every window to its planned frame. Shown windows first to reduce flicker.
    private func apply() {
        let planner = Planner(displays: displays, gap: config.gap, accordionPadding: config.accordionPadding)
        let targets = planner.plan(
            records: state.windows, facts: facts, isVisible: isVisible, displayOf: display(of:),
            layoutOf: layout(of:), frontOf: front(of:))
        for t in targets {
            guard let f = facts[t.id], !f.frame.isClose(to: t.frame) else { continue }
            windowSystem.setFrame(t.id, t.frame)
            facts[t.id]?.frame = t.frame
        }
    }

    private func finish(_ before: State) {
        if state != before { store.save(state) }
        onChange?()
    }

    /// Puts every managed window back on screen. Called on quit so nothing stays parked.
    public func restoreAll() {
        guard !displays.isEmpty else { return }
        let planner = Planner(displays: displays, gap: config.gap, accordionPadding: config.accordionPadding)
        let targets = planner.plan(
            records: state.windows, facts: facts, isVisible: { _ in true }, displayOf: display(of:),
            layoutOf: layout(of:), frontOf: front(of:))
        for t in targets {
            guard let f = facts[t.id], !f.frame.isClose(to: t.frame) else { continue }
            windowSystem.setFrame(t.id, t.frame)
        }
    }
}
