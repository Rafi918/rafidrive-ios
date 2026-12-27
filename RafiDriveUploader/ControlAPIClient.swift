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
        case http(Int, String)
        case transport(String)

        var errorDescription: String? {
            switch self {
            case .notConfigured:
                return "افتح إعدادات التحكم وأدخل الرابط والتوكن أولاً"
            case .badURL:
                return "رابط التحكم غير صالح"
            case .http(let code, let body):
                return body.isEmpty ? "رد الخادم \(code)" : body
            case .transport(let message):
                return message
            }
        }
    }

    struct Response: Decodable {
        let status: String?
        let message: String?
        let confirmation: ConfirmationPayload?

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

    init(session: URLSession = .shared) {
        self.session = session
    }

    func warmup(sessionID: String, source: String) async throws -> Response {
        try await post(path: "control/warmup",
                       body: ["session_id": sessionID, "source": source],
                       timeout: 20)
    }

    func command(sessionID: String, source: String,
                 text: String) async throws -> Response {
        try await post(path: "control/command",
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
              let token = ControlKeychain.token else {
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
            if !(200..<300).contains(code) {
                let text = String(data: data, encoding: .utf8) ?? ""
                throw APIError.http(code, String(text.prefix(200)))
            }
            if data.isEmpty { return Response(status: "ok", message: nil,
                                              confirmation: nil) }
            return try JSONDecoder().decode(Response.self, from: data)
        } catch let error as APIError {
            throw error
        } catch {
            throw APIError.transport(error.localizedDescription)
        }
    }
}
