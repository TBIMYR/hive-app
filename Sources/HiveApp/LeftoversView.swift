import SwiftUI
import HiveCore

/// Warning in the title bar: processes that outlived their session (see Leftovers). The popover lists them per
/// session and quits them on request; nothing is quit without a click.
struct LeftoversButton: View {
    @EnvironmentObject private var store: StateStore
    @State private var open = false

    var body: some View {
        let total = store.leftovers.reduce(0) { $0 + $1.bytes }
        Button { open.toggle() } label: {
            Label(Leftovers.sizeText(total), systemImage: "memorychip")
                .labelStyle(.titleAndIcon)
                .foregroundStyle(.orange)
        }
        .help("Processes from closed sessions still use \(Leftovers.sizeText(total)). Click to see and quit them.")
        .popover(isPresented: $open, arrowEdge: .bottom) {
            LeftoversPanel { groups in
                store.quitLeftovers(groups)
                open = false
            }
        }
    }
}

private struct LeftoversPanel: View {
    @EnvironmentObject private var store: StateStore
    let quit: ([Leftovers.Group]) -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Leftover processes").font(.headline)
            Text("They kept running after their session stopped them, e.g. test workers of a cancelled run. macOS counts them as Hive's memory.")
                .font(.callout).foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            ForEach(store.leftovers) { g in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    VStack(alignment: .leading, spacing: 2) {
                        Text("\(g.session ?? "Unknown session") · \(g.processes.count) process\(g.processes.count == 1 ? "" : "es") · \(Leftovers.sizeText(g.bytes))")
                            .font(.body.weight(.medium))
                        Text(g.commands.prefix(3).joined(separator: ", ") + (g.commands.count > 3 ? ", …" : ""))
                            .font(.caption).foregroundStyle(.secondary).lineLimit(2)
                    }
                    Spacer(minLength: 8)
                    Button("Quit") { quit([g]) }
                }
            }
            if store.leftovers.count > 1 {
                HStack {
                    Spacer()
                    Button("Quit All") { quit(store.leftovers) }.keyboardShortcut(.defaultAction)
                }
            }
        }
        .padding(16)
        .frame(width: 380)
    }
}
