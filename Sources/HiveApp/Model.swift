import Foundation
import HiveCore
import SwiftUI

extension Session {
    /// Project abbreviation like abbr() in the dashboard.
    var abbr: String {
        if let i = name.firstIndex(of: "."), i != name.startIndex { return String(name[..<i]) }
        let p = (project.isEmpty ? (group.isEmpty ? "?" : group) : project).filter { $0.isLetter || $0.isNumber }
        return String(p.prefix(2))
    }
}

/// Classification from HiveCore (SessionStatus) plus color for the card.
struct Status {
    let core: SessionStatus
    let color: Color
    let solid: Bool

    var rank: Int { core.rank }
    var cls: String { core.cls }
    var label: String { core.label }
    var why: String? { core.why }

    private static var look: [String: (Color, Bool)] { [
        "need": (Hive.need, true), "block": (Hive.block, true), "busy": (Hive.busy, true),
        "wait": (Hive.wait, true), "shell": (Hive.shell, false), "agent": (Hive.ink2, false),
        "off": (Hive.off, false), "idle": (Hive.idle, false), "handover": (Hive.busy, false),
    ] }

    init(_ s: Session, tmuxCommand: String? = nil) {
        core = SessionStatus(s, tmuxCommand: tmuxCommand)
        (color, solid) = Self.look[core.cls] ?? (Hive.idle, false)
    }
}

@MainActor
final class StateStore: ObservableObject {
    @Published private(set) var sessions: [Session] = []
    @Published private(set) var error: String?
    /// Clock for "x min ago", published at most every `clockEvery` seconds, even when the data doesn't change
    @Published private(set) var now = Date()
    /// Activity the overview sorts by, retaken once a minute so cards don't jump on every work step
    @Published private(set) var sortActivity = ActivitySnapshot()
    /// What each session did in the last hour (trace in the list rows), kept across restarts
    @Published private(set) var trace = StateStore.loadTrace()
    static let resortEvery: TimeInterval = 60
    /// CPU load per session `id` in percent of one core (see ProcessLoad), rounded to 10; only sessions worth showing
    @Published private(set) var load: [String: Double] = [:]
    static let cores = ProcessInfo.processInfo.activeProcessorCount
    static let loadEvery: TimeInterval = 10
    private var loadSampledAt = Date.distantPast
    /// Processes from Hive's terminals that outlived their session and hold a lot of memory (see Leftovers)
    @Published private(set) var leftovers: [Leftovers.Group] = []
    static let leftoversEvery: TimeInterval = 30
    private var leftoversSampledAt = Date.distantPast
    static let clockEvery: TimeInterval = 10
    /// Running tmux sessions with their command and pane IDs (fetched once per query)
    @Published private(set) var tmuxPanes = Tmux.Panes()
    /// Session `id` → its tmux session (see TmuxMatch)
    @Published private(set) var tmuxOf: [String: String] = [:]
    /// Selected session (name). `--select <name>` selects one at startup (for trying things out).
    @Published var selected: String? = {
        let args = CommandLine.arguments
        guard let i = args.firstIndex(of: "--select"), i + 1 < args.count else { return nil }
        return args[i + 1]
    }()
    /// Notifications and dock badge; the store holds it because the notification center only holds its delegate weakly
    let notifier = Notifier()
    /// Favorites (names), stored under `pinned` (formerly the "Pinned" bar; old pins thereby become favorites)
    @Published private(set) var favorites: [String] = UserDefaults.standard.stringArray(forKey: "pinned") ?? []
    /// Preset for the "New Session" dialog (nil = closed)
    @Published var newPreset: NewSessionPreset?
    /// "New Project" dialog open
    @Published var newProjectOpen = false
    /// Each increment asks the terminal of the selection for keyboard focus (see TmuxTerminal)
    @Published private(set) var focusRequest = 0
    /// Open confirmation for "Close…"/"Restart…"
    @Published var closeRequest: CloseRequest?
    /// Open confirmation for "Force Quit…"
    @Published var forceQuitRequest: ForceQuitRequest?
    /// Open confirmation for "Remove from List…" (offline session)
    @Published var removeRequest: Session?
    /// Notice shown as an alert (e.g. session not finished after 15 s)
    @Published var notice: String?
    /// Keep the Mac awake: off, while sessions work or always (title bar switch), stored under `keepAwakeMode`;
    /// the older switch `keepAwake` (on/off) still counts until the first change
    @Published var keepAwake: KeepAwake.Mode = UserDefaults.standard.string(forKey: "keepAwakeMode").flatMap(KeepAwake.Mode.init)
        ?? (UserDefaults.standard.object(forKey: "keepAwake") as? Bool == false ? .off : .whileWorking) {
        didSet {
            UserDefaults.standard.set(keepAwake.rawValue, forKey: "keepAwakeMode")
            updateSleepGuard()
        }
    }
    /// The Mac is currently kept awake
    @Published private(set) var holdingAwake = false
    private let sleepGuard = SleepGuard()
    /// "Sleep When Done" (title bar switch): one-shot, not stored
    @Published private(set) var sleepWhenDone = SleepWhenDone()
    /// Incremented after a restart: the terminal attaches to the new tmux session of the same name
    @Published private(set) var terminalEpoch = 0

    /// Parsed transcript tails; only changed transcripts are parsed again on a refresh
    private let transcripts = TranscriptCache()
    private var timer: Timer?
    private var watcher: Watcher?
    private var refreshing = false
    private var again = false
    /// the start selection (SessionOrder.initial) is made once, with the first sessions
    private var pickedInitial = false

    init() {
        notifier.onSelect = { [weak self] name in self?.selected = name }
        Task { await refresh() }
        // Register, handover, and transcripts report changes immediately; the tick catches
        // finished processes, tmux, and the "x min ago" display.
        let home = StateBuilder.defaultClaudeHome
        // at most one rebuild per second while sessions write their transcripts
        watcher = Watcher(paths: ["sessions", "handover", "projects"].map { "\(home)/\($0)" }, delay: 1) { [weak self] in
            Task { @MainActor in await self?.refresh() }
        }
        timer = Timer.scheduledTimer(withTimeInterval: 2, repeats: true) { [weak self] _ in
            Task { await self?.refresh() }
        }
        #if DEBUG
        // for trying it out in a test instance: HIVE_SLEEP_WHEN_DONE=1 arms the switch at launch
        if ProcessInfo.processInfo.environment["HIVE_SLEEP_WHEN_DONE"] != nil { setSleepWhenDone(true) }
        #endif
    }

    /// Reload immediately after creating, instead of waiting up to 2 s.
    func refreshSoon() { Task { await refresh() } }

    func refresh() async {
        // If a rebuild is already running, queue exactly one more after it
        if refreshing { again = true; return }
        refreshing = true
        repeat {
            again = false
            let cache = transcripts
            let (state, panes) = await Task.detached { (StateBuilder.build(cache: cache), Tmux.panes()) }.value
            // Hive's own `claude -p` processes (keeper.voice, keeper.broadcast) register like sessions; they aren't
            let shown = state.sessions.filter { s in
                !Brain.names.contains(s.name) && (s.pid.map { !Brain.ownPIDs.contains($0) } ?? true)
            }
            if shown != sessions { sessions = shown }
            // @Published reports every assignment, so only assign real changes (each one redraws the whole UI)
            let err = state.sessions.isEmpty && !state.errors.isEmpty ? state.errors.joined(separator: "\n") : nil
            if err != error { error = err }
            if panes != tmuxPanes { tmuxPanes = panes }
            let match = TmuxMatch.resolve(sessions, tmuxSessions: Set(panes.commands.keys), sessionOfPane: panes.sessionOfPane)
            if match != tmuxOf { tmuxOf = match }
            if !pickedInitial, !displaySessions.isEmpty {
                pickedInitial = true
                if selected == nil { selected = initialSelection() }
            }
            stepSleepWhenDone()
            notifier.update(needs, selected: selected)
            updateSleepGuard()
            // the time labels are minute-grained ("5 min"), so publishing the clock every 10 s is enough
            let t = Date()
            if t.timeIntervalSince(now) >= Self.clockEvery { now = t }
            var snap = sortActivity
            snap.update(sessions, now: t, every: Self.resortEvery)
            if snap != sortActivity { sortActivity = snap }
            var tr = trace
            let kinds = Dictionary(displaySessions.map { ($0.name, ActivityTrace.Kind(status($0).core)) },
                                   uniquingKeysWith: { a, _ in a })
            if tr.record(kinds, at: t) {
                trace = tr
                Self.saveTrace(tr)
            }
            if t.timeIntervalSince(loadSampledAt) >= Self.loadEvery {
                loadSampledAt = t
                await sampleLoad()
            }
            if t.timeIntervalSince(leftoversSampledAt) >= Self.leftoversEvery {
                leftoversSampledAt = t
                await sampleLeftovers()
            }
        } while again
        refreshing = false
    }

    /// One file per app instance, so a test instance doesn't mix its trace into the real one
    private static let traceURL: URL = {
        let dir = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appending(path: "hive")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir.appending(path: "activity-\(Bundle.main.bundleIdentifier ?? "hive").json")
    }()

    private static func loadTrace() -> ActivityTrace {
        (try? Data(contentsOf: traceURL)).flatMap { try? JSONDecoder().decode(ActivityTrace.self, from: $0) } ?? ActivityTrace()
    }

    private static func saveTrace(_ tr: ActivityTrace) {
        try? JSONEncoder().encode(tr).write(to: traceURL, options: .atomic)
    }

    /// One `ps` for all running sessions; measuring costs CPU itself, so it runs less often than the refresh.
    private func sampleLoad() async {
        let roots = sessions.filter(\.alive).compactMap { s in s.pid.map { (id: s.id, pid: $0) } }
        let pids = roots.map(\.pid)
        let byPid = await Task.detached { ProcessLoad.sample(roots: pids) }.value
        var m: [String: Double] = [:]
        for r in roots {
            // rounded, so small changes don't redraw the UI
            guard let cpu = byPid[r.pid].map({ ($0 / 10).rounded() * 10 }), ProcessLoad.share(cpu, cores: Self.cores) != nil else { continue }
            m[r.id] = cpu
        }
        if m != load { load = m }
    }

    private func sampleLeftovers() async {
        let socket = Tmux.socket
        let found = await Task.detached { Leftovers.sample(socket: socket) }.value
        if found != leftovers { leftovers = found }
        notifier.leftovers(found)
    }

    /// "Quit" in the leftovers popover: SIGTERM, then SIGKILL, only for the processes seen at the last look.
    func quitLeftovers(_ groups: [Leftovers.Group]) {
        Task {
            let procs = groups.flatMap(\.processes)
            let errors = await withTaskGroup(of: String?.self) { tasks in
                for (pid, started) in procs {
                    tasks.addTask { await ProcessControl.forceQuit(pid: pid, started: started) }
                }
                var out: [String] = []
                for await e in tasks { if let e { out.append(e) } }
                return out
            }
            if !errors.isEmpty { notice = "Could not quit every leftover process:\n" + errors.sorted().joined(separator: "\n") }
            leftoversSampledAt = .distantPast
            await sampleLeftovers()
        }
    }

    /// Arms or disarms "Sleep When Done"; turning it off also ends a running grace period.
    func setSleepWhenDone(_ on: Bool) {
        var s = sleepWhenDone
        if on { s.arm() } else { s.cancel() }
        sleepWhenDone = s
        stepSleepWhenDone()
        updateSleepGuard()
    }

    func sleepNow() {
        setSleepWhenDone(false)
        // for trying it out without putting the Mac to sleep
        if ProcessInfo.processInfo.environment["HIVE_SLEEP_DRYRUN"] != nil {
            notice = "The Mac would go to sleep now."
            FileHandle.standardError.write(Data("hive: would sleep now\n".utf8))
            return
        }
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/pmset")
        p.arguments = ["sleepnow"]
        try? p.run()
    }

    private func stepSleepWhenDone() {
        var s = sleepWhenDone
        let sleep = s.update(working: KeepAwake.working(displaySessions.map { status($0).core }), now: Date())
        if s != sleepWhenDone { sleepWhenDone = s }
        // whoever waits for Mika gets its push before the Mac sleeps, not only after the away time
        notifier.leaving = s.deadline != nil
        if sleep { sleepNow() }
    }

    private func updateSleepGuard() {
        // armed, the Mac has to stay awake until the work is done, whatever the Keep Awake switch says
        let mode: KeepAwake.Mode = sleepWhenDone.armed ? .whileWorking : keepAwake
        sleepGuard.hold(KeepAwake.reason(mode: mode, statuses: displaySessions.map { status($0).core }))
        if sleepGuard.isHolding != holdingAwake { holdingAwake = sleepGuard.isHolding }
    }

    /// Status with a view of tmux (see Status.init).
    func status(_ s: Session) -> Status { Status(s, tmuxCommand: tmux(s).flatMap { tmuxPanes.commands[$0] }) }

    /// Sessions with rank 0 by name, for notifications and the dock badge. For duplicate names
    /// the first entry with rank 0 counts (a dead entry doesn't hide the live one).
    var needs: [String: AttentionTracker.Need] {
        var m: [String: AttentionTracker.Need] = [:]
        for s in displaySessions where m[s.name] == nil {
            let st = status(s).core
            guard st.rank == 0 else { continue }
            m[s.name] = AttentionTracker.Need(reason: st.reason ?? st.label, confirmAfter: st.waitsAtStart ? 3 : 0)
        }
        return m
    }

    /// Jump key ⌘H: to the longest-waiting session, cursor into the terminal; each further press to the next.
    func jumpToWaiting() {
        let waiting = displaySessions.map { ($0, status($0)) }.filter { $0.1.rank == 0 }
        var seen = Set<String>()
        let names = SessionOrder.sorted(waiting, session: { $0.0 }, status: { $0.1.core }, labels: labels)
            .map(\.0.name).filter { seen.insert($0).inserted }
        guard !names.isEmpty else { return }
        // without a tmux terminal (e.g. iTerm) there's no focus to grab: then move straight to the next one
        let hasTerminal = displaySessions.contains { $0.name == selected && tmux($0) != nil }
        let focused = NSApp.keyWindow?.firstResponder is HiveTerminalView || !hasTerminal
        selected = SessionOrder.nextWaiting(candidates: names, selected: selected, terminalFocused: focused)
        focusRequest += 1
    }

    /// ⌥ + arrow keys: select a session and put the cursor into its terminal.
    func selectAndFocus(_ name: String) {
        selected = name
        focusRequest += 1
    }

    /// tmux session of this session in the hive server, nil = none.
    /// Cards that come only from tmux (displaySessions) carry the tmux name itself.
    func tmux(_ s: Session) -> String? {
        if let t = tmuxOf[s.id] { return t }
        let isExtra = s.pid == nil && !s.hasHandover && !sessions.contains { $0.id == s.id }
        return isExtra && tmuxPanes.commands[s.name] != nil ? s.name : nil
    }

    /// Folder of a session: its cwd, or for sessions known only from tmux the pane's path.
    func cwd(_ s: Session) -> String? {
        if let c = s.cwd, !c.isEmpty { return c }
        return tmux(s).flatMap { tmuxPanes.paths[$0] }
    }

    /// Names of running sessions (alive in the registry or in tmux), for name and prefix suggestions.
    var runningNames: Set<String> {
        Set(displaySessions.filter { $0.alive == true || tmux($0) != nil }.map(\.name)).union(tmuxPanes.commands.keys)
    }

    /// Sessions from hive plus tmux sessions that hive doesn't know yet (no register, no handover).
    var displaySessions: [Session] {
        let known = Set(sessions.map(\.name)).union(tmuxOf.values)
        let extra = Set(tmuxPanes.commands.keys).subtracting(known).sorted().map { name in
            Session(name: name, group: SessionNaming.prefix(name) ?? name, isPm: name.hasSuffix(".pm"))
        }
        return sessions + extra
    }

    func isFavorite(_ name: String) -> Bool { favorites.contains(name) }

    private func initialSelection() -> String? {
        let sorted = SessionOrder.sorted(displaySessions, session: { $0 }, status: { status($0).core },
                                         labels: labels, activity: sortActivity.times)
        return SessionOrder.initial(sorted.map { (name: $0.name, rank: status($0).rank, favorite: isFavorite($0.name)) })
    }

    /// Star or right-click menu: toggle favorite on/off, stored under `pinned`.
    func toggleFavorite(_ name: String) {
        favorites = Favorites.toggling(name, in: favorites)
        UserDefaults.standard.set(favorites, forKey: "pinned")
    }

    /// Project name per group, like groupLabels() in the dashboard (the PM determines the name).
    var labels: [String: String] {
        var m: [String: String] = [:]
        for s in sessions {
            if m[s.groupKey] == nil { m[s.groupKey] = s.project.isEmpty ? s.groupKey : s.project }
            if s.isPm, !s.project.isEmpty { m[s.groupKey] = s.project }
        }
        return m
    }

    /// Color per group: groups alphabetically, palette in order. Fetch once for many sessions.
    func groupColors(_ labels: [String: String]) -> [String: Color] {
        var m: [String: Color] = [:]
        for (i, key) in labels.keys.sorted().enumerated() {
            m[key] = Hive.isMono ? Hive.ink : Color(nsColor: NSColor(hex: Hive.palette[i % Hive.palette.count]))
        }
        return m
    }

    /// Color for groups without a project name (pure tmux sessions)
    static let fallbackColor = Color(nsColor: NSColor(hex: 0x1B1B1B))

    func color(for group: String) -> Color { groupColors(labels)[group] ?? Self.fallbackColor }

    /// Jumps to the session's iTerm tab. Returns an error message or nil.
    func focusInITerm(_ s: Session) async -> String? {
        guard let pid = s.pid else { return "No PID" }
        if s.kind == "bg" { return "Background session without a window" }
        return await Task.detached { Focus.focus(pid: pid) }.value
    }

    /// The session's handover without frontmatter, like in the dashboard's sidebar. nil if there isn't one.
    func handover(_ name: String) async -> String? {
        await Task.detached { Handover.body(name) }.value
    }

    // MARK: Control session (only sessions in tmux)

    /// Reply field of the card: type text and send. Returns an error message or nil.
    /// `images`: PNG data, pasted into the session before the text (Tmux.pasteImages)
    func reply(_ raw: String, images: [Data] = [], to s: Session) async -> String? {
        let text = SessionControl.replyText(raw)
        guard text != nil || !images.isEmpty else { return nil }
        guard let t = tmux(s) else { return "Not running in Hive" }
        // the field also shows while the session works: a choice dialog that isn't known yet would take the text
        guard await dialog(s) == nil else { return "A choice is open in the terminal" }
        let e = await Task.detached { () -> String? in
            if let e = Tmux.pasteImages(images, into: t) { return e }
            guard let text else { return Tmux.key("Enter", into: t) }
            return Tmux.type(text, into: t)
        }.value
        refreshSoon()
        return e
    }

    /// Reply button in the card (multiple-choice question or approval). Returns a message or nil.
    func answer(_ a: ScreenDialog.Answer, known: [String], to s: Session) async -> String? {
        guard let t = tmux(s) else { return "Not running in Hive" }
        let e = await Task.detached { Tmux.answer(a, known: known, in: t) }.value
        refreshSoon()
        return e
    }

    /// Dialog currently showing on the session's screen (read-only), nil = none.
    func dialog(_ s: Session) async -> ScreenDialog? {
        guard let t = tmux(s) else { return nil }
        return await Task.detached { Tmux.capture(t).flatMap(ScreenDialog.parse) }.value
    }

    /// "Write Handover" menu item: `/handover` + Enter.
    func writeHandover(_ s: Session) { typeCommand("/handover", into: s) }

    /// "Remote Control" menu item: `/remote-control` + Enter, so the session can be continued on claude.ai or the phone.
    /// While it is connected, the item ends it instead.
    func remoteControl(_ s: Session) {
        guard s.remoteControl else { return typeCommand("/remote-control", into: s) }
        guard let t = tmux(s) else { return }
        Task {
            if let e = await Task.detached(operation: { Tmux.endRemoteControl(in: t) }).value {
                notice = "\(s.name): \(e)"
            }
            refreshSoon()
        }
    }

    private func typeCommand(_ command: String, into s: Session) {
        guard let t = tmux(s) else { return }
        Task {
            if let e = await Task.detached(operation: { Tmux.type(command, into: t) }).value {
                notice = "Could not write to \(s.name): \(e)"
            }
            refreshSoon()
        }
    }

    /// "Close…"/"Restart…" menu item: get confirmation first (ContentView shows the dialog).
    func requestClose(_ s: Session, restart: Bool) {
        guard let t = tmux(s) else { return }
        closeRequest = CloseRequest(session: s, tmux: t, restart: restart)
    }

    /// Type `/exit`, wait up to 15 s for the agent to be gone, then end the tmux session.
    /// On restart, afterwards start `claude -n <name>` in the same folder under the same name.
    func close(_ r: CloseRequest) {
        let s = r.session, t = r.tmux
        let dir = s.cwd ?? tmuxPanes.paths[t]
        Task {
            if let e = await Task.detached(operation: { Tmux.type("/exit", into: t) }).value {
                notice = "Could not write to \(s.name): \(e)"
                return
            }
            let gone = await SessionControl.waitUntil(timeout: 15, interval: 0.5) {
                await self.refresh()
                let aliveNow = self.sessions.first { $0.id == s.id }?.alive == true
                return SessionControl.hasExited(wasAlive: s.alive, aliveNow: aliveNow,
                                                paneCommand: self.tmuxPanes.commands[t])
            }
            guard gone else {
                notice = "\(s.name) is still running after 15 s. Its terminal stays open."
                return
            }
            if tmuxPanes.commands[t] != nil,
               let e = await Task.detached(operation: { Tmux.kill(t) }).value {
                notice = "Could not close the terminal of \(s.name): \(e)"
                return
            }
            if r.restart {
                guard let dir, !dir.isEmpty else {
                    notice = "No folder known for \(s.name), so it was not restarted."
                    return
                }
                if let e = await Task.detached(operation: { Tmux.newSession(name: s.name, dir: dir, submit: true) }).value {
                    notice = "Could not restart \(s.name): \(e)"
                    return
                }
                // same tmux name: the terminal needs to reattach
                terminalEpoch += 1
                selected = s.name
            }
            await refresh()
        }
    }

    /// "Wake Up" menu item for offline sessions: start `claude -n <name>` in Hive (tmux), in its
    /// last folder; the start hook loads its handover. Reuses a tmux session of that name with a shell in front.
    func wakeUp(_ s: Session) {
        Task {
            if let e = await wake(s.name) {
                notice = "Could not wake up \(s.name): \(e)"
                return
            }
            selected = s.name
        }
    }

    /// Starts an offline session again (menu item and broadcast field). Folder: its last one, else the one of its
    /// newest transcript, else its project's from ~/.claude/project-info. With `task`, that is its first prompt.
    /// Returns why it did not start, or nil.
    func wake(_ name: String, task: String? = nil) async -> String? {
        if let cmd = tmuxPanes.commands[name] {
            guard SessionStatus.isShell(cmd) else { return "already has a terminal in Hive running \(cmd)" }
            let line = SessionControl.claudeCommand(name, task: task)
            if let e = await Task.detached(operation: { Tmux.type(line, into: name) }).value { return e }
        } else {
            let s = sessions.first { $0.name == name }
            if s?.alive == true { return "already running" }
            let known = s?.cwd.flatMap { $0.isEmpty || !FileManager.default.fileExists(atPath: $0) ? nil : $0 }
            let project = s?.project
            guard let dir = await Task.detached(operation: {
                known ?? SessionFolder.find(name)
                    ?? ProjectInfo.folder(forSession: name, project: project, in: ProjectInfo.loadAll())
            }).value else {
                return "no folder known: no transcript in the last 90 days and no project file"
            }
            if let e = await Task.detached(operation: { Tmux.newSession(name: name, dir: dir, submit: true, task: task) }).value {
                return e
            }
            terminalEpoch += 1
        }
        await refresh()
        return nil
    }

    /// "Remove from List…" on an offline session: archive its handover, which is all that keeps it listed.
    func remove(_ s: Session) {
        do {
            _ = try Handover.archive(s.name)
            if isFavorite(s.name) { toggleFavorite(s.name) }
            if selected == s.name { selected = nil }
        } catch {
            notice = "Could not remove \(s.name): \(error.localizedDescription)"
        }
        refreshSoon()
    }

    /// "Force Quit…" menu item: remember the process (PID + start time), then confirm.
    func requestForceQuit(_ s: Session) {
        guard let pid = s.pid else { return }
        guard let started = ProcessControl.startTime(pid) else {
            notice = "\(s.name) is no longer running."
            refreshSoon()
            return
        }
        forceQuitRequest = ForceQuitRequest(session: s, pid: pid, started: started)
    }

    /// Ends the process by PID (SIGTERM, then SIGKILL). Its terminal, if any, stays open.
    func forceQuit(_ r: ForceQuitRequest) {
        Task {
            if let e = await ProcessControl.forceQuit(pid: r.pid, started: r.started) {
                notice = "Could not force quit \(r.session.name): \(e)"
            }
            await refresh()
        }
    }
}

/// Confirmation for "Force Quit…" (ContentView shows the dialog).
struct ForceQuitRequest: Identifiable {
    let session: Session
    let pid: Int
    let started: Date

    var id: String { session.id }
    var title: String { "Force quit \(session.name)?" }
    var message: String {
        let what = "Ends the process (PID \(pid)) without /exit. Unsaved work in the session is lost."
        let warnings = SessionControl.closeWarnings(session).map { $0 + "." }
        return ([what] + warnings).joined(separator: "\n")
    }
}

/// Confirmation for "Close…"/"Restart…" (ContentView shows the dialog).
struct CloseRequest: Identifiable {
    let session: Session
    /// tmux session at the time of the request
    let tmux: String
    let restart: Bool

    var id: String { session.id }
    var title: String { "\(restart ? "Restart" : "Close") \(session.name)?" }
    var message: String {
        let what = restart
            ? "Types /exit, closes its terminal and starts claude -n \(session.name) again in the same folder."
            : "Types /exit and closes its terminal."
        let warnings = SessionControl.closeWarnings(session).map { $0 + "." }
        return ([what] + warnings).joined(separator: "\n")
    }
}
