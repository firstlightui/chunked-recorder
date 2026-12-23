import Foundation
import UIKit

final class RecorderTransfer {
    let spool: RecorderSpool
    private let transport: RecorderTransport
    var record: RecorderRecord
    var level: Float = 0
    var rate: Double = 0
    var samples: [Float] = []
    private var encoder: RecorderAAC?
    private var pendingAudio: Data?
    var task: URLSessionTask?
    private(set) var cancelled = false
    var uploading: Bool { record.ticket != nil }
    var onTransferChange: (() -> Void)?

    init(_ record: RecorderRecord, spool: RecorderSpool, transport: RecorderTransport = .shared) {
        self.transport = transport
        self.record = record
        self.spool = spool
    }

    var pendingMs: Int { rate > 0 ? Int((Double(samples.count) * 1000 / rate).rounded()) : 0 }

    var snapshot: [String: Any] {
        ["id": record.id, "state": record.state, "reason": record.reason,
         "elapsedMs": record.elapsedMs + pendingMs, "level": level, "total": record.total,
         "uploaded": record.uploaded, "failed": record.attempts > 0 && record.retryAt == nil ? 1 : 0,
         "needsCredentials": record.needsCredentials, "uploadStatus": record.uploadStatus ?? 0]
    }

    func notify() {
        let payload = snapshot
        DispatchQueue.main.async { [weak self] in
            guard self != nil, UIApplication.shared.applicationState != .background else { return }
            LaravelBridge.shared.send?("FirstlightUI\\ChunkedRecorder\\Events\\RecordingUpdated", payload)
        }
    }

    func append(_ frames: [Float]) throws {
        let limit = Int((rate * Double(record.timesliceMs) / 1000).rounded())
        var remaining = frames[...]
        while !remaining.isEmpty {
            // Wait for the next sample so an exact-boundary Stop drains the
            // codec into the last real chunk instead of creating a padding chunk.
            if samples.count == limit { try flush(final: false) }
            let count = min(limit - samples.count, remaining.count)
            samples.append(contentsOf: remaining.prefix(count))
            remaining = remaining.dropFirst(count)
        }
        level = min(1, sqrt(frames.reduce(Float.zero) { $0 + $1 * $1 } / Float(frames.count)))
    }

    func flush(final: Bool = true) throws {
        guard !samples.isEmpty else { return }
        if pendingAudio == nil {
            if encoder == nil { encoder = try RecorderAAC(rate: rate) }
            pendingAudio = try encoder!.encode(samples, final: final)
        } else if final, let encoder {
            // A failed spool write paused capture. Keep the delayed frames
            // without submitting the same PCM to the encoder a second time.
            pendingAudio!.append(try encoder.drain())
        }
        let duration = pendingMs
        try spool.append(pendingAudio!, duration: duration, to: &record)
        pendingAudio = nil
        if final { encoder = nil }
        samples.removeAll(keepingCapacity: true)
        try spool.save(record)
        pump()
    }

    func stopTransfers() {
        if let ticket = record.ticket { transport.forget(ticket) }
        record.ticket = nil
        task?.cancel()
        task = nil
    }

    func cancel() {
        cancelled = true
        stopTransfers()
        samples = []
        encoder = nil
        pendingAudio = nil
        record.headers = [:]
    }

    func renew(headers: [String: String]) throws {
        guard !record.terminal else { throw RecorderFault.INVALID_STATE }
        var next = record
        next.uploadStatus = nil
        next.headers = headers
        _ = try next.request()
        next.attempts = 0
        next.retryAt = nil
        next.ticket = nil
        next.needsCredentials = false
        try spool.save(next)
        stopTransfers()
        record = next
    }

    func pump() {
        guard !cancelled, !uploading, !record.needsCredentials, record.uploaded < record.total else { return }
        guard record.attempts == 0 || record.retryAt != nil else { return }
        do {
            let file = spool.chunk(record.uploaded)
            guard try file.checkResourceIsReachable() else { throw RecorderFault.STORAGE_ERROR }
            let request = try record.request()
            let ticket = UUID().uuidString
            record.ticket = ticket
            try spool.save(record)
            transport.enqueue(self, ticket: ticket, request: request, file: file)
        } catch {
            record.ticket = nil
            record.attempts = 1
            record.retryAt = nil
            try? spool.save(record)
            notify()
            onTransferChange?()
        }
    }

    func finish(_ status: Int) {
        task = nil
        record.ticket = nil
        var next = record
        next.complete(status: status)
        if next.state == "stopped", next.uploaded == next.total { next.headers = [:] }
        do {
            try spool.save(next)
            if next.uploaded > record.uploaded || next.uploadStatus == 409 {
                // Relaunch also sweeps acknowledged files if deletion is interrupted.
                try? FileManager.default.removeItem(at: spool.chunk(record.uploaded))
            }
            record = next
            pump()
        } catch {
            record.attempts = 1
            record.retryAt = nil
        }
        onTransferChange?()
        notify()
    }
}
