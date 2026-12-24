import Foundation
import Testing
@testable import PortalEngine

@Suite struct InstalledAppTests {
    private let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    private var bundle: URL { folder.appendingPathComponent("Portal Boost.app") }
    private var executable: URL { bundle.appendingPathComponent("Contents/MacOS/PortalBitrateRelay") }

    private func install(build: String) throws {
        try FileManager.default.createDirectory(at: executable.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data().write(to: executable)
        let info = try PropertyListSerialization.data(fromPropertyList: ["CFBundleVersion": build], format: .xml, options: 0)
        try info.write(to: bundle.appendingPathComponent("Contents/Info.plist"))
    }

    @Test func anAppReplacedAfterTheOldOneWasMovedAsideIsAnUpdate() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try install(build: "49")
        let app = InstalledApp(executable: executable)
        #expect(app.launchedBuild == "49")
        #expect(app.updatedBuild == nil && !app.isReplaced)

        try FileManager.default.moveItem(at: bundle, to: folder.appendingPathComponent("Old.app"))
        #expect(app.updatedBuild == nil, "a missing app is not an update")
        #expect(app.isReplaced)

        try install(build: "50")
        #expect(app.updatedBuild == "50" && app.isReplaced)
    }

    @Test func anAppOverwrittenInPlaceIsAnUpdateAndTheSameBuildIsNot() throws {
        defer { try? FileManager.default.removeItem(at: folder) }
        try install(build: "49")
        let app = InstalledApp(executable: executable)
        try install(build: "49")
        #expect(app.updatedBuild == nil && !app.isReplaced)
        try install(build: "50")
        #expect(app.updatedBuild == "50" && app.isReplaced)
        let relaunched = InstalledApp(executable: executable)
        #expect(relaunched.updatedBuild == nil && !relaunched.isReplaced)
    }

    @Test func aRelayOutsideAnAppHasNothingToCompare() {
        let app = InstalledApp(executable: executable)
        #expect(app.launchedBuild == nil && app.updatedBuild == nil && !app.isReplaced)
    }
}
