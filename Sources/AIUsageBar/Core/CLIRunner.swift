// Process spawning, executable trust checks and JSON-RPC over stdio, adapted from
// LimitBar by dancik (https://github.com/dancik/limitbar), MIT License.
// See THIRD_PARTY_NOTICES.md. Changes: private work folder name, Sandbox mapped to
// this app's providers.
import Darwin
import Foundation

/// Child processes for the vendor CLIs. Each runs in its own session (POSIX_SPAWN_SETSID), so a timeout
/// kills the whole process group — node, helpers and all — not just the first pid.
final class Child {
    let pid: pid_t
    private let inFD: Int32
    private let outFD: Int32
    private var buffer = Data()
    private var inputClosed = false
    private var reaped = false

    private static let SETSID: Int16 = 0x0400            // POSIX_SPAWN_SETSID
    private static let CLOEXEC_DEFAULT: Int16 = 0x4000   // POSIX_SPAWN_CLOEXEC_DEFAULT
    /// A CLI that prints more than this is not answering a quota question; stop reading.
    static let maxOutput = 4 << 20

    init?(_ argv: [String], env: [String: String], cwd: String = CLI.workDir) {
        var inPipe: [Int32] = [0, 0], outPipe: [Int32] = [0, 0]
        guard pipe(&inPipe) == 0 else { return nil }
        guard pipe(&outPipe) == 0 else { close(inPipe[0]); close(inPipe[1]); return nil }
        var fa: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fa)
        posix_spawn_file_actions_adddup2(&fa, inPipe[0], 0)
        posix_spawn_file_actions_adddup2(&fa, outPipe[1], 1)
        posix_spawn_file_actions_addopen(&fa, 2, "/dev/null", O_WRONLY, 0)
        posix_spawn_file_actions_addchdir_np(&fa, cwd)
        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        posix_spawnattr_setflags(&attr, Child.SETSID | Child.CLOEXEC_DEFAULT)
        defer { posix_spawn_file_actions_destroy(&fa); posix_spawnattr_destroy(&attr) }

        var p: pid_t = 0
        let envList = env.map { "\($0.key)=\($0.value)" }
        let rc = withCStrings(argv) { cargv in
            withCStrings(envList) { cenv in posix_spawn(&p, argv[0], &fa, &attr, cargv, cenv) }
        }
        close(inPipe[0]); close(outPipe[1])
        guard rc == 0 else { close(inPipe[1]); close(outPipe[0]); return nil }
        pid = p; inFD = inPipe[1]; outFD = outPipe[0]
        _ = fcntl(outFD, F_SETFL, fcntl(outFD, F_GETFL) | O_NONBLOCK)
        _ = fcntl(inFD, F_SETNOSIGPIPE, 1)
    }

    func write(_ s: String) {
        guard !inputClosed else { return }
        let d = Array(s.utf8)
        d.withUnsafeBytes { _ = Darwin.write(inFD, $0.baseAddress, d.count) }
    }

    func closeInput() {
        guard !inputClosed else { return }
        inputClosed = true
        close(inFD)
    }

    /// Next newline-terminated line, or nil at EOF / deadline.
    func readLine(until deadline: Date) -> String? {
        while true {
            if let nl = buffer.firstIndex(of: 0x0A) {
                let line = buffer[buffer.startIndex..<nl]
                buffer.removeSubrange(buffer.startIndex...nl)
                return String(decoding: line, as: UTF8.self)
            }
            guard fill(until: deadline) else {
                if buffer.isEmpty { return nil }
                defer { buffer.removeAll() }
                return String(decoding: buffer, as: UTF8.self)
            }
        }
    }

    /// Everything until EOF (or deadline). `timedOut` tells which.
    func readAll(until deadline: Date) -> (Data, timedOut: Bool) {
        while fill(until: deadline) {}
        return (buffer, Date() >= deadline)
    }

    private func fill(until deadline: Date) -> Bool {
        guard buffer.count < Child.maxOutput else { return false }
        let ms = Int32(max(0, deadline.timeIntervalSinceNow) * 1000)
        if ms == 0 { return false }
        var pfd = pollfd(fd: outFD, events: Int16(POLLIN), revents: 0)
        guard poll(&pfd, 1, ms) > 0 else { return false }
        var chunk = [UInt8](repeating: 0, count: 65536)
        let n = read(outFD, &chunk, chunk.count)
        if n <= 0 { return false }
        buffer.append(contentsOf: chunk[0..<n])
        return true
    }

    /// TERM the whole group, then KILL, then reap — no orphans, no zombies.
    func terminate() {
        guard !reaped else { return }
        kill(-pid, SIGTERM)
        var status: Int32 = 0
        for _ in 0..<20 {
            if waitpid(pid, &status, WNOHANG) == pid { kill(-pid, SIGKILL); cleanup(); return }
            usleep(50_000)
        }
        kill(-pid, SIGKILL)
        waitpid(pid, &status, 0)
        cleanup()
    }

    /// Wait for a normal exit after output ended; kill if it lingers. Returns the exit code, -1 if killed.
    func finish(within seconds: TimeInterval = 2) -> Int32 {
        var status: Int32 = 0
        let end = Date().addingTimeInterval(seconds)
        while Date() < end {
            if waitpid(pid, &status, WNOHANG) == pid {
                kill(-pid, SIGKILL)              // helpers the CLI left behind in its group
                cleanup()
                return (status & 0x7f) == 0 ? (status >> 8) & 0xff : -1
            }
            usleep(50_000)
        }
        terminate()
        return -1
    }

    private func cleanup() {
        guard !reaped else { return }
        reaped = true
        close(outFD)
        closeInput()
    }
}

private func withCStrings<R>(_ strings: [String], _ body: (UnsafePointer<UnsafeMutablePointer<CChar>?>) -> R) -> R {
    var ptrs: [UnsafeMutablePointer<CChar>?] = strings.map { strdup($0) }
    ptrs.append(nil)
    defer { ptrs.forEach { free($0) } }
    return ptrs.withUnsafeBufferPointer { body($0.baseAddress!) }
}

enum CLI {
    static let home = FileManager.default.homeDirectoryForCurrentUser.path

    /// Where the vendor CLIs install themselves. Fixed: PATH is never taken from the environment, so a
    /// directory added by some other tool is never searched.
    static let searchPath = ["\(home)/.local/bin", "\(home)/.claude/local", "\(home)/.grok/bin", "/opt/homebrew/bin", "/usr/local/bin",
                             "\(home)/.npm-global/bin", "\(home)/.bun/bin", "\(home)/.volta/bin"]
    static let systemPath = ["/usr/bin", "/bin", "/usr/sbin", "/sbin"]

    /// A private, empty working directory: no CLI ever runs inside a project and picks up its config.
    static let workDir: String = {
        let d = (NSTemporaryDirectory() as NSString).appendingPathComponent("aiusagebar-cwd")
        try? FileManager.default.createDirectory(atPath: d, withIntermediateDirectories: true,
                                                 attributes: [.posixPermissions: 0o700])
        return d
    }()

    enum Found { case ok(String), missing, untrusted(String) }

    /// The executable for `name`: an explicit path from `defaults write io.github.dancik.limitbar <name>Path
    /// /abs/path` first, then the fixed search path. Only files that pass `trusted` are ever run.
    static func find(_ name: String) -> Found {
        func found(_ p: String) -> Found {
            guard trusted(p) else { return .untrusted(p) }
            return .ok(Sandbox.real(p) ?? p)
        }
        if let p = UserDefaults.standard.string(forKey: "\(name)Path"), p.hasPrefix("/") {
            guard FileManager.default.fileExists(atPath: p) else { return .missing }
            return found(p)
        }
        for dir in searchPath {
            let p = "\(dir)/\(name)"
            if FileManager.default.isExecutableFile(atPath: p) { return found(p) }
        }
        return .missing
    }

    /// Whether another local account could replace what we are about to run. The path, its resolved target
    /// and every directory above both, up to `/`, must be owned by this user or root, not writable by
    /// "others", writable by group only for `admin` (who can sudo anyway), and carry no ACL entry that
    /// grants anyone write access. A file that fails is never run.
    static func trusted(_ path: String) -> Bool {
        guard let rp = realpath(path, nil) else { return false }
        let target = String(cString: rp); free(rp)
        guard FileManager.default.isExecutableFile(atPath: target), safeNode(path, isLink: true) else { return false }
        return safeChain(target) && safeChain((path as NSString).deletingLastPathComponent)
    }

    /// `p` and all its ancestors pass `safeNode`.
    static func safeChain(_ p: String) -> Bool {
        var cur = p
        while true {
            guard safeNode(cur, isLink: false) else { return false }
            if cur == "/" || cur.isEmpty { return true }
            cur = (cur as NSString).deletingLastPathComponent
        }
    }

    private static let adminGroup: gid_t = 80

    static func safeNode(_ p: String, isLink: Bool) -> Bool {
        var st = stat()
        guard lstat(p, &st) == 0 else { return false }
        guard st.st_uid == getuid() || st.st_uid == 0 else { return false }
        if isLink && (st.st_mode & S_IFMT) == S_IFLNK { return true }     // a symlink's own mode means nothing
        if (st.st_mode & S_IWOTH) != 0 { return false }
        if (st.st_mode & S_IWGRP) != 0 && st.st_gid != adminGroup && st.st_gid != 0 { return false }
        return !aclGrantsWrite(p)
    }

    /// Any ALLOW entry in the extended ACL that lets someone write, delete or change ownership/permissions.
    static func aclGrantsWrite(_ p: String) -> Bool {
        guard let acl = acl_get_link_np(p, ACL_TYPE_EXTENDED) else { return false }    // no ACL
        defer { acl_free(UnsafeMutableRawPointer(acl)) }
        let writes: [acl_perm_t] = [ACL_WRITE_DATA, ACL_APPEND_DATA, ACL_DELETE, ACL_DELETE_CHILD,
                                    ACL_WRITE_ATTRIBUTES, ACL_WRITE_EXTATTRIBUTES, ACL_WRITE_SECURITY, ACL_CHANGE_OWNER]
        var entry: acl_entry_t?
        var which = ACL_FIRST_ENTRY.rawValue
        while acl_get_entry(acl, which, &entry) == 0, let e = entry {
            which = ACL_NEXT_ENTRY.rawValue
            var tag = ACL_UNDEFINED_TAG
            guard acl_get_tag_type(e, &tag) == 0, tag == ACL_EXTENDED_ALLOW else { continue }
            var perms: acl_permset_t?
            guard acl_get_permset(e, &perms) == 0, let ps = perms else { return true }
            if writes.contains(where: { acl_get_perm_np(ps, $0) == 1 }) { return true }
        }
        return false
    }

    /// The environment a CLI gets is an allowlist, not ours minus a denylist: API keys, GitHub tokens, SSH
    /// agent sockets and anything else we were started with stay out. The CLI's own directories go first
    /// on PATH so a Node-based CLI finds the `node` it was installed with.
    static func env(for binary: String) -> [String: String] {
        let mine = ProcessInfo.processInfo.environment
        var e: [String: String] = [:]
        for k in ["USER", "LOGNAME", "TMPDIR"] { if let v = mine[k] { e[k] = v } }
        let real = ((binary as NSString).resolvingSymlinksInPath as NSString).deletingLastPathComponent
        let link = (binary as NSString).deletingLastPathComponent
        // Only directories nobody else can write to: a Node-based CLI's `#!/usr/bin/env node` resolves
        // through this PATH, so an unchecked directory here would undo the check on the CLI itself.
        var path: [String] = []
        for d in [link, real] + searchPath + systemPath where !path.contains(d) && safeChain(d) { path.append(d) }
        e["PATH"] = path.joined(separator: ":")
        e["HOME"] = home
        e["LANG"] = "en_US.UTF-8"
        e["NO_COLOR"] = "1"
        return e
    }

    /// How to start `binary`: itself if it is a native executable; for a script (`#!/usr/bin/env node`,
    /// `#!/bin/sh`) its interpreter first — resolved here, checked with `trusted`, and passed explicitly, so
    /// nothing is looked up through PATH. nil = the interpreter is missing or untrusted: do not run.
    static func launch(_ binary: String) -> [String]? {
        guard let h = FileHandle(forReadingAtPath: binary) else { return nil }
        let head = h.readData(ofLength: 512); try? h.close()
        guard head.starts(with: Array("#!".utf8)) else { return [binary] }
        guard let line = String(decoding: head, as: UTF8.self).split(separator: "\n").first else { return nil }
        var parts = line.dropFirst(2).split(separator: " ").map(String.init)
        guard !parts.isEmpty else { return nil }
        if parts[0] == "/usr/bin/env" {
            parts.removeFirst()
            while let f = parts.first, f.hasPrefix("-") { parts.removeFirst() }   // `env -S` and the like
            guard let name = parts.first, case .ok(let found) = find(name), let rp = realpath(found, nil) else { return nil }
            parts[0] = String(cString: rp); free(rp)
        }
        guard parts[0].hasPrefix("/"), trusted(parts[0]) else { return nil }
        return parts + [binary]
    }

    struct Output { let data: Data; let code: Int32 }

    /// Run `binary` with `args` to completion under a hard deadline. nil if it could not start or timed out.
    static func run(_ binary: String, _ args: [String], timeout: TimeInterval = 20,
                    extraEnv: [String: String] = [:], envFor: String? = nil) -> Output? {
        let start = binary == "/usr/bin/sandbox-exec" ? [binary] : launch(binary)
        guard let argv0 = start,
              let c = Child(argv0 + args, env: env(for: envFor ?? binary).merging(extraEnv) { $1 }) else { return nil }
        c.closeInput()
        let (data, timedOut) = c.readAll(until: Date().addingTimeInterval(timeout))
        if timedOut { c.terminate(); return nil }
        return Output(data: data, code: c.finish())
    }

    enum RPCResult { case ok([String: Any]), failed(String) }

    /// One JSON-RPC exchange over stdio: initialize, optional notification, one call; then kill.
    /// `argv` may wrap `binary` (e.g. in sandbox-exec); the environment is built for `binary`.
    static func rpc(_ argv: [String], binary: String, initialize: [String: Any], notify: String? = nil,
                    method: String, params: [String: Any] = [:], timeout: TimeInterval = 20,
                    extraEnv: [String: String] = [:]) -> RPCResult {
        guard let c = Child(argv, env: env(for: binary).merging(extraEnv) { $1 }) else { return .failed("could not start") }
        defer { c.terminate() }
        let deadline = Date().addingTimeInterval(timeout)
        func send(_ o: [String: Any]) {
            guard let d = try? JSONSerialization.data(withJSONObject: o) else { return }
            c.write(String(decoding: d, as: UTF8.self) + "\n")
        }
        func reply(_ id: Int) -> [String: Any]? {
            while let line = c.readLine(until: deadline) {
                guard let o = (try? JSONSerialization.jsonObject(with: Data(line.utf8))) as? [String: Any] else { continue }
                if (o["id"] as? Int) == id { return o }
            }
            return nil
        }
        func failure(_ o: [String: Any]?) -> String {
            guard let o = o else { return Date() >= deadline ? "timed out" : "no answer" }
            return ((o["error"] as? [String: Any])?["message"] as? String) ?? "unexpected answer"
        }
        send(["jsonrpc": "2.0", "id": 1, "method": "initialize", "params": initialize])
        let i = reply(1)
        guard i?["result"] != nil else { return .failed(failure(i)) }
        if let n = notify { send(["jsonrpc": "2.0", "method": n, "params": [String: Any]()]) }
        send(["jsonrpc": "2.0", "id": 2, "method": method, "params": params])
        let r = reply(2)
        guard let result = r?["result"] as? [String: Any] else { return .failed(failure(r)) }
        return .ok(result)
    }
}

/// Runs codex / agy / grok under the kernel sandbox profile Resources/cli.sb
/// (from LimitBar): the CLI can start no program outside its own install folder,
/// so no MCP server, hook or plugin runs, and can read or write nothing in your
/// home folder except its own state folder. If the sandbox is unavailable, the
/// CLI is not run at all.
enum Sandbox {
    struct Box { let argv: [String]; let binary: String; let env: [String: String] }

    static func real(_ p: String) -> String? {
        guard let rp = realpath(p, nil) else { return nil }
        defer { free(rp) }
        return String(cString: rp)
    }

    static func wrap(_ provider: ProviderID, _ link: String, _ args: [String]) -> Box? {
        guard let profile = Bundle.main.url(forResource: "cli", withExtension: "sb")?.path,
              FileManager.default.isExecutableFile(atPath: "/usr/bin/sandbox-exec"),
              let bin = real(link), let tmp = real(CLI.workDir), let home = real(CLI.home) else { return nil }
        let dir = (bin as NSString).deletingLastPathComponent
        let state: String, execDir: String
        switch provider {
        case .grok:
            state = "\(home)/.grok"; execDir = dir
        case .codex:
            // Homebrew: <Caskroom>/codex/<version>/bin/codex → the version folder.
            // npm: bin/codex.js starts a native binary from a sibling @openai package → the @openai folder.
            // standalone: ~/.codex/packages/standalone/releases/<version>/bin/codex → the releases folder.
            state = "\(home)/.codex"
            let pkg = (dir as NSString).deletingLastPathComponent
            let parent = (pkg as NSString).deletingLastPathComponent
            if (parent as NSString).lastPathComponent == "releases" {
                execDir = parent
            } else if (parent as NSString).lastPathComponent.hasPrefix("@") {
                execDir = parent
            } else {
                execDir = pkg
            }
        case .antigravity:
            state = "\(home)/.gemini"; execDir = "\(home)/.gemini/antigravity-cli/bin"
        case .claude:
            return nil
        }
        guard let start = CLI.launch(bin), let interp = start.first else { return nil }
        // agy signs in through /usr/bin/security and the keychain and talks to its helper over /tmp.
        let none = "/nonexistent-aiusagebar"
        let agy = provider == .antigravity
        let argv = ["/usr/bin/sandbox-exec", "-f", profile, "-D", "HOME=\(home)", "-D", "EXEC=\(bin)",
                    "-D", "INTERP=\(interp)", "-D", "EXECDIR=\(execDir)", "-D", "STATE=\(state)", "-D", "PTMP=\(tmp)",
                    "-D", "HELPER=\(agy ? "/usr/bin/security" : none)",
                    "-D", "KEYCHAINS=\(agy ? "\(home)/Library/Keychains" : none)",
                    "-D", "SHAREDTMP=\(agy ? "/private/tmp" : none)",
                    ] + start + args
        return Box(argv: argv, binary: bin, env: ["TMPDIR": tmp + "/"])
    }
}

/// Words CLIs use when nobody is signed in. Only matched against, never shown.
func signedOutText(_ s: String) -> Bool {
    let t = s.lowercased()
    return ["not logged in", "not signed in", "please log in", "please sign in", "login required",
            "unauthenticated", "unauthorized", "no credentials", "not authenticated", "authentication required"]
        .contains { t.contains($0) }
}

/// Lets something happen at most once per interval (e.g. retrying a CLI that just failed).
final class Throttle: @unchecked Sendable {
    private let lock = NSLock()
    private var last = Date.distantPast
    let interval: TimeInterval

    init(interval: TimeInterval) { self.interval = interval }

    func allow() -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard Date().timeIntervalSince(last) >= interval else { return false }
        last = Date()
        return true
    }
}

/// Remembers a CLI reading for a while, so a 3-minute refresh doesn't start a CLI every time.
final class ReadingCache: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: (at: Date, snapshot: ProviderSnapshot)?
    let lifetime: TimeInterval

    init(lifetime: TimeInterval) { self.lifetime = lifetime }

    func fresh() -> ProviderSnapshot? {
        lock.lock(); defer { lock.unlock() }
        guard let s = stored, Date().timeIntervalSince(s.at) < lifetime else { return nil }
        return s.snapshot
    }

    func store(_ snapshot: ProviderSnapshot) {
        lock.lock(); defer { lock.unlock() }
        stored = (Date(), snapshot)
    }
}
