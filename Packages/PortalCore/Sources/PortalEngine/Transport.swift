import Foundation
import PortalCore

public struct TransportError: Error, CustomStringConvertible, Sendable {
    public let description: String
    public init(_ text: String) { description = text }
}

public protocol CaptureHandle: AnyObject, Sendable {
    func send(_ frame: [UInt8]) throws
    var onPacket: (@Sendable (_ frame: [UInt8], _ capturedAt: TimeInterval?) -> Void)? { get set }
    var onError: (@Sendable (_ reason: String) -> Void)? { get set }
    func close()
}

public protocol PacketTransport: AnyObject, Sendable {
    func open(interface: String, filter: String) throws -> any CaptureHandle
}

public protocol Timeline: AnyObject, Sendable {
    func now() -> TimeInterval
    func schedule(after delay: TimeInterval, _ block: @escaping @Sendable () -> Void)
}

public final class DispatchTimeline: Timeline {
    private let queue: DispatchQueue

    public init(queue: DispatchQueue) {
        self.queue = queue
    }

    public func now() -> TimeInterval {
        ProcessInfo.processInfo.systemUptime
    }

    public func schedule(after delay: TimeInterval, _ block: @escaping @Sendable () -> Void) {
        queue.asyncAfter(deadline: .now() + max(0, delay), execute: block)
    }
}
