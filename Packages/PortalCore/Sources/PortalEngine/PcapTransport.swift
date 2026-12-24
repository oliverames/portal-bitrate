import Cpcap
import Dispatch
import Foundation
import PortalCore

public final class PcapTransport: PacketTransport, @unchecked Sendable {
    private let queue: DispatchQueue

    public init(queue: DispatchQueue) {
        self.queue = queue
    }

    public func open(interface: String, filter: String) throws -> any CaptureHandle {
        try PcapCapture(interface: interface, filter: filter, queue: queue)
    }
}

final class PcapCapture: CaptureHandle, @unchecked Sendable {
    private var pcap: OpaquePointer?
    private var source: DispatchSourceRead?
    private let queue: DispatchQueue
    var onPacket: (@Sendable ([UInt8], TimeInterval?) -> Void)?
    var onError: (@Sendable (String) -> Void)?
    private var draining = false
    private var closed = false

    init(interface: String, filter: String, queue: DispatchQueue) throws {
        self.queue = queue
        var error = [CChar](repeating: 0, count: Int(PCAP_ERRBUF_SIZE))
        guard let created = pcap_create(interface, &error) else {
            throw TransportError(String(decoding: error.prefix(while: { $0 != 0 }).map { UInt8(bitPattern: $0) }, as: UTF8.self))
        }
        pcap = created
        do {
            pcap_set_snaplen(created, 65535)
            pcap_set_promisc(created, 0)
            pcap_set_timeout(created, 1000)
            pcap_set_buffer_size(created, 4 << 20)
            guard pcap_set_immediate_mode(created, 1) == 0 else { throw TransportError("the adapter does not support immediate mode") }
            let activated = pcap_activate(created)
            guard activated >= 0 else { throw TransportError(text(created)) }
            var program = bpf_program()
            guard pcap_compile(created, &program, filter, 1, PCAP_NETMASK_UNKNOWN) == 0 else {
                throw TransportError("the capture filter was rejected: \(text(created))")
            }
            guard pcap_setfilter(created, &program) == 0 else {
                pcap_freecode(&program)
                throw TransportError("the capture filter could not be applied: \(text(created))")
            }
            pcap_freecode(&program)
            let descriptor = pcap_get_selectable_fd(created)
            guard descriptor >= 0 else { throw TransportError("the capture cannot be watched") }
            // A read returns at once when nothing has arrived, so the queue is never held up.
            _ = fcntl(descriptor, F_SETFL, fcntl(descriptor, F_GETFL) | O_NONBLOCK)
            let source = DispatchSource.makeReadSource(fileDescriptor: descriptor, queue: queue)
            source.setEventHandler { [weak self] in self?.drain() }
            self.source = source
            source.resume()
        } catch {
            pcap_close(created)
            pcap = nil
            throw error
        }
    }

    private func text(_ handle: OpaquePointer) -> String {
        String(cString: pcap_geterr(handle))
    }

    private func drain() {
        guard let pcap, !closed else { return }
        draining = true
        let status = pcap_dispatch(pcap, -1, { context, header, bytes in
            guard let context, let header, let bytes else { return }
            let capture = Unmanaged<PcapCapture>.fromOpaque(context).takeUnretainedValue()
            guard !capture.closed else { return }
            let count = Int(header.pointee.caplen)
            let frame = Array(UnsafeRawBufferPointer(start: bytes, count: count))
            let stamp = Double(header.pointee.ts.tv_sec) + Double(header.pointee.ts.tv_usec) / 1_000_000
            capture.onPacket?(frame, capture.uptime(at: stamp))
        }, Unmanaged.passUnretained(self).toOpaque())
        draining = false
        if closed {
            // pcap_close is only safe once pcap_dispatch has returned.
            pcap_close(pcap)
            self.pcap = nil
            return
        }
        if status < 0 {
            onError?(text(pcap))
        }
    }

    private func uptime(at stamp: TimeInterval) -> TimeInterval {
        let uptimeNow = ProcessInfo.processInfo.systemUptime
        let fromWall = stamp - (Date().timeIntervalSince1970 - uptimeNow)
        return abs(fromWall - uptimeNow) < 5 ? fromWall : stamp
    }

    func send(_ frame: [UInt8]) throws {
        guard let pcap, !closed else { throw TransportError("the capture is closed") }
        let status = frame.withUnsafeBytes { buffer in
            pcap_sendpacket(pcap, buffer.bindMemory(to: UInt8.self).baseAddress, Int32(frame.count))
        }
        if status != 0 { throw TransportError(text(pcap)) }
    }

    func close() {
        closed = true
        if let source {
            source.cancel()
            self.source = nil
        }
        if let pcap {
            if draining {
                pcap_breakloop(pcap)
            } else {
                pcap_close(pcap)
                self.pcap = nil
            }
        }
    }

    deinit {
        close()
    }
}
