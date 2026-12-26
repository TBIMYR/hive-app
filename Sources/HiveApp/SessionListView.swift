import SwiftUI
import HiveCore

/// "List" view, the calm overview to read: Favorites on top, then one section per project (ProjectSections:
/// the most urgent first) under a small header with counters, offline collapsed at the end. Flat rows on the
/// background, no card surfaces; workers are indented under their PM (SessionTree). A row has the project's
/// monogram, name and task, below them the status as a pill and what happens right now, on the right the last
/// hour in twelve boxes (ActivityTrace).
struct SessionListView: View {
    @EnvironmentObject private var store: StateStore
    /// Favorites, already sorted (SessionOrder), including offline
    let favorites: [OverviewItem]
    /// Remaining sessions, already sorted (SessionOrder), without favorites
    let items: [OverviewItem]
    @Binding var showOffline: Bool

    /// The rows under one header
    struct Block: Identifiable {
        enum Kind { case favorites, project, offline }
        let kind: Kind
        let key: String
        let rows: [SessionTree.Row<OverviewItem>]
        var id: String { "\(kind)-\(key)" }
        var sessions: [OverviewItem] { rows.map(\.item) }
    }

    /// The view's blocks in order; also gives the arrow keys the shown order (OverviewView.shownOrder).
    static func blocks(favorites: [OverviewItem], items: [OverviewItem]) -> [Block] {
        func tree(_ part: [OverviewItem]) -> [SessionTree.Row<OverviewItem>] { SessionTree.grouped(part, session: \.session) }
        var out: [Block] = []
        if !favorites.isEmpty { out.append(Block(kind: .favorites, key: "", rows: tree(favorites))) }
        let sections = ProjectSections.split(items.filter { $0.status.rank < 3 }, key: { $0.session.groupKey },
                                             rank: { $0.status.rank })
        out += sections.map { Block(kind: .project, key: $0.key, rows: tree($0.items)) }
        let offline = items.filter { $0.status.rank == 3 }
        if !offline.isEmpty { out.append(Block(kind: .offline, key: "", rows: tree(offline))) }
        return out
    }

    var body: some View {
        let all = Self.blocks(favorites: favorites, items: items)
        LazyVStack(alignment: .leading, spacing: 0) {
            ForEach(Array(all.enumerated()), id: \.element.id) { i, b in
                header(b)
                    .padding(.horizontal, 10)
                    .padding(.top, i == 0 ? 2 : 28).padding(.bottom, 8)
                if b.kind != .offline || showOffline {
                    VStack(spacing: 2) {
                        ForEach(Array(b.rows.enumerated()), id: \.element.item.id) { j, r in
                            row(r, afterHead: j > 0 && b.rows[j - 1].depth == 0, tagProject: b.kind != .project)
                        }
                    }
                }
            }
        }
    }

    @ViewBuilder
    private func header(_ b: Block) -> some View {
        switch b.kind {
        case .favorites:
            ListHeader(title: "Favorites", items: b.sessions) {
                Image(systemName: "star.fill").font(.hive(size: 9, weight: .bold)).foregroundStyle(Hive.muted)
            }
        case .project:
            let first = b.sessions[0]
            ListHeader(title: first.project, items: b.sessions) { Circle().fill(first.color).frame(width: 7, height: 7) }
        case .offline:
            ListHeader(title: "Offline", items: b.sessions, expanded: $showOffline) {
                Circle().fill(Hive.off).frame(width: 7, height: 7)
            }
        }
    }

    private func row(_ r: SessionTree.Row<OverviewItem>, afterHead: Bool, tagProject: Bool) -> some View {
        let it = r.item
        let indent: CGFloat = r.depth > 0 ? Self.indent : 0
        return SessionRow(item: it, isSelected: it.name == store.selected, nameWidth: SessionRow.nameWidth - indent,
                          indent: indent, tagProject: tagProject,
                          boxes: store.trace.boxes(it.name, now: store.now)) { store.toggleFavorite(it.name) }
            .onTapGesture { store.selected = it.name }
            .sessionMenu(store, it.session)
            .navFrame(it.name)
            .overlay(alignment: .leading) {
                if r.depth > 0 {
                    TreeLine(isFirst: afterHead, isLast: r.isLastInGroup)
                        .stroke(Hive.hair2, style: StrokeStyle(lineWidth: 1, lineCap: .round))
                        .frame(width: indent + SessionRow.padX)
                        .allowsHitTesting(false)
                }
            }
    }

    /// Indentation of workers under their PM
    static let indent: CGFloat = 26
}

/// Small header in capitals: a mark (project color, star), the name, how many sessions there are and how many
/// of them need you or work. With `expanded` a click folds the block (Offline).
private struct ListHeader<Mark: View>: View {
    let title: String
    let items: [OverviewItem]
    var expanded: Binding<Bool>? = nil
    @ViewBuilder let mark: Mark

    var body: some View {
        let needs = items.filter { $0.status.rank == 0 }.count
        let working = items.filter { $0.status.rank == 1 }.count
        HStack(spacing: 8) {
            mark.frame(width: 10)
            Text(title.uppercased()).font(.hive(size: 11, weight: .semibold)).tracking(0.9)
                .foregroundStyle(Hive.ink2).lineLimit(1)
            Text("\(items.count)").font(.hive(size: 11, weight: .medium)).foregroundStyle(Hive.muted).monospacedDigit()
            if needs > 0 { CountPill(text: "\(needs) needs you", color: Hive.need) }
            if working > 0 { CountPill(text: "\(working) working", color: Hive.busy) }
            if let expanded {
                Image(systemName: expanded.wrappedValue ? "chevron.down" : "chevron.right")
                    .font(.hive(size: 9, weight: .bold)).foregroundStyle(Hive.muted)
            }
            Spacer(minLength: 0)
        }
        .contentShape(Rectangle())
        .onTapGesture { expanded?.wrappedValue.toggle() }
    }
}

private struct CountPill: View {
    let text: String
    let color: Color

    var body: some View {
        Text(text).font(.hive(size: 10.5, weight: .semibold)).foregroundStyle(color).monospacedDigit()
            .padding(.horizontal, 7).padding(.vertical, 2)
            .background(Capsule().fill(color.opacity(0.12)))
    }
}

/// Line from the PM's monogram down to its workers: the first worker extends it up into the PM's row,
/// the last one ends it in a short curve towards its own monogram.
private struct TreeLine: Shape {
    let isFirst: Bool
    let isLast: Bool

    func path(in rect: CGRect) -> Path {
        let x = rect.minX + SessionRow.padX + SessionRow.monogram / 2
        // 2 pt row spacing plus the PM row below its monogram
        let top = isFirst ? rect.minY - 12 : rect.minY
        let end = rect.maxX - 3
        var p = Path()
        p.move(to: CGPoint(x: x, y: top))
        if isLast {
            p.addLine(to: CGPoint(x: x, y: rect.midY - 6))
            p.addQuadCurve(to: CGPoint(x: x + 6, y: rect.midY), control: CGPoint(x: x, y: rect.midY))
        } else {
            p.addLine(to: CGPoint(x: x, y: rect.maxY))
            p.move(to: CGPoint(x: x, y: rect.midY))
        }
        p.addLine(to: CGPoint(x: end, y: rect.midY))
        return p
    }
}

/// Round mark with the project's abbreviation ("LU") in its color, like an avatar.
struct Monogram: View {
    let text: String
    let color: Color
    var size: CGFloat = SessionRow.monogram

    var body: some View {
        Text(text.uppercased()).font(.hive(size: size * 0.38, weight: .bold)).foregroundStyle(.white)
            .lineLimit(1).minimumScaleFactor(0.6)
            .frame(width: size, height: size)
            .background(Circle().fill(color))
    }
}

/// The status as a small capsule tinted in its color; quiet ones (ready, offline) in gray.
struct StatusPill: View {
    let status: Status

    var body: some View {
        let loud = status.rank <= 1
        let color = loud ? status.color : Hive.muted
        Text(status.label).font(.hive(size: 11, weight: .semibold)).foregroundStyle(color).lineLimit(1)
            .padding(.horizontal, 8).padding(.vertical, 2.5)
            .background(Capsule().fill(loud ? status.color.opacity(0.13) : Hive.soft))
    }
}

/// One flat row: monogram, name over the status pill, task over what happens right now (the work step,
/// the question or the detail line); on the right the last hour, model, time and context.
/// Hover and selection lighten the row; waiting for you tints it faintly red.
struct SessionRow: View {
    let item: OverviewItem
    let isSelected: Bool
    /// Width of the name column; indented rows get it narrower by the indentation amount, so the task column
    /// stays aligned
    var nameWidth: CGFloat = SessionRow.nameWidth
    /// Indentation of the content (workers); the row still spans the full width
    var indent: CGFloat = 0
    /// Show the project in the second line (Favorites and Offline mix projects)
    var tagProject = false
    var boxes: [ActivityTrace.Kind?] = []
    let toggleFavorite: () -> Void
    private var show = Show()
    @State private var hover = false

    static let nameWidth: CGFloat = 136
    static let monogram: CGFloat = 28
    static let padX: CGFloat = 10

    var body: some View {
        let st = item.status
        let task = item.session.task?.text
        HStack(alignment: .center, spacing: 12) {
            Monogram(text: item.session.abbr, color: item.color)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 14) {
                    Text(item.name).font(.hive(size: 14, weight: .semibold)).foregroundStyle(Hive.ink)
                        .frame(width: nameWidth, alignment: .leading)
                    Text(task ?? "No task line")
                        .font(.hive(size: 14, weight: task == nil ? .regular : .medium))
                        .foregroundStyle(task == nil ? Hive.muted : Hive.ink)
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
                HStack(spacing: 14) {
                    HStack(spacing: 0) {
                        if st.cls == "off" {
                            WakeUpButton(session: item.session)
                        } else if show.status {
                            StatusPill(status: st)
                        }
                        Spacer(minLength: 0)
                    }
                    .frame(width: nameWidth)
                    secondLine(st).frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .help(item.project)
            side
            StarButton(isOn: item.isFavorite, toggle: toggleFavorite)
                .opacity(item.isFavorite || hover ? 1 : 0)
        }
        .lineLimit(1).truncationMode(.tail)
        .padding(.leading, Self.padX + indent).padding(.trailing, Self.padX).padding(.vertical, 10)
        .background(RoundedRectangle(cornerRadius: 10).fill(fill(st)))
        .overlay { if isSelected { RoundedRectangle(cornerRadius: 10).strokeBorder(Hive.hair2, lineWidth: 1) } }
        .opacity(st.rank == 3 ? 0.6 : 1)
        .contentShape(Rectangle())
        .onHover { hover = $0 }
    }

    private func fill(_ st: Status) -> Color {
        if isSelected { return Hive.card }
        if st.rank == 0 { return Hive.need.opacity(hover ? 0.09 : 0.055) }
        return hover ? Hive.card.opacity(0.7) : .clear
    }

    /// The work step, the question or the detail line in gray; the project first where the block mixes projects.
    private func secondLine(_ st: Status) -> Text {
        let now = show.now ? item.now?.text : nil
        let rest = now ?? (st.rank == 0 ? st.why : nil) ?? (show.detail ? item.session.task?.detail : nil)
        let parts: [Text] = [
            tagProject ? Text(item.project).fontWeight(.medium).foregroundStyle(item.color) : nil,
            rest.map { Text($0).foregroundStyle(Hive.muted) },
        ].compactMap { $0 }
        var out = Text("")
        for (i, p) in parts.enumerated() {
            out = i == 0 ? p : out + Text("  ·  ").foregroundStyle(Hive.muted) + p
        }
        return out.font(.hive(size: 12.5))
    }

    /// Badges, the last hour, then model and time above the context bar.
    @ViewBuilder
    private var side: some View {
        HStack(spacing: 6) {
            if show.badges {
                RemoteControlBadge(on: item.session.remoteControl)
                BackgroundBadge(count: item.session.backgroundTasks)
            }
            if show.load { LoadBadge(session: item.session) }
            if show.badges { NoteBadge(name: item.session.name) }
        }
        if boxes.contains(where: { $0 != nil }) { TraceBoxes(boxes: boxes) }
        let meta = [show.model ? item.session.model.map(ModelName.short) : nil, show.since ? item.since : nil]
            .compactMap { $0 }.filter { !$0.isEmpty }
        VStack(alignment: .trailing, spacing: 7) {
            Text(meta.joined(separator: " · ")).font(.hive(size: 11.5)).foregroundStyle(Hive.muted).monospacedDigit()
            if show.context && item.status.rank < 3 {
                ContextLine(percent: item.session.contextPercent).frame(width: 52)
            }
        }
        .frame(width: 92, alignment: .trailing)
    }
}

/// The last hour in twelve boxes of five minutes, oldest on the left: green working, red needs you,
/// gray ready, empty nothing known or offline.
private struct TraceBoxes: View {
    let boxes: [ActivityTrace.Kind?]

    var body: some View {
        HStack(spacing: 2) {
            ForEach(Array(boxes.enumerated()), id: \.offset) { _, k in
                RoundedRectangle(cornerRadius: 2).fill(Self.color(k)).frame(width: 7, height: 14)
            }
        }
        .help(help)
    }

    static func color(_ k: ActivityTrace.Kind?) -> Color {
        switch k {
        case .working: Hive.busy
        case .needsYou: Hive.need
        case .ready: Hive.idle.opacity(0.55)
        case .offline, nil: Hive.soft
        }
    }

    private var help: String {
        let w = boxes.filter { $0 == .working }.count * 5, n = boxes.filter { $0 == .needsYou }.count * 5
        return "Last hour: about \(w) min working, \(n) min waiting for you"
    }
}
