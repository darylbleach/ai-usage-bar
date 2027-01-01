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
        case .building: return
        case .failed:
            if Self.newestValidZip(in: downloads) == nil { state = .idle }
            return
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
        let bundleID = Bundle.main.bundleIdentifier ?? "unknown"
        let source = Self.downloadSource(of: zip)
        guard confirm(zip: zip, source: source, expectedBundleID: bundleID) else { return }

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

    private func confirm(zip: URL, source: String?, expectedBundleID: String) -> Bool {
        let name = zip.lastPathComponent
        let fingerprint = Self.zipProjectFingerprint(zip) ?? "Project: (couldn't read the zip)"
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "Install the update from \(name)?"
        alert.informativeText = """
        Downloaded from: \(source ?? "unknown (macOS has no record)")}
        \(fingerprint)
        Expected bundle ID: \(expectedBundleID)

        Installing builds and runs the code in this file with your account's access. \
        Only continue if you put it there yourself and trust where it came from.
        """
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Install")
        NSApp.activate(ignoringOtherApps: true)
        return alert.runModal() == .alertSecondButtonReturn
    }

    // MARK: - Steps

    private func newestZip() -> (url: URL, date: Date)? {
        Self.newestValidZip(in: downloads)
    }

    /// Newest `AIUsageBar*.zip` in `downloads` that looks like a project update (has `Package.swift`).
    /// Browser-renamed copies such as `AIUsageBar (1).zip` qualify; icon-only archives do not.
    nonisolated static func newestValidZip(in downloads: URL) -> (url: URL, date: Date)? {
        let keys: [URLResourceKey] = [.contentModificationDateKey]
        guard let items = try? FileManager.default.contentsOfDirectory(
            at: downloads, includingPropertiesForKeys: keys
        ) else { return nil }

        return items
            .filter { $0.lastPathComponent.hasPrefix("AIUsageBar") && $0.pathExtension == "zip" }
            .compactMap { url -> (url: URL, date: Date)? in
                guard zipContainsPackageSwift(url) else { return nil }
                let date = (try? url.resourceValues(forKeys: Set(keys)).contentModificationDate) ?? .distantPast
                return (url: url, date: date)
            }
            .max { $0.date < $1.date }
    }

    /// Matches the build script: `Package.swift` within three levels, not under `__MACOSX`.
    nonisolated static func zipContainsPackageSwift(_ zip: URL) -> Bool {
        guard let names = zipEntryNames(in: zip) else { return false }
        return names.contains { isProjectPackageEntry($0) }
    }

    nonisolated private static func zipEntryNames(in zip: URL) -> [String]? {
        let pipe = Pipe()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        process.arguments = ["-l", zip.path]
        process.standardOutput = pipe
        do {
            try process.run()
        } catch {
            return nil
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        let text = String(data: pipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
        return text.split(separator: "\n").compactMap { unzipListingEntryName(String($0)) }
    }

    nonisolated private static func unzipListingEntryName(_ line: String) -> String? {
        let parts = line.split(separator: " ", omittingEmptySubsequences: true)
        guard parts.count >= 4, parts[0].allSatisfy(\.isNumber) else { return nil }
        return parts.dropFirst(3).joined(separator: " ")
    }

    nonisolated private static func isProjectPackageEntry(_ name: String) -> Bool {
        guard !name.contains("__MACOSX") else { return false }
        let parts = name.split(separator: "/")
        guard parts.last == "Package.swift", parts.count <= 3 else { return false }
        return true
    }

    /// One-line summary for the install confirmation alert.
    nonisolated static func zipProjectFingerprint(_ zip: URL) -> String? {
        guard let names = zipEntryNames(in: zip),
              let package = names.first(where: { isProjectPackageEntry($0) }) else { return nil }
        let root = (package as NSString).deletingLastPathComponent
        let plist = root.isEmpty ? "Resources/Info.plist" : "\(root)/Resources/Info.plist"
        let id = names.contains(plist) ? bundleIdentifier(in: zip, entry: plist) : nil
        if let id { return "Project: \(package), bundle ID \(id)" }
        return "Project: \(package)"
    }

    nonisolated private static func bundleIdentifier(in zip: URL, entry: String) -> String? {
        let pipe = Pipe()
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/unzip")
        process.arguments = ["-p", zip.path, entry]
        process.standardOutput = pipe
        do {
            try process.run()
        } catch {
            return nil
        }
        process.waitUntilExit()
        guard process.terminationStatus == 0 else { return nil }
        let xml = pipe.fileHandleForReading.readDataToEndOfFile()
        guard let plist = try? PropertyListSerialization.propertyList(from: xml, format: nil) as? [String: Any],
              let id = plist["CFBundleIdentifier"] as? String else { return nil }
        return id
    }

    /// Host or URL from the zip's "Where from" extended attribute, when present.
    nonisolated static func downloadSource(of file: URL) -> String? {
        let name = "com.apple.metadata:kMDItemWhereFroms"
        let size = getxattr(file.path, name, nil, 0, 0, 0)
        guard size > 0 else { return nil }
        var data = Data(count: size)
        let read = data.withUnsafeMutableBytes { getxattr(file.path, name, $0.baseAddress, size, 0, 0) }
        guard read == size,
              let list = (try? PropertyListSerialization.propertyList(from: data, format: nil)) as? [String],
              let first = list.first(where: { !$0.isEmpty }) else { return nil }
        return URL(string: first)?.host ?? first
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
