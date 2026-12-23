import AVFoundation
import UIKit

enum ChunkedRecorderFunctions {
    class Action: BridgeFunction {
        func execute(parameters: [String: Any]) throws -> [String: Any] {
            ChunkedRecorder.queue.sync {
                do {
                    return BridgeResponse.success(data: try ChunkedRecorder.shared.run(self, parameters))
                } catch {
                    let fault = error as? RecorderFault ?? .STORAGE_ERROR
                    return BridgeResponse.error(code: fault.rawValue, message: fault.rawValue)
                }
            }
        }
    }
    final class Start: Action {}
    final class Pause: Action {}
    final class Resume: Action {}
    final class Stop: Action {}
    final class Status: Action {}
    final class Cancel: Action {}
    final class Retry: Action {}
    final class Wipe: Action {}
}

final class ChunkedRecorder {
    typealias Actions = ChunkedRecorderFunctions
    static let shared = ChunkedRecorder()
    static let queue = DispatchQueue(label: "firstlight.chunked-recorder", qos: .userInitiated)
    private var recordings: [String: RecorderTransfer] = [:]
    private var loaded = false
    private var engine: AVAudioEngine?
    private var observers: [NSObjectProtocol] = []
    private var watchdog: DispatchSourceTimer?
    private var lastInput = DispatchTime.now()
    private var lastEvent = DispatchTime.now()
    private let retry = RecorderRetry()

    // NativePHP calls ios.init_function synchronously during App.init.
    static func registerBackgroundTasks() {
        _ = registration
    }

    static func handleBackgroundEvents(_ identifier: String, completionHandler: @escaping () -> Void) -> Bool {
        guard identifier == RecorderTransport.identifier else { return false }
        queue.async {
            do {
                try shared.load()
                RecorderTransport.shared.handleEvents(completionHandler)
                shared.drain()
            } catch {
                DispatchQueue.main.async { completionHandler() }
            }
        }
        return true
    }

    private static let registration: Void = {
        shared.retry.register {
            try shared.load()
            return Array(shared.recordings.values)
        }
    }()

    private func transfer(_ record: RecorderRecord, spool: RecorderSpool) -> RecorderTransfer {
        let item = RecorderTransfer(record, spool: spool)
        item.onTransferChange = { [weak self, weak item] in
            guard let self else { return }
            if let item, item.record.terminal, item.record.state != "stopped" {
                try? self.pause(item, reason: "", stop: true)
            }
            self.retry.changed(Array(self.recordings.values))
        }
        return item
    }

    private init() {
        _ = NotificationCenter.default.addObserver(forName: UIApplication.didBecomeActiveNotification, object: nil, queue: nil) { _ in
            Self.queue.async {
                guard (try? Self.shared.load()) != nil else { return }
                Self.shared.drain()
            }
        }
    }

    private func drain() {
        recordings.values.forEach { $0.pump() }
        retry.changed(Array(recordings.values))
    }

    private func directories(requireCleanup: Bool = false) throws -> [URL] {
        let entries = try FileManager.default.contentsOfDirectory(at: RecorderSpool.root(), includingPropertiesForKeys: nil)
        for entry in entries where entry.pathExtension == "deleting" {
            do { try RecorderSpool.destroy(entry.deletingPathExtension()) }
            catch { if requireCleanup { throw RecorderFault.STORAGE_ERROR } }
        }
        return entries.filter { UUID(uuidString: $0.lastPathComponent) != nil }
    }

    private func load() throws {
        if FileManager.default.fileExists(atPath: RecorderSpool.wipeMarker.path) { try wipe() }
        guard !loaded else { return }
        var restored: [String: RecorderTransfer] = [:]
        for directory in try directories() {
            // A protected directory that cannot be listed is not an empty spool.
            guard try FileManager.default.contentsOfDirectory(atPath: directory.path).contains("record") else {
                try RecorderSpool.destroy(directory)
                continue
            }
            let spool = try RecorderSpool(directory: directory, create: false)
            let record = try spool.restore()
            restored[record.id] = transfer(record, spool: spool)
        }
        recordings = restored
        loaded = true
        RecorderTransport.shared.reconnect(Array(restored.values))
    }

    private func wipe() throws {
        detach()
        recordings.values.forEach { $0.cancel() }
        recordings.removeAll()
        defer { retry.changed([]) }
        loaded = false
        _ = try RecorderSpool.root()
        try Data().write(to: RecorderSpool.wipeMarker, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        let cancellation = Result { try RecorderTransport.shared.cancelQueued() }
        try RecorderSpool.wipe()
        try cancellation.get()
        try FileManager.default.removeItem(at: RecorderSpool.wipeMarker)
    }

    func run(_ action: Actions.Action, _ args: [String: Any]) throws -> [String: Any] {
        if action is Actions.Wipe {
            try wipe()
            return ["ok": true]
        }
        guard let id = args["id"] as? String,
              id.range(of: #"\A[A-Za-z0-9_-]{1,128}\z"#, options: .regularExpression) != nil else {
            throw RecorderFault.INVALID_ARGUMENT
        }
        try load()
        if action is Actions.Start {
            guard let slice = (args["timesliceMs"] ?? 5000) as? Int, (1000...60000).contains(slice),
                  let url = args["url"] as? String else { throw RecorderFault.INVALID_ARGUMENT }
            let record = RecorderRecord(id: id, url: url, headers: try headers(args), timesliceMs: slice)
            _ = try record.request()
            guard !recordings.values.contains(where: { $0.record.state != "stopped" }) else { throw RecorderFault.BUSY }
            guard recordings[id] == nil else { throw RecorderFault.INVALID_STATE }
            try permission()
            let directory = try RecorderSpool.root().appending(path: UUID().uuidString, directoryHint: .isDirectory)
            do {
                let spool = try RecorderSpool(directory: directory, create: true)
                let transfer = transfer(record, spool: spool)
                try spool.save(record)
                try capture(transfer)
                recordings[id] = transfer
            } catch {
                try? RecorderSpool.destroy(directory)
                throw error
            }
        }
        guard let item = recordings[id] else {
            if action is Actions.Cancel {
                // After key deletion we cannot associate a leftover directory with an ID.
                _ = try directories(requireCleanup: true)
                return ["ok": true]
            }
            throw RecorderFault.NOT_FOUND
        }
        switch action {
        case is Actions.Cancel:
            if let ticket = item.record.ticket, item.task == nil {
                try RecorderTransport.shared.cancelQueued(ticket: ticket)
            }
            if item.record.state == "recording" { detach() }
            item.cancel()
            defer { retry.changed(Array(recordings.values)) }
            try RecorderSpool.destroy(item.spool.directory)
            recordings[id] = nil
            return ["ok": true]
        case is Actions.Resume:
            guard item.record.state == "paused", !item.record.terminal else { throw RecorderFault.INVALID_STATE }
            try permission()
            try item.flush()
            try capture(item)
            item.record.state = "recording"
            item.record.reason = ""
            do { try item.spool.save(item.record) } catch {
                detach()
                item.record.state = "paused"
                item.record.reason = "storage_error"
                throw error
            }
        case is Actions.Pause, is Actions.Stop:
            let stop = action is Actions.Stop
            if item.record.state == (stop ? "stopped" : "paused") { break }
            guard item.record.state == "recording" || (stop && item.record.state == "paused") else {
                throw RecorderFault.INVALID_STATE
            }
            try pause(item, reason: stop ? "" : "user", stop: stop)
        case is Actions.Retry:
            if item.record.state == "stopped", item.record.total == item.record.uploaded { throw RecorderFault.INVALID_STATE }
            guard args["url"] as? String == item.record.url else { throw RecorderFault.INVALID_ARGUMENT }
            try item.renew(headers: headers(args))
        default: break
        }
        drain()
        if !(action is Actions.Status) { item.notify() }
        return item.snapshot
    }

    private func headers(_ args: [String: Any]) throws -> [String: String] {
        if let empty = args["headers"] as? [Any], empty.isEmpty { return [:] }
        guard let map = (args["headers"] ?? [:]) as? [String: String] else { throw RecorderFault.INVALID_ARGUMENT }
        return map
    }

    private func permission() throws {
        switch AVAudioApplication.shared.recordPermission {
        case .granted: return
        case .undetermined:
            DispatchQueue.main.async { AVAudioApplication.requestRecordPermission { _ in } }
            throw RecorderFault.PERMISSION_PENDING
        default: throw RecorderFault.PERMISSION_DENIED
        }
    }

    private func pause(_ item: RecorderTransfer, reason: String, stop: Bool = false) throws {
        detach()
        item.level = 0
        item.record.state = stop ? "stopped" : "paused"
        item.record.reason = reason
        do {
            try item.flush()
            if stop && item.record.total == item.record.uploaded { item.record.headers = [:] }
            try item.spool.save(item.record)
            retry.changed(Array(recordings.values))
        } catch {
            fail(item, error)
            throw error is RecorderAAC.EncodingFailure ? RecorderFault.CAPTURE_ERROR : .STORAGE_ERROR
        }
    }

    private func fail(_ item: RecorderTransfer, _ error: Error) {
        detach()
        item.level = 0
        item.record.state = "paused"
        item.record.reason = error is RecorderAAC.EncodingFailure ? "capture_error" : "storage_error"
        try? item.spool.save(item.record)
        item.notify()
    }

    private func detach() {
        guard let engine else { return }
        self.engine = nil
        observers.forEach { NotificationCenter.default.removeObserver($0) }
        observers.removeAll()
        watchdog?.cancel()
        watchdog = nil
        engine.stop()
        engine.inputNode.removeTap(onBus: 0)
        try? AVAudioSession.sharedInstance().setActive(false, options: .notifyOthersOnDeactivation)
    }

    private func capture(_ item: RecorderTransfer) throws {
        let session = AVAudioSession.sharedInstance()
        do {
            #if compiler(>=6.2)
            try session.setCategory(.record, mode: .default, options: [.allowBluetoothHFP])
            #else
            try session.setCategory(.record, mode: .default, options: [.allowBluetooth])
            #endif
            try session.setActive(true)
            let source = AVAudioEngine()
            let input = source.inputNode
            let format = input.outputFormat(forBus: 0)
            guard session.isInputAvailable, format.sampleRate > 0, format.channelCount > 0,
                  format.commonFormat == .pcmFormatFloat32, !format.isInterleaved else { throw RecorderFault.CAPTURE_ERROR }
            item.rate = format.sampleRate
            input.installTap(onBus: 0, bufferSize: 1024, format: nil) { [weak source, weak item] buffer, _ in
                guard let channel = buffer.floatChannelData?[0], buffer.frameLength > 0 else { return }
                let frames = Array(UnsafeBufferPointer(start: channel, count: Int(buffer.frameLength)))
                Self.queue.async { [weak source, weak item] in
                    guard let source, self.engine === source, let item else { return }
                    self.lastInput = .now()
                    do { try item.append(frames) } catch { self.fail(item, error); return }
                    if self.lastInput >= self.lastEvent + .milliseconds(250) {
                        self.lastEvent = self.lastInput
                        item.notify()
                    }
                }
            }
            engine = source
            observe(source, item)
            try source.start()
        } catch {
            if engine != nil { detach() } else { try? session.setActive(false, options: .notifyOthersOnDeactivation) }
            throw RecorderFault.CAPTURE_ERROR
        }
    }

    private func observe(_ source: AVAudioEngine, _ item: RecorderTransfer) {
        @Sendable func interrupt(_ reason: String) {
            guard engine === source else { return }
            try? pause(item, reason: reason)
            item.notify()
        }
        let names = [AVAudioSession.interruptionNotification, AVAudioSession.routeChangeNotification,
                     AVAudioSession.mediaServicesWereLostNotification, AVAudioSession.mediaServicesWereResetNotification,
                     Notification.Name.AVAudioEngineConfigurationChange]
        for name in names {
            let object = name == .AVAudioEngineConfigurationChange ? source : nil
            observers.append(NotificationCenter.default.addObserver(forName: name, object: object, queue: nil) { note in
                let reason: String
                switch name {
                case AVAudioSession.interruptionNotification:
                    if note.userInfo?[AVAudioSessionInterruptionTypeKey] as? UInt == AVAudioSession.InterruptionType.ended.rawValue { return }
                    reason = "interruption"
                case AVAudioSession.routeChangeNotification:
                    // Our own category activation can be delivered after the tap starts.
                    if note.userInfo?[AVAudioSessionRouteChangeReasonKey] as? UInt == AVAudioSession.RouteChangeReason.categoryChange.rawValue,
                       AVAudioSession.sharedInstance().category == .record { return }
                    reason = "route_changed"
                default: reason = "mic_lost"
                }
                Self.queue.async { interrupt(reason) }
            })
        }
        lastInput = .now()
        let timer = DispatchSource.makeTimerSource(queue: Self.queue)
        timer.schedule(deadline: .now() + 1, repeating: 1)
        timer.setEventHandler {
            if !source.isRunning || DispatchTime.now() > self.lastInput + 3 { interrupt("mic_lost") }
        }
        watchdog = timer
        timer.resume()
    }
}
