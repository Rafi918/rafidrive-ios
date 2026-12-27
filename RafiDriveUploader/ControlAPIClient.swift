import Foundation

/// Talks to the Kali/relay control endpoint.
///
/// Contract (server side is lane 1/2 work; this client is tolerant of
/// extra fields and missing optionals):
///   POST {base}/control/warmup   {session_id, source}
///   POST {base}/control/command  {session_id, source, text, explicit}
///   POST {base}/control/confirm  {session_id, confirmation_id, approved}
///   Authorization: Bearer <scoped token from Keychain>
/// Response JSON: {status, message?, confirmation?{id,kind,recipient,text}}
/// `explicit: true` tells the server the command is Rafi's own words,
/// so named send/post/delete actions run without a confirmation gate.
struct ControlAPIClient {
    enum APIError: LocalizedError {
        case notConfigured
        case badURL
        case commandTooLong
        case http(Int, String)
        case transport(String)

        var errorDescription: String? {
            switch self {
            case .notConfigured:
                return "افتح إعدادات التحكم وأدخل الرابط والتوكن أولاً"
            case .badURL:
                return "رابط التحكم غير صالح"
            case .commandTooLong:
                return "الأمر طويل جداً"
            case .http(let code, let body):
                return body.isEmpty ? "رد الخادم \(code)" : body
            case .transport(let message):
                return message
            }
        }
    }

    struct Response: Decodable {
        let ok: Bool?
        let error: String?
        let status: String?
        let message: String?
        let result: ResultPayload?
        let confirmation: ConfirmationPayload?

        struct ResultPayload: Decodable {
            let ok: Bool?
            let status: String?
            let answer: String?
            let error: String?
            let message: String?
        }

        /// Server said the command itself failed (scoped API shape
        /// {ok,result:{ok,status}}): never report that as success.
        var failureLine: String? {
            if ok == false { return error ?? "تعذّر التنفيذ" }
            if result?.ok == false {
                return result?.message ?? result?.error ?? "تعذّر التنفيذ"
            }
            return nil
        }

        var displayLine: String {
            message ?? result?.message ?? result?.answer ?? "تم"
        }

        struct ConfirmationPayload: Decodable {
            let id: String
            let kind: String?
            let recipient: String?
            let text: String?
        }

        var controlConfirmation: ControlConfirmation? {
            guard let confirmation else { return nil }
            return ControlConfirmation(
                id: confirmation.id,
                kind: ControlActionKind(
                    rawValue: confirmation.kind ?? "other") ?? .other,
                recipient: confirmation.recipient ?? "",
                text: confirmation.text ?? "")
        }
    }

    private let session: URLSession

    init(session: URLSession = ControlAPIClient.makeSession()) {
        self.session = session
    }

    /// Ephemeral (no cookies/cache on disk) and redirects refused:
    /// the Authorization header must never follow a 307 to another
    /// host chosen by a compromised/misconfigured endpoint.
    private static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.httpCookieStorage = nil
        config.urlCache = nil
        config.requestCachePolicy = .reloadIgnoringLocalCacheData
        return URLSession(configuration: config,
                          delegate: NoRedirectDelegate(),
                          delegateQueue: nil)
    }

    private final class NoRedirectDelegate: NSObject,
        URLSessionTaskDelegate {
        func urlSession(_ session: URLSession, task: URLSessionTask,
                        willPerformHTTPRedirection response: HTTPURLResponse,
                        newRequest request: URLRequest,
                        completionHandler: @escaping (URLRequest?) -> Void) {
            completionHandler(nil)
        }
    }

    /// One-time 6-digit pairing code -> scoped token. The token
    /// itself never travels through chat; Rafi types only the code.
    static func pair(base: String, code: String) async throws -> String {
        let trimmed = base.hasSuffix("/") ? String(base.dropLast()) : base
        guard let url = URL(string: "\(trimmed)/control/pair") else {
            throw APIError.badURL
        }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/json",
                         forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(
            withJSONObject: ["code": code])
        let client = ControlAPIClient()
        let (data, response) = try await client.session.data(for: request)
        let status = (response as? HTTPURLResponse)?.statusCode ?? 0
        struct PairBody: Decodable { let ok: Bool?; let token: String?
                                     let error: String? }
        let body = try? JSONDecoder().decode(PairBody.self, from: data)
        guard status == 200, let token = body?.token,
              ControlEndpointValidator.isValidToken(token) else {
            throw APIError.http(status, body?.error ?? "رمز الاقتران غير صالح")
        }
        return token
    }

    func warmup(sessionID: String, source: String) async throws -> Response {
        try await post(path: "control/warmup",
                       body: ["session_id": sessionID, "source": source],
                       timeout: 20)
    }

    func command(sessionID: String, source: String,
                 text: String) async throws -> Response {
        guard text.count <= 2000 else { throw APIError.commandTooLong }
        return try await post(path: "control/command",
                       body: ["session_id": sessionID, "source": source,
                              "text": text, "explicit": true],
                       timeout: 120)
    }

    func confirm(sessionID: String, confirmationID: String,
                 approved: Bool) async throws -> Response {
        try await post(path: "control/confirm",
                       body: ["session_id": sessionID,
                              "confirmation_id": confirmationID,
                              "approved": approved],
                       timeout: 60)
    }

    // MARK: - Transport

    private func post(path: String, body: [String: Any],
                      timeout: TimeInterval) async throws -> Response {
        guard ControlKeychain.isConfigured,
              let base = ControlKeychain.baseURL,
              ControlEndpointValidator.isValidBaseURL(base),
              let token = ControlKeychain.token,
              ControlEndpointValidator.isValidToken(token) else {
            throw APIError.notConfigured
        }
        let trimmed = base.hasSuffix("/") ? String(base.dropLast()) : base
        guard let url = URL(string: "\(trimmed)/\(path)") else {
            throw APIError.badURL
        }
        var request = URLRequest(url: url, timeoutInterval: timeout)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        do {
            let (data, response) = try await session.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            guard data.count <= 262_144 else {
                throw APIError.transport("رد الخادم كبير جداً")
            }
            if !(200..<300).contains(code) {
                // Only the server's structured error field is shown;
                // raw bodies are never echoed into the UI.
                struct ErrorBody: Decodable { let error: String? }
                let parsed = try? JSONDecoder().decode(
                    ErrorBody.self, from: data)
                throw APIError.http(code, parsed?.error ?? "")
            }
            if data.isEmpty {
                return Response(ok: true, error: nil, status: "ok",
                                message: nil, result: nil,
                                confirmation: nil)
            }
            let decoded = try JSONDecoder().decode(Response.self, from: data)
            if let failure = decoded.failureLine {
                throw APIError.http(code, failure)
            }
            return decoded
        } catch let error as APIError {
            throw error
        } catch {
            throw APIError.transport("تعذّر الاتصال بخادم التحكم")
        }
    }
}
