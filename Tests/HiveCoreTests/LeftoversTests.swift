import Foundation
import Testing
@testable import HiveCore

private let hiveTmux = "/private/tmp/tmux-501/hive,3848,6"
private let gb: UInt64 = 1 << 30

@Test func parsesPsLinesWithCommandsContainingSpaces() {
    let rows = Leftovers.parse("  100     1 node (vitest 1)\n  101   100 /opt/homebrew/bin/node a.js\n  102 1\nbroken\n")
    #expect(rows == [.init(pid: 100, ppid: 1, command: "node (vitest 1)"),
                     .init(pid: 101, ppid: 100, command: "/opt/homebrew/bin/node a.js"),
                     .init(pid: 102, ppid: 1, command: "")])
}

@Test func recognizesOnlyHivesTmuxServer() {
    #expect(Leftovers.server(hiveTmux, socket: "hive") == 3848)
    #expect(Leftovers.server("/private/tmp/tmux-501/default,99,0", socket: "hive") == nil)
    #expect(Leftovers.server("/private/tmp/tmux-501/hive-test,99,0", socket: "hive") == nil)
    #expect(Leftovers.server("garbage", socket: "hive") == nil)
}

@Test func groupsDetachedProcessesOfHiveTerminalsBySession() {
    let rows: [Leftovers.Row] = [
        .init(pid: 3848, ppid: 1, command: "tmux -L hive"),       // the server itself
        .init(pid: 500, ppid: 3848, command: "claude"),           // a live session: not detached
        .init(pid: 501, ppid: 500, command: "node (vitest 9)"),   // still has its parent
        .init(pid: 600, ppid: 1, command: "node (vitest 1)"),
        .init(pid: 601, ppid: 1, command: "node (vitest 2)"),
        .init(pid: 602, ppid: 600, command: "esbuild"),           // below a detached one: counted
        .init(pid: 700, ppid: 1, command: "colima"),              // small, started on purpose
        .init(pid: 800, ppid: 1, command: "Safari"),              // not from a Hive terminal
        .init(pid: 900, ppid: 1, command: "node old"),            // no session name known
        .init(pid: 42, ppid: 1, command: "HiveApp"),              // Hive itself
        .init(pid: 43, ppid: 1, command: "/x/HiveApp-dev.app/Contents/MacOS/HiveApp"),   // a test instance
        .init(pid: 44, ppid: 43, command: "tmux attach"),
    ]
    let env: [Int: [String: String]] = [
        3848: ["TMUX": hiveTmux],
        500: ["TMUX": hiveTmux, "HIVE_SESSION": "lu.01"], 501: ["TMUX": hiveTmux, "HIVE_SESSION": "lu.01"],
        600: ["TMUX": hiveTmux, "HIVE_SESSION": "lu.01"], 601: ["TMUX": hiveTmux, "HIVE_SESSION": "lu.01"],
        700: ["TMUX": hiveTmux, "HIVE_SESSION": "or.pm"],
        800: [:],
        900: ["TMUX": hiveTmux],
        42: ["TMUX": hiveTmux], 43: ["TMUX": hiveTmux, "HIVE_SESSION": "lu.01"],
    ]
    let size: [Int: UInt64] = [3848: 9 * gb, 500: 9 * gb, 501: 9 * gb, 600: 2 * gb, 601: 2 * gb, 602: gb,
                               700: gb / 8, 800: 9 * gb, 900: 3 * gb / 2, 42: 9 * gb, 43: 9 * gb, 44: 9 * gb]
    let t = Date(timeIntervalSince1970: 1000)
    let groups = Leftovers.groups(rows, socket: "hive", ownPid: 42,
                                  environment: { env[$0] }, footprint: { size[$0] }, started: { _ in t })
    #expect(groups.map(\.session) == ["lu.01", nil])
    #expect(groups[0].processes == [600: t, 601: t, 602: t])
    #expect(groups[0].bytes == 5 * gb)
    #expect(groups[0].commands == ["esbuild", "node (vitest 1)", "node (vitest 2)"])
    #expect(groups[1].bytes == 3 * gb / 2)
}

@Test func skipsProcessesThatEndedWhileLooking() {
    let rows: [Leftovers.Row] = [.init(pid: 600, ppid: 1, command: "node")]
    let groups = Leftovers.groups(rows, socket: "hive", ownPid: 1,
                                  environment: { _ in ["TMUX": hiveTmux] }, footprint: { _ in 2 * gb },
                                  started: { _ in nil })
    #expect(groups.isEmpty)
}

@Test func shortensCommands() {
    #expect(Leftovers.short("node (vitest 3)") == "node (vitest 3)")
    #expect(Leftovers.short("/opt/homebrew/bin/node /x/y/z.js --flag") == "node z.js --flag")
    #expect(Leftovers.short("") == "?")
    #expect(Leftovers.short(String(repeating: "a", count: 80)).count == 60)
}

@Test func writesSizesLikeActivityMonitor() {
    #expect(Leftovers.sizeText(52 * gb) == "52 GB")
    #expect(Leftovers.sizeText(gb + gb / 2) == "1.5 GB")
    #expect(Leftovers.sizeText(800 << 20) == "800 MB")
}

@Test func readsTheEnvironmentFromProcargs() {
    var buf: [UInt8] = []
    withUnsafeBytes(of: Int32(2).littleEndian) { buf += $0 }
    for s in ["/bin/node", "", "", "node", "a.js", "TMUX=\(hiveTmux)", "HIVE_SESSION=lu.01", "X=a=b", "", "junk"] {
        buf += Array(s.utf8) + [0]
    }
    #expect(Leftovers.environment(procargs: buf)["HIVE_SESSION"] == "lu.01")
    #expect(Leftovers.environment(procargs: buf)["X"] == "a=b")
    #expect(Leftovers.environment(procargs: buf)["TMUX"] == hiveTmux)
}

/// node's `process.title` (vitest workers) overwrites argv with the title and zeros; argc stays as it was.
@Test func readsTheEnvironmentWhenTheTitleOverwroteArgv() {
    var buf: [UInt8] = []
    withUnsafeBytes(of: Int32(3).littleEndian) { buf += $0 }
    buf += Array("/usr/local/bin/node".utf8) + [0, 0, 0]
    buf += Array("node (vitest 1)".utf8) + [UInt8](repeating: 0, count: 40)
    for s in ["COLORTERM=truecolor", "HIVE_SESSION=lu.01", "TMUX=\(hiveTmux)", "", "ptr_munge="] { buf += Array(s.utf8) + [0] }
    let env = Leftovers.environment(procargs: buf)
    #expect(env["TMUX"] == hiveTmux)
    #expect(env["HIVE_SESSION"] == "lu.01")
    #expect(env["COLORTERM"] == "truecolor")
}

// Apple's own binaries (/bin/sh, /usr/bin/python3) hide their environment; the test runner and tools like
// Homebrew's node don't, so the test looks at itself.
@Test func readsTheEnvironmentOfALiveProcess() {
    let env = Leftovers.environment(of: Int(getpid()))
    #expect(env?["HOME"] == ProcessInfo.processInfo.environment["HOME"])
    #expect((Leftovers.footprint(of: Int(getpid())) ?? 0) > 0)
}
