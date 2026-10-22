import AppKit
import Foundation
import Observation

/// Installs new versions from an AIUsageBar*.zip dropped into ~/Downloads:
/// builds it in a temp folder, swaps the running .app, and relaunches.
@MainActor
@Observable
final class Updater {
    enum State: Equatable {
        case idle
        case available(URL)
        case building
        case failed(String)
    }

    var state: State = .idle

    nonisolated static let logURL = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Library/Logs/AIUsageBar/update.log")

    @ObservationIgnored private let installedKey = "update.installedZipDate"
    @ObservationIgnored private let downloads = FileManager.default.homeDirectoryForCurrentUser
        .appendingPathComponent("Downloads", isDirectory: true)

    init() {
        // First launch: ignore zips that are already sitting in Downloads.
        if UserDefaults.standard.object(forKey: installedKey) == nil {
            UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: installedKey)
        }
    }

    func check() {
        switch state {
        case .building, .failed: return
        default: break
        }
        guard let zip = newestZip(),
              zip.date.timeIntervalSince1970 > UserDefaults.standard.double(forKey: installedKey) else {
            state = .idle
            return
        }
        state = .available(zip.url)
    }

    func retry() {
        state = .idle
        check()
    }

    func install() {
        guard case .available(let zip) = state else { return }
        let appURL = Bundle.main.bundleURL
        guard appURL.pathExtension == "app" else {
            state = .failed("Run the built .app to install updates")
            return
        }

        state = .building
        Task {
            let result = await Task.detached { Updater.build(zip: zip) }.value
            switch result {
            case .success(let newApp):
                swapAndRelaunch(newApp: newApp, zip: zip, appURL: appURL)
            case .failure(let message):
                state = .failed(message)
            }
        }
    }

    // MARK: - Steps

    private func newestZip() -> (url: URL, date: Date)? {
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: downloads, includingPropertiesForKeys: keys
        ) else { return nil }

        return items
            .filter { $0.lastPathComponent.hasPrefix("AIUsageBar") && $0.pathExtension == "zip" }
            .map { url -> (url: URL, date: Date) in
                let date = (try? url.resourceValues(forKeys: Set(keys)).contentModificationDate) ?? .distantPast
                return (url: url, date: date)
            }
            .max { $0.date < $1.date }
    }

    enum BuildResult: Sendable {
        case success(URL)
        case failure(String)
    }

    nonisolated static func build(zip: URL) -> BuildResult {
        let script = """
        set -euo pipefail
        export PATH="/usr/bin:/bin:/usr/sbin:/sbin:$PATH"
        WORK="$(mktemp -d -t aiusagebar)"
        ditto -x -k "$1" "$WORK"
        PKG="$(find "$WORK" -maxdepth 3 -name Package.swift -not -path '*/__MACOSX/*' -print -quit)"
        if [ -z "$PKG" ]; then echo "No Package.swift found in the zip"; exit 1; fi
        cd "$(dirname "$PKG")"
        /bin/bash ./bundle.sh
        echo "APP=$(pwd)/build/AIUsageBar.app"
        """

        let fm = FileManager.default
        try? fm.createDirectory(at: logURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        fm.createFile(atPath: logURL.path, contents: nil)
        guard let handle = try? FileHandle(forWritingTo: logURL) else {
            return .failure("Couldn't write the update log")
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = ["-c", script, "updater", zip.path]
        process.standardOutput = handle
        process.standardError = handle
        do {
            try process.run()
        } catch {
            try? handle.close()
            return .failure("Couldn't start the build")
        }
        process.waitUntilExit()
        try? handle.close()

        let log = (try? String(contentsOf: logURL, encoding: .utf8)) ?? ""
        guard process.terminationStatus == 0,
              let line = log.split(separator: "\n").last(where: { $0.hasPrefix("APP=") }) else {
            return .failure("Build failed. See ~/Library/Logs/AIUsageBar/update.log")
        }
        return .success(URL(fileURLWithPath: String(line.dropFirst("APP=".count))))
    }

    private func swapAndRelaunch(newApp: URL, zip: URL, appURL: URL) {
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: installedKey)
        try? FileManager.default.trashItem(at: zip, resultingItemURL: nil)

        // A detached helper waits for this app to quit, replaces it, and reopens it.
        let pid = ProcessInfo.processInfo.processIdentifier
        let script = """
        ( while /bin/kill -0 \(pid) 2>/dev/null; do sleep 0.2; done
          /bin/rm -rf "$2"
          /usr/bin/ditto "$1" "$2"
          /usr/bin/open "$2" ) >/dev/null 2>&1 &
        """
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/bash")
        helper.arguments = ["-c", script, "swap", newApp.path, appURL.path]
        do {
            try helper.run()
        } catch {
            state = .failed("Couldn't start the installer")
            return
        }
        NSApp.terminate(nil)
    }
}
