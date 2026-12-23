protocol BridgeFunction {
    func execute(parameters: [String: Any]) throws -> [String: Any]
}

enum BridgeResponse {
    static func success(data: [String: Any]) -> [String: Any] { data }
    static func error(code: String, message: String) -> [String: Any] { ["code": code, "message": message] }
}

final class LaravelBridge {
    static let shared = LaravelBridge()
    var send: ((String, [String: Any?]) -> Void)?
}
