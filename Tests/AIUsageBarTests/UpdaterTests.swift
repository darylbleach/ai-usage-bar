import XCTest
@testable import AIUsageBar

final class UpdaterTests: XCTestCase {
    private var dir: URL!
    private let fm = FileManager.default
    private let id = "com.example.AIUsageBar"

    override func setUpWithError() throws {
        dir = fm.temporaryDirectory.appendingPathComponent("updater-tests-\(UUID().uuidString)")
        try fm.createDirectory(at: dir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try fm.removeItem(at: dir)
    }

    private func write(_ text: String, _ path: String) throws {
        let url = dir.appendingPathComponent(path)
        try fm.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try text.write(to: url, atomically: true, encoding: .utf8)
    }

    private func read(_ path: String) -> String? {
        try? String(contentsOf: dir.appendingPathComponent(path), encoding: .utf8)
    }

    // MARK: - Swapping

    /// `opener` stands in for /usr/bin/open.
    private func swap(opener: String) -> Int32 {
        let p = { self.dir.appendingPathComponent($0).path }
        // 99999999 is above macOS's highest pid, so there is nothing to wait for.
        return Shell.run("/bin/bash", ["-c", Updater.swapScript, "swap", "99999999",
                                       p("new.app"), p("App.app"), p("old.app"), opener]).status
    }

    func testSwapInstallsNewApp() throws {
        try write("old", "App.app/v")
        try write("new", "new.app/v")
        XCTAssertEqual(swap(opener: "/usr/bin/true"), 0)
        XCTAssertEqual(read("App.app/v"), "new")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: dir.path), ["App.app"])
    }

    func testSwapKeepsOldAppWhenNewOneIsMissing() throws {
        try write("old", "App.app/v")
        XCTAssertNotEqual(swap(opener: "/usr/bin/true"), 0)
        XCTAssertEqual(read("App.app/v"), "old")
    }

    func testSwapRestoresOldAppWhenNewOneWontOpen() throws {
        try write("old", "App.app/v")
        try write("new", "new.app/v")
        XCTAssertNotEqual(swap(opener: "/usr/bin/false"), 0)
        XCTAssertEqual(read("App.app/v"), "old")
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: dir.path), ["App.app"])
    }

    // MARK: - Building

    private func plist(_ id: String) -> String {
        """
        <?xml version="1.0" encoding="UTF-8"?>
        <plist version="1.0"><dict>
        <key>CFBundleIdentifier</key><string>\(id)</string>
        <key>CFBundleExecutable</key><string>AIUsageBar</string>
        <key>CFBundlePackageType</key><string>APPL</string>
        </dict></plist>
        """
    }

    /// Zips a stand-in project whose bundle.sh wraps a system tool as the app.
    private func build(id zipID: String) throws -> Updater.BuildResult {
        try write("", "project/Package.swift")
        try write(plist(zipID), "project/Resources/Info.plist")
        try write("""
        set -e
        mkdir -p build/AIUsageBar.app/Contents/MacOS
        cp /usr/bin/true build/AIUsageBar.app/Contents/MacOS/AIUsageBar
        cp Resources/Info.plist build/AIUsageBar.app/Contents/
        codesign --force --sign - build/AIUsageBar.app
        """, "project/bundle.sh")
        let zip = dir.appendingPathComponent("update.zip")
        XCTAssertEqual(Shell.run("/usr/bin/ditto", ["-c", "-k", "--keepParent",
                                                    dir.appendingPathComponent("project").path, zip.path]).status, 0)
        return Updater.build(zip: zip, in: dir.appendingPathComponent("work"), bundleID: id,
                             log: dir.appendingPathComponent("update.log"))
    }

    func testBuildsAndStagesNextToCurrentApp() throws {
        guard case .success(let built) = try build(id: id) else { return XCTFail(read("update.log") ?? "") }
        let current = dir.appendingPathComponent("Apps/AIUsageBar.app")
        try write("old", "Apps/AIUsageBar.app/v")
        guard case .success(let staged) = Updater.stage(built, beside: current, bundleID: id) else {
            return XCTFail("not staged")
        }
        XCTAssertEqual(staged.deletingLastPathComponent().path, current.deletingLastPathComponent().path)
        XCTAssertEqual(read("Apps/AIUsageBar.app/v"), "old")
    }

    func testRefusesAnotherAppsProject() throws {
        guard case .failure = try build(id: "com.other.App") else { return XCTFail("built another app") }
        XCTAssertTrue(read("update.log")?.contains("This zip is for com.other.App") ?? false)
    }

    func testRefusesDamagedApp() throws {
        guard case .success(let built) = try build(id: id) else { return XCTFail(read("update.log") ?? "") }
        try Data("changed".utf8).write(to: built.appendingPathComponent("Contents/MacOS/AIUsageBar"))
        try fm.createDirectory(at: dir.appendingPathComponent("Apps"), withIntermediateDirectories: true)
        let current = dir.appendingPathComponent("Apps/AIUsageBar.app")
        guard case .failure = Updater.stage(built, beside: current, bundleID: id) else {
            return XCTFail("staged a damaged app")
        }
        XCTAssertEqual(try fm.contentsOfDirectory(atPath: dir.appendingPathComponent("Apps").path), [])
    }

    // MARK: - Download source

    func testZipContainsPackageSwiftRejectsIconsOnlyArchive() throws {
        let icons = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Downloads/AIUsageBar-icons.zip")
        try write("", "icons-only/claude.png")
        let zip = dir.appendingPathComponent("AIUsageBar-icons-test.zip")
        XCTAssertEqual(Shell.run("/usr/bin/ditto", ["-c", "-k", "--keepParent",
                                                    dir.appendingPathComponent("icons-only").path, zip.path]).status, 0)
        XCTAssertFalse(Updater.zipContainsPackageSwift(zip))
    }

    func testZipProjectFingerprint() throws {
        guard case .success(let built) = try build(id: id) else { return XCTFail(read("update.log") ?? "") }
        let zip = dir.appendingPathComponent("AIUsageBar-release.zip")
        XCTAssertEqual(Shell.run("/usr/bin/ditto", ["-c", "-k", "--keepParent",
                                                    built.deletingLastPathComponent().deletingLastPathComponent().path,
                                                    zip.path]).status, 0)
        let fingerprint = Updater.zipProjectFingerprint(zip)
        XCTAssertTrue(fingerprint?.contains("Package.swift") ?? false)
        XCTAssertTrue(fingerprint?.contains(id) ?? false)
    }

    func testZipContainsPackageSwiftAcceptsTwoFolderDepth() throws {
        try write("", "a/b/Package.swift")
        let zip = dir.appendingPathComponent("AIUsageBar-nested.zip")
        XCTAssertEqual(Shell.run("/usr/bin/ditto", ["-c", "-k", "--keepParent",
                                                    dir.appendingPathComponent("a").path, zip.path]).status, 0)
        XCTAssertTrue(Updater.zipContainsPackageSwift(zip))
    }

    func testNewestValidZipSkipsNewerIconsForOlderProject() throws {
        let folder = dir.appendingPathComponent("downloads")
        try fm.createDirectory(at: folder, withIntermediateDirectories: true)
        try write("", "icons/claude.png")
        try write("", "project/Package.swift")
        let icons = folder.appendingPathComponent("AIUsageBar-icons.zip")
        let project = folder.appendingPathComponent("AIUsageBar (1).zip")
        XCTAssertEqual(Shell.run("/usr/bin/ditto", ["-c", "-k", "--keepParent",
                                                    dir.appendingPathComponent("icons").path, icons.path]).status, 0)
        XCTAssertEqual(Shell.run("/usr/bin/ditto", ["-c", "-k", "--keepParent",
                                                    dir.appendingPathComponent("project").path, project.path]).status, 0)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 2_000)],
                             ofItemAtPath: project.path)
        try fm.setAttributes([.modificationDate: Date(timeIntervalSince1970: 3_000)],
                             ofItemAtPath: icons.path)
        let picked = Updater.newestValidZip(in: folder)
        XCTAssertEqual(picked?.url.lastPathComponent, "AIUsageBar (1).zip")
    }

    func testDownloadSource() throws {
        try write("zip", "a.zip")
        let file = dir.appendingPathComponent("a.zip")
        XCTAssertNil(Updater.downloadSource(of: file))
        let value = try PropertyListSerialization.data(
            fromPropertyList: ["https://files.example.com/a.zip", "https://example.com/"], format: .binary, options: 0)
        let status = value.withUnsafeBytes {
            setxattr(file.path, "com.apple.metadata:kMDItemWhereFroms", $0.baseAddress, value.count, 0, 0)
        }
        XCTAssertEqual(status, 0)
        XCTAssertEqual(Updater.downloadSource(of: file), "files.example.com")
    }
}
