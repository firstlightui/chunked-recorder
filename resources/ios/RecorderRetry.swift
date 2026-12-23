import BackgroundTasks
import Foundation
import os

// All state is confined to ChunkedRecorder.queue. The scheduler sees only a
// fixed identifier, a network requirement and an earliest start date.
final class RecorderRetry {
    static let identifier = "dev.firstlightui.chunked-recorder.upload"
    private static let log = Logger(subsystem: "dev.firstlightui.chunked-recorder", category: "retry")
    private var completion: ((Bool) -> Void)?
    private var generation: UUID?
    private var scheduled: Bool?
    private var starting = false
    private let schedule: (BGProcessingTaskRequest?) throws -> Void

    init(schedule: @escaping (BGProcessingTaskRequest?) throws -> Void = { request in
        if let request { try BGTaskScheduler.shared.submit(request) }
        else { BGTaskScheduler.shared.cancel(taskRequestWithIdentifier: RecorderRetry.identifier) }
    }) {
        self.schedule = schedule
    }

    func register(load: @escaping () throws -> [RecorderTransfer]) {
        let registered = BGTaskScheduler.shared.register(forTaskWithIdentifier: Self.identifier, using: ChunkedRecorder.queue) { task in
            let token = UUID()
            task.expirationHandler = {
                ChunkedRecorder.queue.async { self.expire(token) }
            }
            self.begin(token, load: load) { success in
                task.expirationHandler = nil
                task.setTaskCompleted(success: success)
            }
        }
        if !registered { Self.log.error("Recorder background processing registration unavailable") }
    }

    private var processing: [RecorderTransfer] = []

    func begin(_ token: UUID, load: () throws -> [RecorderTransfer], complete: @escaping (Bool) -> Void) {
        guard completion == nil else { complete(false); return }
        scheduled = false
        do {
            processing = try load().filter { $0.record.canProcess }
        } catch {
            // Protected storage may not yet be available after a reboot.
            submit(after: Date().addingTimeInterval(900))
            complete(false)
            return
        }
        generation = token
        completion = complete
        reconcile(processing)
        starting = true
        for item in processing {
            item.pump()
        }
        starting = false
        checkCompletion()
    }

    func expire(_ token: UUID) {
        guard generation == token else { return }
        // The daemon owns submitted files. Expiring CPU time must not cancel them.
        finish(false)
    }

    private func finish(_ success: Bool) {
        processing = []
        generation = nil
        let done = completion
        completion = nil
        done?(success)
    }

    private func checkCompletion() {
        guard !starting, completion != nil, !processing.contains(where: { $0.uploading }) else { return }
        finish(!processing.contains { !$0.cancelled && $0.record.uploaded < $0.record.total })
    }

    private func reconcile(_ transfers: [RecorderTransfer]) {
        let eligible = transfers.filter { !$0.cancelled && $0.record.canProcess }
        if eligible.isEmpty {
            if scheduled != false { try? schedule(nil) }
            scheduled = false
        } else if scheduled != true {
            submit(after: eligible.map { $0.record.retryAt ?? Date() }.min()!)
        }
    }

    func changed(_ transfers: [RecorderTransfer]) {
        reconcile(transfers)
        checkCompletion()
    }

    private func submit(after date: Date) {
        let request = BGProcessingTaskRequest(identifier: Self.identifier)
        request.requiresNetworkConnectivity = true
        request.requiresExternalPower = false
        request.earliestBeginDate = date
        do {
            try schedule(request)
            scheduled = true
        } catch {
            // Scheduling is opportunistic. Preserve the spool and foreground path.
            Self.log.error("Recorder background processing request unavailable")
        }
    }
}

extension RecorderRecord {
    var canProcess: Bool {
        state != "recording" && uploaded < total && (attempts == 0 || retryAt != nil)
    }
}
