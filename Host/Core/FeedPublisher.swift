//
//  FeedPublisher.swift
//  Viewfinder
//
//  Writes frames into the shared memory segment the virtual camera reads.
//

import CoreVideo
import Foundation

final class FeedPublisher {
    enum Failure: Error, CustomStringConvertible {
        case cannotOpen
        var description: String { "Could not open the shared memory feed (\(String(cString: strerror(errno))))." }
    }

    private let feed: OpaquePointer
    private let pid = getpid()

    init() throws {
        guard let feed = vf_feed_open(true) else { throw Failure.cannotOpen }
        self.feed = feed
        vf_feed_claim(feed, pid)
    }

    deinit {
        vf_feed_withdraw(feed, pid)
        vf_feed_close(feed)
    }

    /// False once another Viewfinder (app or CLI) has taken over the feed.
    var isOwner: Bool { vf_feed_is_owner(feed, pid) }

    func reclaim() { vf_feed_claim(feed, pid) }

    func setSourceName(_ name: String) { vf_feed_set_source_name(feed, name) }

    func heartbeat() { vf_feed_heartbeat(feed) }

    /// Simulators where Viewfinder is turned off; apps already running there show a "camera removed" card.
    func setRemovedSimulators(_ udids: [String]) {
        let copies = udids.map { strdup($0) }
        defer { copies.forEach { free($0) } }
        let pointers = copies.map { UnsafePointer<CChar>($0) }
        pointers.withUnsafeBufferPointer { vf_feed_set_removed(feed, $0.baseAddress, $0.count) }
    }

    /// Copies an upright BGRA frame into the next slot.
    @discardableResult
    func publish(_ buffer: CVPixelBuffer) -> Bool {
        guard isOwner, CVPixelBufferGetPixelFormatType(buffer) == kCVPixelFormatType_32BGRA else { return false }
        let width = UInt32(CVPixelBufferGetWidth(buffer)), height = UInt32(CVPixelBufferGetHeight(buffer))

        var bytesPerRow: UInt32 = 0, slot: UInt32 = 0
        guard let destination = vf_feed_begin_frame(feed, width, height, &bytesPerRow, &slot) else { return false }

        CVPixelBufferLockBaseAddress(buffer, .readOnly)
        defer { CVPixelBufferUnlockBaseAddress(buffer, .readOnly) }
        guard let source = CVPixelBufferGetBaseAddress(buffer) else { return false }
        let sourceBytesPerRow = CVPixelBufferGetBytesPerRow(buffer)
        let rowBytes = Int(width) * 4
        if sourceBytesPerRow == Int(bytesPerRow) {
            memcpy(destination, source, rowBytes * Int(height))
        } else {
            for row in 0..<Int(height) {
                memcpy(destination + row * Int(bytesPerRow), source + row * sourceBytesPerRow, rowBytes)
            }
        }
        vf_feed_commit_frame(feed, slot)
        return true
    }

    /// The app reading the feed, if one has in the last second.
    var connectedClient: String? {
        var pid: Int32 = 0
        var name = [CChar](repeating: 0, count: 256)
        guard vf_feed_client(feed, 1_000_000_000, &pid, &name, name.count) else { return nil }
        let bundle = String(cString: name)
        return bundle.isEmpty ? "pid \(pid)" : bundle
    }
}
