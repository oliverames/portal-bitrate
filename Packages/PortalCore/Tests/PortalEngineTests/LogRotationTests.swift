import Darwin
import Foundation
import Testing
@testable import PortalEngine

@Suite struct LogRotationTests {
    @Test func rotationKeepsAnOpenAppendWriterLandingAtTheStart() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let log = folder.appendingPathComponent("relay.log")
        try Data(repeating: UInt8(ascii: "x"), count: 2_000).write(to: log)

        let launchd = open(log.path, O_WRONLY | O_APPEND)
        #expect(launchd >= 0)
        defer { close(launchd) }

        #expect(!LogRotation.rotateIfNeeded(log, limit: 5_000))
        #expect(LogRotation.rotateIfNeeded(log, limit: 1_000))
        let line = Array("stderr line\n".utf8)
        #expect(write(launchd, line, line.count) == line.count)

        let older = try Data(contentsOf: URL(fileURLWithPath: log.path + ".1"))
        #expect(older.count == 2_000)
        let current = try Data(contentsOf: log)
        #expect(current == Data(line), "no hole of NUL bytes before launchd's next line")

        try Data(repeating: UInt8(ascii: "y"), count: 1_500).write(to: log)
        #expect(LogRotation.rotateIfNeeded(log, limit: 1_000))
        #expect(try Data(contentsOf: URL(fileURLWithPath: log.path + ".1")).first == UInt8(ascii: "y"))
    }
}
