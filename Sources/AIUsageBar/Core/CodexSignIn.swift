import AppKit

/// Opens Terminal running `codex login`. Codex signs in through your browser and keeps
/// the login itself; this app never sees it.
@MainActor
enum CodexSignIn {
    static func start() {
        guard case .ok(let bin) = CLI.find("codex"), let argv = CLI.launch(bin) else {
            NSSound.beep()
            return
        }
        // Opening a .command file needs no permission to control Terminal.
        let file = URL(fileURLWithPath: CLI.workDir).appendingPathComponent("Sign in to Codex.command")
        let script = script(argv: argv, path: CLI.env(for: bin)["PATH"] ?? "")
        guard (try? script.write(to: file, atomically: true, encoding: .utf8)) != nil else { return }
        try? FileManager.default.setAttributes([.posixPermissions: 0o700], ofItemAtPath: file.path)
        NSWorkspace.shared.open(file)
    }

    nonisolated static func script(argv: [String], path: String) -> String {
        """
        #!/bin/sh
        rm -f "$0"
        cd "$HOME"
        PATH=\(quoted(path))
        export PATH
        exec \((argv + ["login"]).map(quoted).joined(separator: " "))

        """
    }

    nonisolated private static func quoted(_ s: String) -> String {
        "'" + s.replacingOccurrences(of: "'", with: #"'\''"#) + "'"
    }
}
