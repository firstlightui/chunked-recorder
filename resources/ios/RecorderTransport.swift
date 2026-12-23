import Foundation
import UIKit

// All mutable state, including callbacks from URLSession, is serialized on the
// recorder queue. Only opaque attempt IDs go into taskDescription.
final class RecorderTransport: NSObject, URLSessionTaskDelegate, @unchecked Sendable {
    static let identifier = "dev.firstlightui.chunked-recorder.transfers"
    static let shared = RecorderTransport(configuration: .background(withIdentifier: identifier))
    private let configuration: URLSessionConfiguration
    private(set) lazy var session = URLSession(configuration: configuration, delegate: self, delegateQueue: nil)
    private var pending: [String: RecorderTransfer] = [:]
    private var completions: [() -> Void] = []

    init(configuration: URLSessionConfiguration) {
        configuration.urlCache = nil
        configuration.httpCookieStorage = nil
        configuration.httpShouldSetCookies = false
        configuration.urlCredentialStorage = nil
        configuration.timeoutIntervalForResource = 3600
        if configuration.identifier != nil {
            configuration.sessionSendsLaunchEvents = true
            configuration.isDiscretionary = false
        }
        self.configuration = configuration
        super.init()
    }

    func enqueue(_ item: RecorderTransfer, ticket: String, request: URLRequest, file: URL) {
        let task = session.uploadTask(with: request, fromFile: file)
        task.taskDescription = ticket
        // A process-local timer would stop running as soon as iOS suspends us.
        if let retryAt = item.record.retryAt { task.earliestBeginDate = retryAt }
        pending[ticket] = item
        item.task = task
        task.resume()
    }

    func forget(_ ticket: String) {
        pending[ticket] = nil
    }

    // A cold launch can receive Cancel or Wipe before reconnect has attached
    // the daemon's tasks. The session callback runs outside the recorder queue.
    func cancelQueued(ticket: String? = nil) throws {
        let done = DispatchSemaphore(value: 0)
        session.getAllTasks { tasks in
            for task in tasks where ticket == nil || task.taskDescription == ticket {
                task.cancel()
            }
            done.signal()
        }
        guard done.wait(timeout: .now() + 3) == .success else { throw RecorderFault.STORAGE_ERROR }
    }

    // Register durable tickets before recreating the session: iOS may deliver
    // completed tasks before getAllTasks returns. Never adopt a replaced token.
    func reconnect(_ items: [RecorderTransfer]) {
        var restored: Set<String> = []
        for item in items {
            if let ticket = item.record.ticket {
                pending[ticket] = item
                restored.insert(ticket)
            }
        }
        session.getAllTasks { [restored] tasks in
            ChunkedRecorder.queue.async { self.reconcile(tasks, restored: restored) }
        }
    }

    func reconcile(_ tasks: [URLSessionTask], restored: Set<String>) {
        var missing = restored
        for task in tasks {
            guard let ticket = task.taskDescription, let item = pending[ticket],
                  item.record.ticket == ticket, !item.cancelled else {
                task.cancel()
                continue
            }
            missing.remove(ticket)
            item.task = task
            if task.state == .suspended { task.resume() }
        }
        for ticket in missing {
            guard let item = pending.removeValue(forKey: ticket), item.record.ticket == ticket else { continue }
            // Interrupted before resume, or force-quit. Replay the same PUT index.
            item.record.ticket = nil
            item.pump()
            item.onTransferChange?()
        }
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        guard let ticket = task.taskDescription else { return }
        let response = task.response as? HTTPURLResponse
        let code = response?.statusCode ?? 0
        let status = error == nil || code == 401 || code == 403 ? code : 0
        ChunkedRecorder.queue.async {
            guard let item = self.pending.removeValue(forKey: ticket), !item.cancelled,
                  item.record.ticket == ticket else { return }
            // A mismatch cannot undo disclosure. Never count it as an acknowledgement.
            let expected = try? item.record.request().url
            let changed = response != nil && (response?.url != expected || response?.value(forHTTPHeaderField: "Location") != nil)
            item.finish(changed ? 302 : status)
        }
    }

    // iOS skips this callback for background sessions. Every upstream hop MUST
    // return a direct response (including 401/403), never a redirect.
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse, newRequest request: URLRequest,
                    completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }

    func handleEvents(_ completion: @escaping () -> Void) {
        completions.append(completion)
        _ = session
    }

    func urlSessionDidFinishEvents(forBackgroundURLSession session: URLSession) {
        ChunkedRecorder.queue.async {
            let handlers = self.completions
            self.completions.removeAll()
            DispatchQueue.main.async { handlers.forEach { $0() } }
        }
    }
}

extension AppDelegate {
    func application(_ application: UIApplication, handleEventsForBackgroundURLSession identifier: String,
                     completionHandler: @escaping () -> Void) {
        if !ChunkedRecorder.handleBackgroundEvents(identifier, completionHandler: completionHandler) {
            completionHandler()
        }
    }
}
