import Darwin
import Foundation

/// Processes that outlived the session that started them: a test run is cancelled, its workers lose their
/// parent and keep running under launchd (PPID 1). macOS charges everything started in a Hive terminal to
/// Hive, so Activity Monitor then shows "Hive 52 GB" while the app itself uses a few hundred MB.
/// Such a process still carries the environment of its terminal: `TMUX` names Hive's tmux server and
/// `HIVE_SESSION` the session. Hive only reports them; quitting is up to the user.
public enum Leftovers {
    public struct Row: Equatable, Sendable {
        public let pid: Int
        public let ppid: Int
        public let command: String

        public init(pid: Int, ppid: Int, command: String) {
            self.pid = pid
            self.ppid = ppid
            self.command = command
        }
    }

    /// Leftovers of one session (or of unknown sessions, `session == nil`).
    public struct Group: Equatable, Identifiable, Sendable {
        public let session: String?
        /// PID → start time, so quitting never hits a reused PID
        public let processes: [Int: Date]
        /// Memory as Activity Monitor counts it (physical footprint, compressed and swapped included)
        public let bytes: UInt64
        /// Distinct commands, most frequent first
        public let commands: [String]

        public var id: String { session ?? "" }

        public init(session: String?, processes: [Int: Date], bytes: UInt64, commands: [String]) {
            self.session = session
            self.processes = processes
            self.bytes = bytes
            self.commands = commands
        }
    }

    /// From this much memory per session Hive warns; small daemons started on purpose stay quiet.
    public static let warnFrom: UInt64 = 1 << 30

    /// Lines of `ps -axo pid=,ppid=,command=`.
    public static func parse(_ ps: String) -> [Row] {
        ps.split(separator: "\n").compactMap { line in
            let f = line.split(separator: " ", maxSplits: 2, omittingEmptySubsequences: true)
            guard f.count >= 2, let pid = Int(f[0]), let ppid = Int(f[1]) else { return nil }
            return Row(pid: pid, ppid: ppid, command: f.count == 3 ? String(f[2]) : "")
        }
    }

    /// Does a `TMUX` value ("/private/tmp/tmux-501/hive,3848,6") point at the tmux server `socket` (`-L` name)?
    /// Returns the server's PID then.
    public static func server(_ tmux: String, socket: String) -> Int? {
        let parts = tmux.split(separator: ",")
        guard parts.count >= 2, (String(parts[0]) as NSString).lastPathComponent == socket else { return nil }
        return Int(parts[1])
    }

    /// Detached processes from Hive's terminals, with everything they started, grouped by session;
    /// only groups from `warnFrom`, the largest first.
    public static func groups(_ rows: [Row], socket: String, ownPid: Int,
                              environment: (Int) -> [String: String]?,
                              footprint: (Int) -> UInt64?,
                              started: (Int) -> Date?) -> [Group] {
        var children: [Int: [Row]] = [:]
        for r in rows { children[r.ppid, default: []].append(r) }
        var bySession: [String: (procs: [Int: Date], bytes: UInt64, commands: [String: Int])] = [:]
        // another Hive (a test instance started from a Hive terminal) is not a leftover, nor is what it runs
        for root in rows where root.ppid == 1 && root.pid != ownPid && !isHive(root.command) {
            guard let env = environment(root.pid), let tmux = env["TMUX"],
                  let serverPid = server(tmux, socket: socket), serverPid != root.pid else { continue }
            let key = env["HIVE_SESSION"] ?? ""
            var entry = bySession[key] ?? ([:], 0, [:])
            var queue = [root]
            while let p = queue.popLast() {
                guard entry.procs[p.pid] == nil, let start = started(p.pid) else { continue }
                entry.procs[p.pid] = start
                entry.bytes += footprint(p.pid) ?? 0
                entry.commands[short(p.command), default: 0] += 1
                queue += children[p.pid] ?? []
            }
            bySession[key] = entry
        }
        return bySession.compactMap { key, e in
            guard e.bytes >= warnFrom else { return nil }
            let commands = e.commands.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.map(\.key)
            return Group(session: key.isEmpty ? nil : key, processes: e.procs, bytes: e.bytes, commands: commands)
        }
        .sorted { $0.bytes > $1.bytes }
    }

    static func isHive(_ command: String) -> Bool {
        command.split(separator: " ").first.map { ($0 as Substring).hasSuffix("/MacOS/HiveApp") || $0 == "HiveApp" } ?? false
    }

    /// "node (vitest 3)" stays, "/opt/homebrew/bin/node /x/y/z.js --flag" becomes "node z.js --flag",
    /// at most 60 characters.
    public static func short(_ command: String) -> String {
        var words = command.split(separator: " ").map(String.init)
        guard !words.isEmpty else { return "?" }
        words[0] = (words[0] as NSString).lastPathComponent
        if words.count > 1, words[1].hasPrefix("/") { words[1] = (words[1] as NSString).lastPathComponent }
        let s = words.joined(separator: " ")
        return s.count > 60 ? String(s.prefix(59)) + "…" : s
    }

    /// "52 GB", "1.4 GB", "800 MB"
    public static func sizeText(_ bytes: UInt64) -> String {
        let gb = Double(bytes) / Double(1 << 30)
        if gb >= 10 { return "\(Int(gb.rounded())) GB" }
        if gb >= 1 { return String(format: "%.1f GB", gb) }
        return "\(Int((Double(bytes) / Double(1 << 20)).rounded())) MB"
    }

    /// The environment of `KERN_PROCARGS2` bytes: argc, exec path, argv, the environment, then Apple's own
    /// entries. argc can't be trusted: a process that sets its title (node's `process.title`, as vitest's
    /// workers do) overwrites argv with one string and zeros. So every "NAME=value" string counts, a later one
    /// wins (the environment comes after argv).
    public static func environment(procargs buf: [UInt8]) -> [String: String] {
        guard buf.count > 4 else { return [:] }
        var env: [String: String] = [:]
        for part in buf.dropFirst(4).split(separator: 0).dropFirst() {   // the first one is the exec path
            let s = String(decoding: part, as: UTF8.self)
            guard let eq = s.firstIndex(of: "="), eq != s.startIndex,
                  s[..<eq].allSatisfy({ $0 == "_" || ($0.isASCII && ($0.isLetter || $0.isNumber)) }) else { continue }
            env[String(s[..<eq])] = String(s[s.index(after: eq)...])
        }
        return env
    }

    /// Another process's environment (same user only); nil if macOS won't tell.
    public static func environment(of pid: Int) -> [String: String]? {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, Int32(truncatingIfNeeded: pid)]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 0 else { return nil }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0 else { return nil }
        return environment(procargs: Array(buf.prefix(size)))
    }

    /// Physical footprint of a process (the "Memory" column of Activity Monitor).
    public static func footprint(of pid: Int) -> UInt64? {
        var info = rusage_info_v2()
        let r = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: rusage_info_t?.self, capacity: 1) {
                proc_pid_rusage(pid_t(truncatingIfNeeded: pid), RUSAGE_INFO_V2, $0)
            }
        }
        return r == 0 ? info.ri_phys_footprint : nil
    }

    /// One `ps` plus a look into the detached processes; empty if `ps` fails.
    public static func sample(socket: String) -> [Group] {
        let r = Shell.run("/bin/ps", ["-axo", "pid=,ppid=,command="])
        guard r.status == 0 else { return [] }
        return groups(parse(r.out), socket: socket, ownPid: Int(getpid()),
                      environment: environment(of:), footprint: footprint(of:), started: ProcessControl.startTime)
    }
}
