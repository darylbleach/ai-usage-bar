import AppKit
import Foundation
import Observation

/// Installs new versions from an AIUsageBar*.zip dropped into ~/Downloads.
/// Building a zip runs the code inside it, so you confirm where it came from first.
/// The new app is built, checked and copied next to the current one before this app
/// quits; the current app is only removed once the new one has opened.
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
        guard appURL.pathExtension == "app", let bundleID = Bundle.main.bundleIdentifier else {
            state = .failed("Run the built .app to install updates")
            return
        }

        // Work on a private copy, so the file can't change after you approve it.
        let fm = FileManager.default
        let source = Self.downloadSource(of: zip)
        let work = fm.temporaryDirectory.appendingPathComponent("aiusagebar-update-\(UUID().uuidString)")
        let copy = work.appendingPathComponent("update.zip")
        do {
            try fm.createDirectory(at: work, withIntermediateDirectories: true,
                                   attributes: [.posixPermissions: 0o700])
            try fm.copyItem(at: zip, to: copy)
        } catch {
            try? fm.removeItem(at: work)
            state = .failed("Couldn't read the downloaded update")
            return
        }
        guard confirm(zip: zip, source: source, expectedBundleID: bundleID) else {
            try? fm.removeItem(at: work)
            return
        }

        state = .building
        Task {
            let result = await Task.detached { () -> BuildResult in
                defer { try? FileManager.default.removeItem(at: work) }
                switch Updater.build(zip: copy, in: work, bundleID: bundleID) {
                case .success(let built): return Updater.stage(built, beside: appURL, bundleID: bundleID)
                case .failure(let message): return .failure(message)
                }
            }.value
            switch result {
            case .success(let staged):
                swapAndRelaunch(staged: staged, zip: zip, appURL: appURL)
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
        // Cancel comes first so that pressing Return doesn't install.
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

    enum BuildResult: Sendable {
        case success(URL)
        case failure(String)
    }

    /// Where the browser says the file came from, e.g. "github.com". nil if not recorded.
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

    /// Unpacks and builds the zip inside `work`. Refuses a zip that isn't this app's project.
    nonisolated static func build(zip: URL, in work: URL, bundleID: String, log logURL: URL = logURL) -> BuildResult {
        let script = """
        set -euo pipefail
        export PATH="/usr/bin:/bin:/usr/sbin:/sbin:$PATH"
        SRC="$2/source"
        ditto -x -k "$1" "$SRC"
        PKG="$(find "$SRC" -maxdepth 3 -name Package.swift -not -path '*/__MACOSX/*' -print -quit)"
        if [ -z "$PKG" ]; then echo "No Package.swift found in the zip"; exit 1; fi
        cd "$(dirname "$PKG")"
        ID="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleIdentifier' Resources/Info.plist)"
        if [ "$ID" != "$3" ]; then echo "This zip is for $ID, not $3"; exit 1; fi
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
        process.arguments = ["-c", script, "updater", zip.path, work.path, bundleID]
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

    /// Copies the new app into the same folder as the current one and checks the copy,
    /// so a full disk or missing permission shows up while the current app still runs.
    nonisolated static func stage(_ built: URL, beside appURL: URL, bundleID: String) -> BuildResult {
        let staged = appURL.deletingLastPathComponent()
            .appendingPathComponent(".AIUsageBar-new-\(UUID().uuidString).app")
        let fm = FileManager.default
        guard Shell.run("/usr/bin/ditto", [built.path, staged.path]).status == 0 else {
            try? fm.removeItem(at: staged)
            return .failure("Couldn't copy the new version next to the current app")
        }
        guard Bundle(url: staged)?.bundleIdentifier == bundleID,
              Shell.run("/usr/bin/codesign", ["--verify", "--strict", staged.path]).status == 0 else {
            try? fm.removeItem(at: staged)
            return .failure("The new version is damaged, so it wasn't installed")
        }
        return .success(staged)
    }

    /// $1 pid to wait for, $2 new app, $3 current app, $4 where to keep the current app
    /// meanwhile, $5 command that opens an app. Puts the current app back if a step fails.
    nonisolated static let swapScript = """
    while /bin/kill -0 "$1" 2>/dev/null; do /bin/sleep 0.2; done
    if ! /bin/mv "$3" "$4"; then
      echo "Couldn't move the current app"
      /bin/rm -rf "$2"
      "$5" "$3"
      exit 1
    fi
    if /bin/mv "$2" "$3" && "$5" "$3"; then
      /bin/rm -rf "$4"
      exit 0
    fi
    echo "Couldn't open the new version, so the previous one was put back"
    /bin/rm -rf "$3" "$2"
    /bin/mv "$4" "$3"
    "$5" "$3"
    exit 1
    """

    private func swapAndRelaunch(staged: URL, zip: URL, appURL: URL) {
        let backup = appURL.deletingLastPathComponent()
            .appendingPathComponent(".AIUsageBar-old-\(UUID().uuidString).app")

        // A detached helper waits for this app to quit, swaps the two, and opens the result.
        let helper = Process()
        helper.executableURL = URL(fileURLWithPath: "/bin/bash")
        helper.arguments = ["-c", "(\n\(Self.swapScript)\n) >>\"$6\" 2>&1 &", "swap",
                            "\(ProcessInfo.processInfo.processIdentifier)", staged.path, appURL.path,
                            backup.path, "/usr/bin/open", Self.logURL.path]
        do {
            try helper.run()
        } catch {
            try? FileManager.default.removeItem(at: staged)
            state = .failed("Couldn't start the installer")
            return
        }
        UserDefaults.standard.set(Date().timeIntervalSince1970, forKey: installedKey)
        try? FileManager.default.trashItem(at: zip, resultingItemURL: nil)
        NSApp.terminate(nil)
    }
}
