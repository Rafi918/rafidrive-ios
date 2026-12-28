import Foundation

/// Talks to the Kali/relay control endpoint.
///
/// Contract (server side is lane 1/2 work; this client is tolerant of
/// extra fields and missing optionals):
///   POST {base}/control/warmup   {session_id, source}
///   POST {base}/control/command  {session_id, source, text, explicit, id}
///   POST {base}/control/confirm  {session_id, confirmation_id, approved, id}
///   Authorization: Bearer <scoped token from Keychain>
/// Response JSON: {ok, message?, deferred?, result?, confirmation?}
/// `explicit: true` tells the server the command is Rafi's own words,
/// so named send/post/delete actions run without a confirmation gate.
///
/// Retry policy (2026-12-27): every command/confirm carries ONE
/// idempotency key (`id`, the field the server reads, plus
/// `idempotency_key` for forward compatibility) that stays identical
/// across its retries. The server currently dedupes that key only in
/// its offline queue, NOT for already-executed commands, so this
/// client retries a command ONLY when it provably never reached
/// execution: connection never established (no route / DNS / refused
/// / TLS handshake) or HTTP 429 (rejected before dispatch). A timeout
/// or a drop after sending may mean the command already ran — that is
/// never retried; Rafi gets one plain Arabic line saying so. Warmup
/// is idempotent server-side (single-flight coalesce), so it retries
/// on any transient failure.
struct ControlAPIClient {
    enum APIError: LocalizedError {
        case notConfigured
        case badURL
        case commandTooLong
        case http(Int, String)
        case transport(String)
        case unknownOutcome

        var errorDescription: String? {
            switch self {
            case .notConfigured:
                return "افتح إعدادات التحكم وأدخل الرابط ورمز الاقتران أولاً"
            case .badURL:
                return "رابط التحكم غير صالح"
            case .commandTooLong:
                return "الأمر طويل جداً"
            case .http(let code, let body):
                // Never a raw status code or raw server string in
                // the UI: Arabic server line if there is one,
                // otherwise a plain Arabic mapping.
                if let line = ControlAPIClient.arabicLine(body) {
                    return line
                }
                switch code {
                case 401, 403:
                    return "الاقتران ما عاد صالح، اقترن من جديد من الإعدادات"
                case 404:
                    return "رابط التحكم ما يوصل للخدمة، تأكد من الرابط"
                case 408, 504:
                    return "طوّل الرد، يمكن الأمر تنفّذ — تأكد قبل ما تعيده"
                case 413:
                    return "الأمر طويل جداً"
                case 429:
                    return "طلبات هواي بسرعة، انتظر شوية وجرّب مرة ثانية"
                default:
                    return "تعذّر التنفيذ، جرّب مرة ثانية"
                }
            case .transport(let message):
                return message
            case .unknownOutcome:
                return "انقطع الاتصال ويا الخادم، يمكن الأمر تنفّذ — تأكد قبل ما تعيده"
            }
        }
    }

    struct Response: Decodable {
        let ok: Bool?
        let error: String?
        let status: String?
        let message: String?
        let deferred: Bool?
        let result: ResultPayload?
        let confirmation: ConfirmationPayload?
        let rich: ControlRichResponse

        struct ResultPayload: Decodable {
            let ok: Bool?
            let status: String?
            let answer: String?
            let error: String?
            let message: String?
        }

        /// Server said the command itself failed (scoped API shape
        /// {ok,result:{ok,status}}): never report that as success,
        /// and never echo a raw English/code string into the UI.
        var failureLine: String? {
            if ok == false {
                return ControlAPIClient.arabicLine(error)
                    ?? "تعذّر التنفيذ، جرّب مرة ثانية"
            }
            if result?.ok == false {
                return ControlAPIClient.arabicLine(result?.message)
                    ?? ControlAPIClient.arabicLine(result?.error)
                    ?? "تعذّر التنفيذ، جرّب مرة ثانية"
            }
            return nil
        }

        var displayLine: String {
            if deferred == true {
                return "التلفون مو متاح هسه، الأمر بالانتظار وينفّذ من يرجع"
            }
            return ControlAPIClient.arabicLine(message)
                ?? ControlAPIClient.arabicLine(result?.message)
                ?? ControlAPIClient.arabicLine(result?.answer)
                ?? "تم"
        }

        struct ConfirmationPayload: Decodable {
            let id: String
            let kind: String?
            let recipient: String?
            let text: String?
            let amount: String?
            let currency: String?
        }

        var controlConfirmation: ControlConfirmation? {
            guard let confirmation else { return nil }
            let amount = confirmation.amount.flatMap { Decimal(string: $0) }
            return ControlConfirmation(
                id: confirmation.id,
                kind: ControlActionKind(
                    rawValue: confirmation.kind ?? "other") ?? .other,
                recipient: confirmation.recipient ?? "",
                text: confirmation.text ?? "",
                amount: amount,
                currency: confirmation.currency)
        }

        enum CodingKeys: String, CodingKey {
            case ok, error, status, message, deferred, result, confirmation
        }

        init(ok: Bool?, error: String?, status: String?, message: String?,
             deferred: Bool?, result: ResultPayload?,
             confirmation: ConfirmationPayload?,
             rich: ControlRichResponse = ControlRichResponse()) {
            self.ok = ok
            self.error = error
            self.status = status
            self.message = message
            self.deferred = deferred
            self.result = result
            self.confirmation = confirmation
            self.rich = rich
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            ok = try container.decodeIfPresent(Bool.self, forKey: .ok)
            error = try container.decodeIfPresent(String.self, forKey: .error)
            status = try container.decodeIfPresent(String.self, forKey: .status)
            message = try container.decodeIfPresent(String.self, forKey: .message)
            deferred = try container.decodeIfPresent(Bool.self, forKey: .deferred)
            result = try container.decodeIfPresent(ResultPayload.self, forKey: .result)
            confirmation = try container.decodeIfPresent(ConfirmationPayload.self, forKey: .confirmation)
            rich = (try? ControlRichResponse(from: decoder)) ?? ControlRichResponse()
        }
    }

    /// A server string reaches the UI only if it is actually Arabic
    /// prose; codes/English internals become a plain fallback.
    static func arabicLine(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              trimmed.unicodeScalars.contains(where: {
                  (0x0600...0x06FF).contains($0.value)
              }) else { return nil }
        return String(trimmed.prefix(300))
    }

    private let session: URLSession
    /// One session for pairing so a save-tap does not leak a new
    /// URLSession (and its delegate) on every attempt.
    private static let pairingClient = ControlAPIClient()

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

    // MARK: - Retry classification

    private enum RetryPolicy {
        /// Safe to repeat wholesale (warmup coalesces server-side).
        case idempotent
        /// Repeat only if the request provably never executed.
        case neverDuplicate
    }

    /// URLError codes where no HTTP request bytes can have reached
    /// the server: no route, DNS failure, refused connection, or a
    /// TLS handshake that never completed.
    private static let preConnectCodes: Set<URLError.Code> = [
        .notConnectedToInternet, .cannotFindHost, .dnsLookupFailed,
        .cannotConnectToHost, .secureConnectionFailed,
        .serverCertificateHasBadDate, .serverCertificateUntrusted,
        .serverCertificateHasUnknownRoot,
        .serverCertificateNotYetValid, .clientCertificateRejected,
        .clientCertificateRequired,
    ]

    private static func isRetryable(_ error: Error,
                                    policy: RetryPolicy) -> Bool {
        if error is CancellationError { return false }
        if error is RetryAfterError { return true } // 429, pre-dispatch
        if error is DecodingError { return policy == .idempotent }
        if let urlError = error as? URLError {
            if urlError.code == .cancelled { return false }
            if preConnectCodes.contains(urlError.code) { return true }
            // Timed out / connection lost after sending: the command
            // may already have executed. Only warmup may repeat.
            return policy == .idempotent
        }
        if let apiError = error as? APIError,
           case .http(let code, _) = apiError {
            if code == 429 { return true } // rejected pre-dispatch
            if policy == .idempotent {
                return [502, 503, 504].contains(code)
            }
            return false
        }
        return false
    }

    /// Backoff before attempt 2 / 3, honouring a capped Retry-After.
    private static func retryDelay(attempt: Int,
                                   retryAfter: TimeInterval?) -> TimeInterval {
        let base: TimeInterval = attempt <= 1 ? 0.8 : 2.0
        let jitter = Double.random(in: 0...0.3)
        if let retryAfter {
            return min(max(base, retryAfter), 8) + jitter
        }
        return base + jitter
    }

    // MARK: - Pairing

    /// One-time 6-digit pairing code -> scoped token. The token
    /// itself never travels through chat; Rafi types only the code.
    /// Retried only when the code provably never reached the server
    /// (pre-connect failure / 429): a consumed code is never resent.
    static func pair(base: String, code: String) async throws -> String {
        let trimmed = base.hasSuffix("/") ? String(base.dropLast()) : base
        guard ControlEndpointValidator.isValidBaseURL(trimmed) else {
            throw APIError.badURL
        }
        guard let asciiCode = ControlEndpointValidator.normalizedPairingCode(code) else {
            throw APIError.http(400, "رمز الاقتران غير صالح")
        }
        guard let url = URL(string: "\(trimmed)/control/pair") else {
            throw APIError.badURL
        }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/json",
                         forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(
            withJSONObject: ["code": asciiCode])
        let client = ControlAPIClient.pairingClient
        var attempt = 0
        while true {
            attempt += 1
            do {
                let (data, response) = try await client.session
                    .data(for: request)
                let status = (response as? HTTPURLResponse)?
                    .statusCode ?? 0
                struct PairBody: Decodable { let ok: Bool?
                                             let token: String?
                                             let error: String? }
                let body = try? JSONDecoder().decode(PairBody.self,
                                                     from: data)
                if status == 429, attempt < 3 {
                    try await Task.sleep(nanoseconds: UInt64(
                        retryDelay(attempt: attempt,
                                   retryAfter: nil) * 1_000_000_000))
                    continue
                }
                guard status == 200, let token = body?.token,
                      ControlEndpointValidator.isValidToken(token) else {
                    throw APIError.http(
                        status,
                        arabicLine(body?.error)
                            ?? "رمز الاقتران غير صالح")
                }
                return token
            } catch let error as APIError {
                throw error
            } catch {
                if attempt < 3,
                   isRetryable(error, policy: .neverDuplicate) {
                    try await Task.sleep(nanoseconds: UInt64(
                        retryDelay(attempt: attempt,
                                   retryAfter: nil) * 1_000_000_000))
                    continue
                }
                if error is CancellationError { throw error }
                throw APIError.transport(
                    "ما گدرت أوصل لخادم التحكم، تأكد من الواي فاي والرابط")
            }
        }
    }

    // MARK: - Endpoints

    func warmup(sessionID: String, source: String,
                onRetry: ((Int) -> Void)? = nil) async throws -> Response {
        try await post(path: "control/warmup",
                       body: ["session_id": sessionID, "source": source],
                       timeout: 20, policy: .idempotent, onRetry: onRetry)
    }

    func command(sessionID: String, source: String, text: String,
                 commandID: String? = nil,
                 steer: Bool = false,
                 previousCommand: String? = nil,
                 onRetry: ((Int) -> Void)? = nil) async throws -> Response {
        guard text.count <= 2000 else { throw APIError.commandTooLong }
        // One key per command, identical across its retries.
        let key = commandID ?? UUID().uuidString
        // Extra fields are ignored by today's Kali server; a future
        // agent can use the normalized transcript without a protocol bump.
        var body = ControlCommandPayload.body(
            sessionID: sessionID, source: source, text: text,
            commandID: key, steer: steer,
            previousCommand: previousCommand)
        // Keep the documented Kali fields visible to static checks.
        body["normalized_text"] = ControlPhrase.normalize(text)
        body["id"] = key
        body["idempotency_key"] = key
        return try await post(path: "control/command",
                       body: body,
                       timeout: 120, policy: .neverDuplicate,
                       onRetry: onRetry)
    }

    /// Optional keep-alive. Old servers that only know `/control/warmup`
    /// still work: a 404 here falls back to warmup at the session layer.
    private static var healthUnsupported = false

    func health() async -> Bool {
        if Self.healthUnsupported { return false }
        guard ControlKeychain.isConfigured,
              let base = ControlKeychain.baseURL,
              ControlEndpointValidator.isValidBaseURL(base),
              let token = ControlKeychain.token else { return false }
        let trimmed = base.hasSuffix("/") ? String(base.dropLast()) : base
        guard let url = URL(string: "\(trimmed)/control/health") else { return false }
        var request = URLRequest(url: url, timeoutInterval: 6)
        request.httpMethod = "GET"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        do {
            let (_, response) = try await session.data(for: request)
            let code = (response as? HTTPURLResponse)?.statusCode ?? 0
            if code == 404 || code == 405 {
                Self.healthUnsupported = true
                return false
            }
            return (200..<300).contains(code)
        } catch {
            return false
        }
    }

    /// Optional mid-flight cancel. Ignored when the server has no
    /// `/control/cancel` — local Task cancellation still happens.
    func cancelRemote(sessionID: String, commandID: String?) async {
        guard ControlKeychain.isConfigured,
              let base = ControlKeychain.baseURL,
              ControlEndpointValidator.isValidBaseURL(base) else { return }
        var body: [String: Any] = ["session_id": sessionID]
        if let commandID { body["id"] = commandID }
        _ = try? await post(path: "control/cancel", body: body,
                            timeout: 8, policy: .idempotent, onRetry: nil)
    }

    func confirm(sessionID: String, confirmationID: String,
                 approved: Bool,
                 onRetry: ((Int) -> Void)? = nil) async throws -> Response {
        let key = UUID().uuidString
        return try await post(path: "control/confirm",
                       body: ["session_id": sessionID,
                              "confirmation_id": confirmationID,
                              "approved": approved,
                              "id": key, "idempotency_key": key],
                       timeout: 60, policy: .neverDuplicate,
                       onRetry: onRetry)
    }

    // MARK: - Transport

    private func post(path: String, body: [String: Any],
                      timeout: TimeInterval, policy: RetryPolicy,
                      onRetry: ((Int) -> Void)?) async throws -> Response {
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
        // Serialized once: every retry sends byte-identical body,
        // same idempotency key included.
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        var attempt = 0
        while true {
            attempt += 1
            do {
                return try await perform(request)
            } catch {
                if Task.isCancelled || error is CancellationError {
                    throw CancellationError()
                }
                guard attempt < 3,
                      Self.isRetryable(error, policy: policy) else {
                    throw Self.finalError(error, policy: policy)
                }
                onRetry?(attempt)
                let retryAfter = (error as? RetryAfterError)?.seconds
                try await Task.sleep(nanoseconds: UInt64(
                    Self.retryDelay(attempt: attempt,
                                    retryAfter: retryAfter)
                        * 1_000_000_000))
            }
        }
    }

    /// Carries Retry-After out of perform() without surfacing in UI.
    private struct RetryAfterError: Error {
        let seconds: TimeInterval?
        let underlying: APIError
    }

    private func perform(_ request: URLRequest) async throws -> Response {
        let (bytes, response) = try await session.bytes(for: request)
        var data = Data()
        data.reserveCapacity(16_384)
        for try await byte in bytes {
            data.append(byte)
            if data.count > 262_144 {
                throw APIError.transport("رد الخادم كبير جداً")
            }
        }
        let http = response as? HTTPURLResponse
        let code = http?.statusCode ?? 0
        if !(200..<300).contains(code) {
            struct ErrorBody: Decodable { let error: String?
                                          let message: String? }
            let parsed = try? JSONDecoder().decode(
                ErrorBody.self, from: data)
            let apiError = APIError.http(
                code, Self.arabicLine(parsed?.message)
                    ?? Self.arabicLine(parsed?.error) ?? "")
            if code == 429 {
                let header = http?.value(forHTTPHeaderField: "Retry-After")
                throw RetryAfterError(
                    seconds: header.flatMap { TimeInterval($0) },
                    underlying: apiError)
            }
            throw apiError
        }
        if data.isEmpty {
            let path = request.url?.path ?? ""
            if path.contains("/control/warmup") || path.contains("/control/cancel") {
            return Response(ok: true, error: nil, status: "ok",
                            message: nil, deferred: nil, result: nil,
                            confirmation: nil, rich: ControlRichResponse())
            }
            throw APIError.transport("رد فارغ من خادم التحكم")
        }
        let decoded = try JSONDecoder().decode(Response.self, from: data)
        if let failure = decoded.failureLine {
            throw APIError.http(code, failure)
        }
        return decoded
    }

    /// Maps an exhausted/non-retryable failure to its Arabic line.
    /// A command that may have executed says exactly that.
    private static func finalError(_ error: Error,
                                   policy: RetryPolicy) -> Error {
        if let retryAfter = error as? RetryAfterError {
            return retryAfter.underlying
        }
        if let apiError = error as? APIError { return apiError }
        if let urlError = error as? URLError {
            if preConnectCodes.contains(urlError.code) {
                return APIError.transport(
                    "ما گدرت أوصل لخادم التحكم، تأكد من الواي فاي والرابط")
            }
            if policy == .neverDuplicate {
                return APIError.unknownOutcome
            }
            return APIError.transport(
                "تعذّر الاتصال بخادم التحكم، جرّب مرة ثانية")
        }
        // Decode failure etc.: a response arrived, so a command may
        // have executed; never claim it simply failed.
        return policy == .neverDuplicate
            ? APIError.unknownOutcome
            : APIError.transport("تعذّر الاتصال بخادم التحكم، جرّب مرة ثانية")
    }
}
