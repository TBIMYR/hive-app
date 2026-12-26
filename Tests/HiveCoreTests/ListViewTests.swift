import Foundation
import Testing
@testable import HiveCore

private let t0 = Date(timeIntervalSince1970: 1_000_000)
private func at(_ minutes: Double) -> Date { t0.addingTimeInterval(minutes * 60) }

@Test func traceRecordsOnlyChanges() {
    var tr = ActivityTrace()
    let first = tr.record(["lu.01": .working], at: at(0))
    let same = tr.record(["lu.01": .working], at: at(1))
    let next = tr.record(["lu.01": .needsYou], at: at(2))
    #expect(first && !same && next)
    #expect(tr.segments["lu.01"]?.map(\.kind) == [.working, .needsYou])
}

@Test func traceMissingSessionTurnsOfflineAndUnknownOfflineIsIgnored() {
    var tr = ActivityTrace()
    tr.record(["lu.01": .working], at: at(0))
    tr.record([:], at: at(5))
    #expect(tr.segments["lu.01"]?.last?.kind == .offline)
    tr.record(["or.01": .offline], at: at(6))
    #expect(tr.segments["or.01"] == nil)
}

@Test func traceDropsWhatIsOlderThanTheWindow() {
    var tr = ActivityTrace()
    tr.record(["lu.01": .working], at: at(0))
    tr.record(["lu.01": .ready], at: at(10))
    tr.record(["lu.01": .working], at: at(20))
    // at 75 min the window starts at 15: the segment from 10 (ready) still reaches into it
    tr.record(["lu.01": .working], at: at(75))
    #expect(tr.segments["lu.01"]?.map(\.kind) == [.ready, .working])
    // offline for over an hour: gone
    tr.record([:], at: at(80))
    tr.record([:], at: at(141))
    #expect(tr.segments["lu.01"] == nil)
}

@Test func traceSpansAreSharesOfTheLastHour() {
    var tr = ActivityTrace()
    tr.record(["lu.01": .ready], at: at(0))
    tr.record(["lu.01": .working], at: at(30))
    tr.record(["lu.01": .needsYou], at: at(45))
    let spans = tr.spans("lu.01", now: at(60))
    #expect(spans == [.init(from: 0, to: 0.5, kind: .ready), .init(from: 0.5, to: 0.75, kind: .working),
                      .init(from: 0.75, to: 1, kind: .needsYou)])
    // started 15 min ago: nothing before
    var late = ActivityTrace()
    late.record(["lu.02": .working], at: at(45))
    #expect(late.spans("lu.02", now: at(60)) == [.init(from: 0.75, to: 1, kind: .working)])
    #expect(tr.spans("xx", now: at(60)).isEmpty)
}

@Test func traceBoxesTakeWhatCoversMost() {
    var tr = ActivityTrace()
    tr.record(["lu.01": .ready], at: at(0))
    tr.record(["lu.01": .working], at: at(7))     // box 1 (5–10): 2 min ready, 3 min working
    tr.record(["lu.01": .needsYou], at: at(27.5)) // box 5 (25–30): a tie, needing you wins
    tr.record(["lu.01": .offline], at: at(30))
    let b = tr.boxes("lu.01", now: at(60))
    #expect(b.count == 12)
    #expect(Array(b[0...5]) == [.ready, .working, .working, .working, .working, .needsYou])
    #expect(b[6...].allSatisfy { $0 == nil })
    #expect(tr.boxes("xx", now: at(60)) == Array(repeating: nil, count: 12))
}

@Test func traceKindFromStatus() {
    let busy = Session(name: "lu.01", group: "lu", pid: 1, alive: true, status: "busy")
    let waiting = Session(name: "lu.01", group: "lu", pid: 1, alive: true, status: "waiting")
    let idle = Session(name: "lu.01", group: "lu", pid: 1, alive: true, status: "idle")
    #expect(ActivityTrace.Kind(SessionStatus(busy)) == .working)
    #expect(ActivityTrace.Kind(SessionStatus(waiting)) == .needsYou)
    #expect(ActivityTrace.Kind(SessionStatus(idle)) == .ready)
    #expect(ActivityTrace.Kind(SessionStatus(Session(name: "lu.01", group: "lu"))) == .offline)
}

@Test func traceSurvivesCoding() throws {
    var tr = ActivityTrace()
    tr.record(["lu.01": .working], at: at(0))
    let back = try JSONDecoder().decode(ActivityTrace.self, from: JSONEncoder().encode(tr))
    #expect(back == tr)
}

@Test func sectionsMostUrgentFirstKeepingOrder() {
    // (project, rank) in overview order
    let items = [("lu", 1), ("or", 2), ("fj", 0), ("lu", 2), ("ki", 1), ("or", 0)]
    let s = ProjectSections.split(items, key: \.0, rank: \.1)
    #expect(s.map(\.key) == ["or", "fj", "lu", "ki"])
    #expect(s[0].items.map(\.1) == [2, 0])
    #expect((s[0].needsYou, s[0].working) == (1, 0))
    #expect((s[2].needsYou, s[2].working) == (0, 1))
}
