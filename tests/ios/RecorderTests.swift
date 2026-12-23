import AVFoundation
import BackgroundTasks
import XCTest
@testable import RecorderHost

final class RecorderTests: XCTestCase {
    private let url = "https://example.invalid/chunks/{n}"

    private func frameCount(_ bytes: Data) throws -> Int {
        var offset = 0, count = 0
        while offset < bytes.count {
            guard offset + 7 <= bytes.count else { throw RecorderFault.CAPTURE_ERROR }
            let header = Array(bytes[offset..<(offset + 7)])
            XCTAssertEqual(header[0], 255)
            XCTAssertEqual(header[1] & 0xf6, 0xf0)
            XCTAssertEqual(header[2] >> 6, 1) // AAC-LC
            XCTAssertEqual((header[2] >> 2) & 15, 4) // 44.1 kHz
            let length = Int(header[3] & 3) * 2048 + Int(header[4]) * 8 + Int(header[5] >> 5)
            guard length >= 7 else { throw RecorderFault.CAPTURE_ERROR }
            offset += length
            count += 1
        }
        XCTAssertEqual(offset, bytes.count)
        return count
    }

    func testPlayable() throws {
        for rate in [48000, 44100, 16000] {
            let samples = (0..<rate).map { sin(Float($0) * 0.1) * 0.5 }
            let bytes = try RecorderAAC(rate: Double(rate)).encode(samples, final: true)
            XCTAssertEqual(bytes.first, 0xff)
            let player = try AVAudioPlayer(data: bytes)
            let frames = try frameCount(bytes)
            XCTAssertEqual(Double(frames * 1024) / 44100, 1, accuracy: 0.08)
            XCTAssertEqual(player.numberOfChannels, 1)
            XCTAssertEqual(player.format.streamDescription.pointee.mFormatID, kAudioFormatMPEG4AAC)
            let joined = try AVAudioPlayer(data: bytes + bytes)
            XCTAssertEqual(joined.numberOfChannels, 1)
            XCTAssertEqual(try frameCount(bytes + bytes), 2 * frames)
        }
    }

    func testContinuousSlicesOnlyPrimeOnce() throws {
        for rate in [16000, 44100, 48000] {
            let tone = (0..<rate).map { sin(Float($0) * 2 * .pi * 440 / Float(rate)) * 0.4 }
            let encoder = try RecorderAAC(rate: Double(rate))
            var total = 0
            for index in 0..<12 {
                let chunk = try encoder.encode(tone, final: index == 11)
                XCTAssertEqual(try AVAudioPlayer(data: chunk).numberOfChannels, 1)
                total += try frameCount(chunk)
            }
            XCTAssertEqual(Double(total * 1024) / 44100, 12, accuracy: 0.08)
        }
    }

    func testInterruptedDeletionAndWipe() throws {
        typealias Actions = ChunkedRecorderFunctions
        _ = try Actions.Wipe().execute(parameters: [:])
        let root = try RecorderSpool.root()
        let removed = root.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let healthy = root.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let record = RecorderRecord(id: "healthy", url: url, headers: [:], timesliceMs: 5000)
        try RecorderSpool(directory: healthy, create: true).save(record)
        _ = try RecorderSpool(directory: removed, create: true)
        let trash = root.appending(path: removed.lastPathComponent + ".deleting", directoryHint: .isDirectory)
        try FileManager.default.moveItem(at: removed, to: trash)
        let args = ["id": record.id]
        XCTAssertEqual(try Actions.Status().execute(parameters: args)["state"] as? String, "paused")
        XCTAssertFalse(FileManager.default.fileExists(atPath: trash.path))
        let collision = healthy.appendingPathExtension("deleting")
        try FileManager.default.createDirectory(at: collision, withIntermediateDirectories: false)
        let missing = ["id": "removed"]
        XCTAssertEqual(try Actions.Cancel().execute(parameters: missing)["code"] as? String, "STORAGE_ERROR")
        XCTAssertEqual(try Actions.Status().execute(parameters: args)["state"] as? String, "paused")
        try FileManager.default.removeItem(at: collision)
        try FileManager.default.createDirectory(at: trash, withIntermediateDirectories: false)
        XCTAssertEqual(try Actions.Cancel().execute(parameters: missing)["ok"] as? Bool, true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: trash.path))
        try Data().write(to: RecorderSpool.wipeMarker)
        XCTAssertEqual(try Actions.Status().execute(parameters: args)["code"] as? String, "NOT_FOUND")
        XCTAssertFalse(FileManager.default.fileExists(atPath: healthy.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: RecorderSpool.wipeMarker.path))
    }

    func testCancelBeforeReconnect() throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [StalledRequest.self]
        let transport = RecorderTransport(configuration: config)
        defer { transport.session.invalidateAndCancel() }
        let endpoint = URL(string: "https://example.invalid/0")!
        let one = expectation(description: "selected task cancelled")
        let two = expectation(description: "remaining task cancelled")
        let first = transport.session.dataTask(with: endpoint) { _, _, error in
            XCTAssertEqual((error as? URLError)?.code, .cancelled)
            one.fulfill()
        }
        let other = transport.session.dataTask(with: endpoint) { _, _, error in
            XCTAssertEqual((error as? URLError)?.code, .cancelled)
            two.fulfill()
        }
        first.taskDescription = "one"
        other.taskDescription = "two"
        first.resume()
        other.resume()
        try transport.cancelQueued(ticket: "one")
        wait(for: [one], timeout: 2)
        XCTAssertEqual(other.state, .running)
        try transport.cancelQueued()
        wait(for: [two], timeout: 2)
    }

    func testProtectedSlicesRecoveryAndWipe() throws {
        _ = try ChunkedRecorderFunctions.Wipe().execute(parameters: [:])
        let directory = try RecorderSpool.root().appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let spool = try RecorderSpool(directory: directory, create: true)
        defer { try? RecorderSpool.destroy(directory) }
        var record = RecorderRecord(id: "test_1", url: url, headers: ["Authorization": "secret-token"], timesliceMs: 5000)
        record.attempts = 1 // Block transport until explicit retry.
        let item = RecorderTransfer(record, spool: spool)
        item.rate = 48000
        try item.append(Array(repeating: 0.25, count: 252000))
        XCTAssertEqual(item.snapshot["elapsedMs"] as? Int, 5250)
        XCTAssertEqual(item.level, 0.25, accuracy: 0.001)
        XCTAssertEqual(item.record.total, 1)
        try item.flush()
        XCTAssertEqual(item.record.total, 2)
        let first = try Data(contentsOf: spool.chunk(0))
        let second = try Data(contentsOf: spool.chunk(1))
        XCTAssertEqual(Double(try frameCount(first) * 1024) / 44100, 5, accuracy: 0.08)
        XCTAssertEqual(Double(try frameCount(second) * 1024) / 44100, 0.25, accuracy: 0.08)
        XCTAssertTrue(try RecorderSpool.root().resourceValues(forKeys: [.isExcludedFromBackupKey]).isExcludedFromBackup == true)
        #if !targetEnvironment(simulator)
        let attributes = try FileManager.default.attributesOfItem(atPath: spool.chunk(0).path)
        XCTAssertEqual(attributes[.protectionKey] as? FileProtectionType, .completeUntilFirstUserAuthentication)
        #endif
        XCTAssertNil(try Data(contentsOf: directory.appending(path: "record")).range(of: Data("secret-token".utf8)))
        let restored = try RecorderSpool(directory: directory, create: false).restore()
        XCTAssertEqual(restored.reason, "process_restart")
        XCTAssertEqual(restored.state, "paused")
        XCTAssertEqual(restored.elapsedMs, 5250)
        typealias Actions = ChunkedRecorderFunctions
        let args = ["id": record.id]
        XCTAssertEqual(try Actions.Status().execute(parameters: args)["total"] as? Int, 2)
        XCTAssertEqual(try Actions.Start().execute(parameters: ["id": "other", "url": url])["code"] as? String, "BUSY")
        XCTAssertEqual(try Actions.Retry().execute(parameters: ["id": record.id, "url": "https://other.invalid/{n}"])["code"] as? String, "INVALID_ARGUMENT")
        let stopped = try Actions.Stop().execute(parameters: args)
        XCTAssertEqual(stopped["state"] as? String, "stopped")
        XCTAssertEqual(stopped["total"] as? Int, 2)
        XCTAssertEqual(try Actions.Stop().execute(parameters: args)["total"] as? Int, 2)
        XCTAssertEqual(try spool.restore().total, 2)
        XCTAssertEqual(try Actions.Cancel().execute(parameters: args)["ok"] as? Bool, true)
        XCTAssertEqual(try Actions.Cancel().execute(parameters: args)["ok"] as? Bool, true)
        XCTAssertEqual(try Actions.Status().execute(parameters: args)["code"] as? String, "NOT_FOUND")
        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        XCTAssertThrowsError(try RecorderSpool(directory: directory, create: false))
        let orphan = try RecorderSpool.root().appending(path: UUID().uuidString, directoryHint: .isDirectory)
        try RecorderSpool(directory: orphan, create: true).save(record)
        XCTAssertEqual(try Actions.Wipe().execute(parameters: [:])["ok"] as? Bool, true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: orphan.path))
        XCTAssertThrowsError(try RecorderSpool(directory: orphan, create: false))
    }

    func testOrderedPUTRetriesAndDeletesAfterAcknowledgement() throws {
        let directory = try RecorderSpool.root().appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let spool = try RecorderSpool(directory: directory, create: true)
        defer { try? RecorderSpool.destroy(directory) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [UploadStub.self]
        let transport = RecorderTransport(configuration: config)
        defer { transport.session.invalidateAndCancel() }
        var record = RecorderRecord(id: "upload", url: url, headers: ["Authorization": "stub"], timesliceMs: 1000)
        record.state = "stopped"
        let item = RecorderTransfer(record, spool: spool, transport: transport)
        let completed = expectation(description: "both acknowledged")
        LaravelBridge.shared.send = { name, payload in
            XCTAssertEqual(name, "FirstlightUI\\ChunkedRecorder\\Events\\RecordingUpdated")
            if payload["uploaded"] as? Int == 2 { completed.fulfill() }
        }
        defer { LaravelBridge.shared.send = nil }
        UploadStub.paths = []
        try ChunkedRecorder.queue.sync {
            item.rate = 16000
            try item.append(Array(repeating: 0.125, count: 32000))
            try item.flush()
        }
        wait(for: [completed], timeout: 8)
        XCTAssertEqual(UploadStub.paths, ["/chunks/0", "/chunks/0", "/chunks/1"])
        let saved = try spool.restore()
        XCTAssertEqual(saved.uploaded, 2)
        XCTAssertTrue(saved.headers.isEmpty)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path), ["record"])
    }

    func testProcessingExpirationDoesNotCancelDaemonWork() throws {
        XCTAssertEqual(Bundle.main.object(forInfoDictionaryKey: "BGTaskSchedulerPermittedIdentifiers") as? [String], [RecorderRetry.identifier])
        let directory = try RecorderSpool.root().appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let spool = try RecorderSpool(directory: directory, create: true)
        defer { try? RecorderSpool.destroy(directory) }
        var record = RecorderRecord(id: "queued", url: "https://example.invalid/background/{n}", headers: ["Authorization": "stub"], timesliceMs: 1000)
        record.total = 1
        XCTAssertFalse(record.canProcess)
        record.state = "paused"
        XCTAssertTrue(record.canProcess)
        record.state = "stopped"
        record.complete(status: 401)
        XCTAssertFalse(record.canProcess)
        XCTAssertTrue(record.needsCredentials)
        XCTAssertTrue(record.headers.isEmpty)
        XCTAssertEqual(RecorderTransfer(record, spool: spool).snapshot["failed"] as? Int, 1)
        record.headers = ["Authorization": "stub"]
        record.complete(status: 503)
        XCTAssertEqual(RecorderTransfer(record, spool: spool).snapshot["failed"] as? Int, 0)
        record.retryAt = .distantPast
        try spool.save(record)
        let bytes = try RecorderAAC(rate: 16000).encode(Array(repeating: 0.25, count: 16000), final: true)
        try bytes.write(to: spool.chunk(0))
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [UploadStub.self]
        let transport = RecorderTransport(configuration: config)
        defer { transport.session.invalidateAndCancel() }
        let item = RecorderTransfer(try spool.restore(), spool: spool, transport: transport)
        var requests: [BGProcessingTaskRequest?] = []
        let retry = RecorderRetry { requests.append($0) }
        item.onTransferChange = { [weak item] in retry.changed([item].compactMap { $0 }) }
        let done = expectation(description: "relaunched transfer completed")
        ChunkedRecorder.queue.sync {
            retry.changed([item])
            XCTAssertEqual(requests.first??.identifier, RecorderRetry.identifier)
            XCTAssertEqual(requests.first??.requiresNetworkConnectivity, true)
            XCTAssertEqual(requests.first??.requiresExternalPower, false)
            var results: [Bool] = []
            let token = UUID()
            retry.begin(token, load: { [item] }) { results.append($0) }
            XCTAssertTrue(item.uploading)
            retry.expire(token)
            retry.expire(token)
            XCTAssertEqual(results, [false])
            XCTAssertTrue(item.uploading)
            XCTAssertTrue(FileManager.default.fileExists(atPath: spool.chunk(0).path))
            retry.begin(UUID(), load: { [item] }) { success in
                XCTAssertTrue(success)
                done.fulfill()
            }
            retry.expire(token)
        }
        wait(for: [done], timeout: 5)
        ChunkedRecorder.queue.sync {
            XCTAssertEqual(item.record.uploaded, 1)
            XCTAssertFalse(item.uploading)
            XCTAssertNil(requests.last!)
        }
        XCTAssertEqual(try spool.restore().uploaded, 1)
    }

    func testProcessingDefersWhenLockedAndCancelsOnWipe() throws {
        let directory = try RecorderSpool.root().appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let spool = try RecorderSpool(directory: directory, create: true)
        defer { try? RecorderSpool.destroy(directory) }
        var record = RecorderRecord(id: "cancel", url: "https://example.invalid/background/{n}", headers: ["Authorization": "stub"], timesliceMs: 1000)
        record.total = 1
        record.state = "stopped"
        try spool.save(record)
        try Data([42]).write(to: spool.chunk(0))
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [UploadStub.self]
        let transport = RecorderTransport(configuration: config)
        defer { transport.session.invalidateAndCancel() }
        let item = RecorderTransfer(record, spool: spool, transport: transport)
        var requested = false
        let retry = RecorderRetry { requested = $0 != nil }
        ChunkedRecorder.queue.sync {
            var results: [Bool] = []
            retry.begin(UUID(), load: { throw RecorderFault.STORAGE_ERROR }) { results.append($0) }
            XCTAssertTrue(requested)
            XCTAssertEqual(results, [false])
            let token = UUID()
            retry.begin(token, load: { [item] }) { results.append($0) }
            XCTAssertTrue(item.uploading)
            item.cancel()
            retry.changed([])
            retry.expire(token)
            XCTAssertFalse(requested)
            XCTAssertFalse(item.uploading)
            XCTAssertEqual(results, [false, true])
        }
    }

    func testMissingDaemonTaskAndCredentialRenewal() throws {
        let directory = try RecorderSpool.root().appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let spool = try RecorderSpool(directory: directory, create: true)
        defer { try? RecorderSpool.destroy(directory) }
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [UploadStub.self]
        let transport = RecorderTransport(configuration: config)
        defer { transport.session.invalidateAndCancel() }
        var record = RecorderRecord(id: "expired", url: "https://example.invalid/renew/{n}",
                                    headers: ["Authorization": "expired"], timesliceMs: 1000)
        record.state = "stopped"
        record.ticket = UUID().uuidString
        let bytes = try RecorderAAC(rate: 16000).encode(Array(repeating: 0.25, count: 16000), final: true)
        try spool.append(bytes, duration: 1000, to: &record)
        // Simulate termination between writing the raw chunk and committing its index.
        let item = RecorderTransfer(try spool.restore(), spool: spool, transport: transport)
        XCTAssertEqual(item.record.elapsedMs, 1000)
        XCTAssertEqual(item.record.total, 1)
        let expired = expectation(description: "403 blocks uploads")
        let done = expectation(description: "fresh token accepted")
        item.onTransferChange = { [weak item] in
            if item?.record.needsCredentials == true { expired.fulfill() }
            if item?.record.uploaded == 1 { done.fulfill() }
        }
        ChunkedRecorder.queue.sync { transport.reconnect([item]) }
        wait(for: [expired], timeout: 5)
        try ChunkedRecorder.queue.sync {
            XCTAssertTrue(try spool.restore().needsCredentials)
            XCTAssertTrue(item.record.headers.isEmpty)
            XCTAssertEqual(try Data(contentsOf: spool.chunk(0)), bytes)
            item.pump()
            XCTAssertFalse(item.uploading)
            try item.renew(headers: ["Authorization": "stub"])
            XCTAssertEqual(item.snapshot["needsCredentials"] as? Bool, false)
            item.pump()
        }
        wait(for: [done], timeout: 5)
        XCTAssertEqual(try spool.restore().uploaded, 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: spool.chunk(0).path))
    }

    @MainActor func testBackgroundDelegateAndForegroundOnlyRedirectVeto() throws {
        let delegate = try XCTUnwrap(UIApplication.shared.delegate)
        XCTAssertTrue(delegate.responds(to: #selector(UIApplicationDelegate.application(_:handleEventsForBackgroundURLSession:completionHandler:))))
        XCTAssertFalse(ChunkedRecorder.handleBackgroundEvents("unrelated") { XCTFail() })
        let done = expectation(description: "background event completion on main thread")
        XCTAssertTrue(ChunkedRecorder.handleBackgroundEvents(RecorderTransport.identifier) {
            XCTAssertTrue(Thread.isMainThread)
            done.fulfill()
        })
        ChunkedRecorder.queue.sync {
            let transport = RecorderTransport.shared
            let session = transport.session
            XCTAssertEqual(session.configuration.identifier, RecorderTransport.identifier)
            XCTAssertTrue(session.configuration.sessionSendsLaunchEvents)
            XCTAssertFalse(session.configuration.httpShouldSetCookies)
            transport.urlSessionDidFinishEvents(forBackgroundURLSession: session)
        }
        wait(for: [done], timeout: 3)
        let original = URL(string: "https://example.invalid/chunks/0")!
        let response = HTTPURLResponse(url: original, statusCode: 307, httpVersion: nil, headerFields: nil)!
        let task = URLSession.shared.dataTask(with: original)
        defer { task.cancel() }
        RecorderTransport.shared.urlSession(.shared, task: task, willPerformHTTPRedirection: response,
            newRequest: URLRequest(url: URL(string: "https://other.invalid/")!)) { XCTAssertNil($0) }
    }

    func testBlockedHeadAndTailSurviveRestartWithoutRenumbering() throws {
        for code in [200, 202, 302, 401, 403, 404, 408, 409, 413, 422, 425] {
            let directory = try RecorderSpool.root().appending(path: UUID().uuidString, directoryHint: .isDirectory)
            let spool = try RecorderSpool(directory: directory, create: true)
            defer { try? RecorderSpool.destroy(directory) }
            var record = RecorderRecord(id: "s9", url: url, headers: ["Authorization": "stub"], timesliceMs: 1000)
            record.total = 1
            record.uploaded = 1
            record.ticket = UUID().uuidString
            let item = RecorderTransfer(record, spool: spool)
            item.rate = 16000
            try item.append(Array(repeating: 0.125, count: 20000))
            item.record.state = "stopped"
            try item.flush()
            try item.flush()
            XCTAssertEqual(item.record.total, 3)
            XCTAssertTrue(item.uploading)
            item.finish(code)
            XCTAssertEqual(item.snapshot["uploadStatus"] as? Int, code)
            XCTAssertEqual(item.snapshot["failed"] as? Int, 1)
            XCTAssertEqual(FileManager.default.fileExists(atPath: spool.chunk(1).path), code != 409)
            if code == 409 { try Data([1]).write(to: spool.chunk(1)) } // interrupted deletion
            let saved = try spool.restore()
            XCTAssertEqual(saved.total, 3)
            XCTAssertEqual(saved.uploaded, 1)
            XCTAssertEqual(saved.uploadStatus, code)
            XCTAssertEqual(saved.needsCredentials, code == 401 || code == 403)
            XCTAssertFalse(saved.canProcess)
            XCTAssertTrue(saved.headers.isEmpty)
            XCTAssertEqual(FileManager.default.fileExists(atPath: spool.chunk(1).path), code != 409)
            XCTAssertTrue(FileManager.default.fileExists(atPath: spool.chunk(2).path))
            if !saved.needsCredentials { XCTAssertThrowsError(try item.renew(headers: [:])) }
        }
    }

    func testRetryIdentityAndValidation() throws {
        var record = RecorderRecord(id: "r", url: url, headers: [:], timesliceMs: 1000)
        for status in [0, 429] + Array(500...599) {
            record.complete(status: status)
            XCTAssertNotNil(record.retryAt)
            XCTAssertNil(record.uploadStatus)
            XCTAssertEqual(record.uploaded, 0)
        }
        record.complete(status: 503)
        XCTAssertNotNil(record.retryAt)
        XCTAssertEqual(try record.request().url?.path, "/chunks/0")
        record.complete(status: 401)
        XCTAssertNil(record.retryAt)
        XCTAssertEqual(try record.request().url?.path, "/chunks/0")
        record.complete(status: 204)
        XCTAssertEqual(try record.request().url?.path, "/chunks/1")
        record.complete(status: 201)
        XCTAssertEqual(record.uploaded, 2)
        XCTAssertFalse(try record.request().httpShouldHandleCookies)
        XCTAssertEqual(try record.request().value(forHTTPHeaderField: "Content-Type"), "audio/aac")
        for bad in ["http://a/{n}", "https://a/?x=/{n}", "https://a/b", "https://user@a/{n}"] {
            XCTAssertThrowsError(try RecorderRecord(id: "r", url: bad, headers: [:], timesliceMs: 1000).request())
        }
        for bad in [["Cookie": "a"], ["Authorization": "a\r\nb"], ["Host": "a"]] {
            record.headers = bad
            XCTAssertThrowsError(try record.request())
        }
    }
}

private final class StalledRequest: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {}
}

private final class UploadStub: URLProtocol {
    static var paths: [String] = []
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
    override func stopLoading() {}
    override func startLoading() {
        XCTAssertEqual(request.httpMethod, "PUT")
        let auth = request.value(forHTTPHeaderField: "Authorization")
        var status = 204
        if request.url!.path == "/renew/0", auth == "expired" { status = 403 }
        else { XCTAssertEqual(auth, "stub") }
        if request.url!.path.hasPrefix("/chunks/") {
            Self.paths.append(request.url!.path)
            if Self.paths.count == 1 { status = 503 }
        }
        let response = HTTPURLResponse(url: request.url!, statusCode: status,
                                       httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocolDidFinishLoading(self)
    }
}
