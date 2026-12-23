import CryptoKit
import Foundation
import Security

enum RecorderFault: String, Error {
    case PERMISSION_PENDING, PERMISSION_DENIED, INVALID_ARGUMENT, NOT_FOUND, INVALID_STATE, BUSY, STORAGE_ERROR, CAPTURE_ERROR
}

struct RecorderRecord: Codable {
    let id: String
    let url: String
    var headers: [String: String]
    let timesliceMs: Int
    var state = "recording"
    var reason = ""
    var elapsedMs = 0
    var total = 0
    var uploaded = 0
    var attempts = 0
    var retryAt: Date?
    var pendingDuration: Int?
    var ticket: String?
    var needsCredentials = false
    var uploadStatus: Int?
    var terminal: Bool { uploadStatus != nil && !needsCredentials }

    mutating func recover() {
        if terminal {
            state = "stopped"
        } else if state == "recording" {
            state = "paused"
            reason = "process_restart"
        }
    }

    mutating func complete(status: Int) {
        ticket = nil
        needsCredentials = status == 401 || status == 403
        uploadStatus = nil
        if status == 201 || status == 204 {
            uploaded += 1
            attempts = 0
            retryAt = nil
        } else {
            attempts += 1
            let transient = status == 0 || status == 429 || (500...599).contains(status)
            if !transient {
                uploadStatus = status
                headers = [:]
            }
            retryAt = transient ? Date().addingTimeInterval(min(300, Double(1 << min(attempts, 9)))) : nil
        }
    }

    func request() throws -> URLRequest {
        guard url.hasSuffix("/{n}"), !url.dropLast(3).contains("{"),
              let target = URL(string: String(url.dropLast(3)) + String(uploaded), encodingInvalidCharacters: false),
              target.scheme?.lowercased() == "https", target.host?.isEmpty == false,
              target.user == nil, target.password == nil, target.query == nil, target.fragment == nil else {
            throw RecorderFault.INVALID_ARGUMENT
        }
        var request = URLRequest(url: target)
        request.httpMethod = "PUT"
        request.httpShouldHandleCookies = false
        var reserved: Set<String> = ["cookie", "cookie2", "host", "content-length", "content-type", "transfer-encoding",
                                     "connection", "proxy-authorization", "upgrade", "expect", "trailer", "te"]
        for (name, value) in headers {
            guard name.range(of: #"\A[A-Za-z0-9!#$%&'*+.^_`|~-]+\z"#, options: .regularExpression) != nil,
                  reserved.insert(name.lowercased()).inserted,
                  value.rangeOfCharacter(from: .controlCharacters) == nil else { throw RecorderFault.INVALID_ARGUMENT }
            request.setValue(value, forHTTPHeaderField: name)
        }
        request.setValue("audio/aac", forHTTPHeaderField: "Content-Type")
        return request
    }
}

struct RecorderSpool {
    let directory: URL
    private let key: SymmetricKey
    private static let service = (Bundle.main.bundleIdentifier ?? "app") + ".firstlight.chunked-recorder"

    static func root() throws -> URL {
        var root = URL.applicationSupportDirectory.appending(path: "FirstlightRecorder", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true,
            attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
        var values = URLResourceValues()
        values.isExcludedFromBackup = true
        try root.setResourceValues(values)
        return root
    }

    private static func query(_ directory: URL) -> [String: Any] {
        [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service,
         kSecAttrAccount as String: directory.lastPathComponent]
    }

    init(directory: URL, create: Bool) throws {
        self.directory = directory
        var attributes = Self.query(directory)
        if create {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                attributes: [.protectionKey: FileProtectionType.completeUntilFirstUserAuthentication])
            key = SymmetricKey(size: .bits256)
            attributes[kSecValueData as String] = key.withUnsafeBytes { Data($0) }
            attributes[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
            guard SecItemAdd(attributes as CFDictionary, nil) == errSecSuccess else { throw RecorderFault.STORAGE_ERROR }
        } else {
            attributes[kSecReturnData as String] = true
            var result: CFTypeRef?
            guard SecItemCopyMatching(attributes as CFDictionary, &result) == errSecSuccess,
                  let data = result as? Data else { throw RecorderFault.STORAGE_ERROR }
            key = SymmetricKey(data: data)
        }
    }

    static func destroy(_ directory: URL) throws {
        let trash = directory.appendingPathExtension("deleting")
        if FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.moveItem(at: directory, to: trash)
        }
        let status = SecItemDelete(query(directory) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw RecorderFault.STORAGE_ERROR }
        try FileManager.default.removeItem(at: trash)
    }

    static var wipeMarker: URL { URL.applicationSupportDirectory.appending(path: "FirstlightRecorder.wiping") }

    static func wipe() throws {
        // Erase every key in one operation, including orphaned keys after reinstall.
        let all = [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: service] as [String: Any]
        let status = SecItemDelete(all as CFDictionary)
        try FileManager.default.removeItem(at: root())
        guard status == errSecSuccess || status == errSecItemNotFound else { throw RecorderFault.STORAGE_ERROR }
    }

    func chunk(_ index: Int) -> URL {
        directory.appending(path: "\(index).aac")
    }

    // Journal duration first so the file itself is exactly the server's ADTS body.
    func append(_ bytes: Data, duration: Int, to record: inout RecorderRecord) throws {
        var staged = record
        staged.pendingDuration = duration
        try save(staged)
        try bytes.write(to: chunk(record.total), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        record.elapsedMs += duration
        record.total += 1
    }

    func save(_ record: RecorderRecord) throws {
        let sealed = try AES.GCM.seal(JSONEncoder().encode(record), using: key, authenticating: Data("record".utf8))
        try sealed.combined!.write(to: directory.appending(path: "record"), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
    }

    func restore() throws -> RecorderRecord {
        let box = try AES.GCM.SealedBox(combined: Data(contentsOf: directory.appending(path: "record")))
        let bytes = try AES.GCM.open(box, using: key, authenticating: Data("record".utf8))
        var record = try JSONDecoder().decode(RecorderRecord.self, from: bytes)
        record.recover()
        let files = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        if let duration = record.pendingDuration, files.contains(where: { $0.lastPathComponent == chunk(record.total).lastPathComponent }) {
            record.elapsedMs += duration
            record.total += 1
        }
        record.pendingDuration = nil
        for file in files where file.pathExtension == "aac" {
            if let index = Int(file.deletingPathExtension().lastPathComponent),
               index < record.uploaded || (record.uploadStatus == 409 && index == record.uploaded) {
                try FileManager.default.removeItem(at: file)
            }
        }
        try save(record)
        return record
    }
}
