import Foundation
import Network
import NetworkExtension

// Experimental on-phone control modules, adapted from the Mobile
// Dive fork audit (architecture-2026-12-27/02-mobile-dive-fork.md).
// EVERYTHING here is inert unless ControlFeatureFlag is on (default
// off), and nothing here changes entitlements, signing, or slots.
// Probe/router core drafted with AgentRouter Neon (public code),
// then inspected line by line before adoption.
//
// Enabling the flag at runtime only *attempts* these paths. The
// signing-critical facts for the E5 test are in docs/CONTROL.md:
// packet-tunnel entitlement is NOT grantable on a free team, so the
// shared LocalDevVPN route is the only route; LocalDevVPN was
// delisted 2026-12-10 and must never be deleted.


// MARK: - 1. LoopbackProbe

/// Inspects active IPv4 network interfaces via `getifaddrs` to detect a shared VPN route.
enum LoopbackProbe: Sendable {
    /// Returns all active IPv4 interface name and address pairs.
    static func interfaceAddresses() -> [(name: String, address: String)] {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0, let firstAddr = head else {
            return []
        }
        defer { freeifaddrs(firstAddr) }

        var results: [(name: String, address: String)] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = firstAddr

        while let current = cursor {
            let iface = current.pointee
            if let addrPtr = iface.ifa_addr,
               addrPtr.pointee.sa_family == sa_family_t(AF_INET),
               let namePtr = iface.ifa_name {
                let name = String(cString: namePtr)
                var ipv4 = addrPtr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) {
                    $0.pointee.sin_addr
                }
                var buffer = [CChar](repeating: 0, count: Int(INET_ADDRSTRLEN))
                if inet_ntop(AF_INET, &ipv4, &buffer, socklen_t(INET_ADDRSTRLEN)) != nil {
                    results.append((name: name, address: String(cString: buffer)))
                }
            }
            cursor = iface.ifa_next
        }

        return results
    }

    /// Returns `true` when any `utun*` interface carries an IPv4 address in `10.7.0.0/16`
    /// (all host addresses in the subnet, including `10.7.0.2`, are accepted).
    static func hasSharedVPNRoute() -> Bool {
        interfaceAddresses().contains { entry in
            entry.name.hasPrefix("utun") && entry.address.hasPrefix("10.7.")
        }
    }
}

// MARK: - 2. ProbeFirstRoute

/// Selects between an existing shared VPN route and an app-managed NetworkExtension tunnel.
enum ProbeFirstRoute: Sendable {
    enum Route: Equatable, Sendable {
        case sharedVPN
        case ownTunnel(Int)
    }

    enum RouteError: Error, LocalizedError, Equatable, Sendable {
        case featureDisabled

        var errorDescription: String? {
            switch self {
            case .featureDisabled:
                return "No shared VPN route is active and the built-in tunnel feature is disabled."
            }
        }
    }

    /// Probes the interface table first and only touches `NetworkExtension` when no shared route exists.
    ///
    /// Ordering matters: `NETunnelProviderManager.loadAllFromPreferences()` performs IPC with `nehelper`
    /// and requires NetworkExtension entitlements/configuration. Checking `LoopbackProbe` first avoids
    /// unnecessary NetworkExtension interaction or conflicting tunnel setup when a shared `utun` route
    /// in `10.7.0.0/16` is already active.
    static func start(featureEnabled: Bool) async throws -> Route {
        if LoopbackProbe.hasSharedVPNRoute() {
            return .sharedVPN
        }

        guard featureEnabled else {
            throw RouteError.featureDisabled
        }

        let managers = try await NETunnelProviderManager.loadAllFromPreferences()
        return .ownTunnel(managers.count)
    }
}

// MARK: - 3. GroqRouter

/// Builds OpenAI-compatible streaming chat-completion requests for Groq and parses SSE lines.
enum GroqRouter: Sendable {
    static let endpoint = URL(string: "https://api.groq.com/openai/v1/chat/completions")!

    enum RouterError: Error, LocalizedError, Equatable, Sendable {
        case missingAPIKey
        case invalidPayload

        var errorDescription: String? {
            switch self {
            case .missingAPIKey:
                return "A non-empty Groq API key must be supplied."
            case .invalidPayload:
                return "Request payload could not be serialized to valid JSON."
            }
        }
    }

    /// Builds a streaming `POST` request for Groq's chat completions endpoint.
    /// Intentionally omits `provider`, `usage`, `reasoning`, and `service_tier` fields.
    static func buildRequest(
        apiKey: String,
        model: String,
        systemPrompt: String,
        userText: String,
        imageDataURI: String? = nil,
        temperature: Double = 0.7,
        maxTokens: Int = 1024,
        tools: [[String: Any]]? = nil
    ) throws -> URLRequest {
        let trimmedKey = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        // Header-injection / malformed-key guard; model is an
        // identifier, never free text; sampling params are clamped.
        guard !trimmedKey.isEmpty, trimmedKey.count <= 512,
              trimmedKey.rangeOfCharacter(
                from: .whitespacesAndNewlines) == nil,
              trimmedKey.rangeOfCharacter(
                from: .controlCharacters) == nil else {
            throw RouterError.missingAPIKey
        }
        guard model.count <= 128,
              model.rangeOfCharacter(from: .whitespacesAndNewlines) == nil,
              userText.count <= 8000, systemPrompt.count <= 8000 else {
            throw RouterError.invalidPayload
        }
        if let imageDataURI, !imageDataURI.isEmpty {
            // Data URIs only: a remote URL would make the provider
            // fetch it, and a private screenshot must never be
            // pointed at an arbitrary host.
            guard imageDataURI.hasPrefix("data:image/"),
                  imageDataURI.contains(";base64,"),
                  imageDataURI.count <= 2_000_000 else {
                throw RouterError.invalidPayload
            }
        }
        let clampedTemperature = temperature.isFinite
            ? min(max(temperature, 0), 2) : 0.7
        let clampedMaxTokens = min(max(maxTokens, 1), 8192)

        let userMessage: [String: Any]
        if let imageDataURI, !imageDataURI.isEmpty {
            userMessage = [
                "role": "user",
                "content": [
                    ["type": "text", "text": userText],
                    ["type": "image_url", "image_url": ["url": imageDataURI]]
                ]
            ]
        } else {
            userMessage = [
                "role": "user",
                "content": userText
            ]
        }

        var body: [String: Any] = [
            "model": model,
            "stream": true,
            "temperature": clampedTemperature,
            "max_tokens": clampedMaxTokens,
            "messages": [
                ["role": "system", "content": systemPrompt],
                userMessage
            ]
        ]

        if let tools, !tools.isEmpty {
            body["tools"] = tools
        }

        guard JSONSerialization.isValidJSONObject(body) else {
            throw RouterError.invalidPayload
        }

        var request = URLRequest(url: endpoint)
        request.httpMethod = "POST"
        request.setValue("Bearer \(trimmedKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("text/event-stream", forHTTPHeaderField: "Accept")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        return request
    }

    /// Extracts delta text content or a serialized `tool_calls` JSON fragment from an SSE `data:` line.
    /// Returns `nil` for `[DONE]`, empty/non-data lines, or chunks without content/tool-call deltas.
    static func parseSSELine(_ line: String) -> String? {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed.hasPrefix("data:") else {
            return nil
        }

        let payload = trimmed
            .dropFirst("data:".count)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !payload.isEmpty, payload != "[DONE]",
              let data = payload.data(using: .utf8),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let choices = json["choices"] as? [[String: Any]],
              let delta = choices.first?["delta"] as? [String: Any] else {
            return nil
        }

        if let content = delta["content"] as? String, !content.isEmpty {
            return content
        }

        if let toolCalls = delta["tool_calls"] as? [[String: Any]],
           !toolCalls.isEmpty,
           let fragmentData = try? JSONSerialization.data(
               withJSONObject: toolCalls,
               options: [.sortedKeys]
           ),
           let fragment = String(data: fragmentData, encoding: .utf8) {
            return fragment
        }

        return nil
    }
}

// MARK: - Pairing scaffold (E5)
//
// Self-pairing flow shape from the fork audit: advertise/browse
// _remotepairing._tcp on Wi-Fi, owner authorizes in Settings
// (Developer Mode), pairing record lands in the default keychain
// group. The TLS-PSK pairing handshake itself lives in Mobile
// Dive's Rust layer (libroamrun_device.a) which is NOT vendored
// here — that is a deliberate E5 step, not something to fake.
enum ControlPairing {
    enum Step: String {
        case idle, browsing, awaitingAuthorization, paired, failed
    }

    enum PairingError: LocalizedError {
        case featureDisabled
        case handshakeNotVendored
        var errorDescription: String? {
            switch self {
            case .featureDisabled: return "الميزة التجريبية معطّلة"
            case .handshakeNotVendored:
                return "الاقتران الكامل يحتاج خطوة E5 — غير مدمج بعد"
            }
        }
    }

    /// Bonjour browse for the pairing service; returns service names
    /// seen within the timeout. Needs Local Network permission.
    static func browsePairingServices(timeout: TimeInterval = 5) async -> [String] {
        guard ControlFeatureFlag.isEnabled else { return [] }
        let timeout = min(max(timeout, 0.5), 30)
        let browser = NWBrowser(
            for: .bonjour(type: "_remotepairing._tcp", domain: nil),
            using: .tcp)
        return await withCheckedContinuation { continuation in
            let lock = NSLock()
            var finished = false
            let finish: ([String]) -> Void = { names in
                lock.lock()
                guard !finished else { lock.unlock(); return }
                finished = true
                lock.unlock()
                browser.browseResultsChangedHandler = nil
                browser.stateUpdateHandler = nil
                browser.cancel()
                continuation.resume(returning: names)
            }
            browser.browseResultsChangedHandler = { results, _ in
                let names = results.compactMap { result -> String? in
                    if case .service(let name, _, _, _) = result.endpoint {
                        return name
                    }
                    return nil
                }
                if !names.isEmpty { finish(names) }
            }
            browser.stateUpdateHandler = { state in
                if case .failed = state { finish([]) }
                if case .cancelled = state { finish([]) }
            }
            browser.start(queue: .global(qos: .userInitiated))
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                finish([])
            }
            // Handlers are cleared inside finish() via browser.cancel().
        }
    }

    static func pair() async throws {
        guard ControlFeatureFlag.isEnabled else {
            throw PairingError.featureDisabled
        }
        // E5: vendor libroamrun_device.a, run SelfPair-equivalent
        // flow, store pairing record. Until then, fail loudly.
        throw PairingError.handshakeNotVendored
    }
}

// MARK: - Screen-capture scaffold (E5)
//
// Mobile Dive captures via ScreenCaptureKit's content-sharing
// picker (user approves each call) + UIBackgroundModes
// [audio, screen-capture]. Neither the background modes nor any
// entitlement are declared in this build — adding them is an E5
// decision because background-mode behaviour under free signing
// is exactly what E5 must prove on device. This scaffold defines
// the session shape only; it captures nothing.
protocol ControlScreenCaptureSession: AnyObject {
    var isCapturing: Bool { get }
    func start() async throws
    func stop()
}

final class ControlScreenCaptureScaffold: ControlScreenCaptureSession {
    private(set) var isCapturing = false

    enum CaptureError: LocalizedError {
        case featureDisabled
        case notWired
        var errorDescription: String? {
            switch self {
            case .featureDisabled: return "الميزة التجريبية معطّلة"
            case .notWired:
                return "التقاط الشاشة يحتاج خطوة E5 — غير مدمج بعد"
            }
        }
    }

    func start() async throws {
        guard ControlFeatureFlag.isEnabled else {
            throw CaptureError.featureDisabled
        }
        throw CaptureError.notWired
    }

    func stop() { isCapturing = false }
}

// MARK: - Flag-gated entry points

enum ControlExperimental {
    /// Probe-first route check for the settings screen. With the
    /// flag off this still reports whether a shared route exists
    /// (read-only interface inspection, no NetworkExtension touch),
    /// which is safe and useful diagnostics.
    static func routeStatus() async -> String {
        if LoopbackProbe.hasSharedVPNRoute() {
            return "مسار مشترك موجود"
        }
        return "لا مسار مشترك — شغّل LocalDevVPN"
    }

    /// TCP reachability of the reflected device address. A refused/
    /// timed-out connect does not prove the route is broken (the
    /// pairing service may not be listening); the interface probe
    /// above is the primary signal.
    static func deviceAddressReachable(
        host: String = "10.7.0.1", port: UInt16 = 49152,
        timeout: TimeInterval = 3) async -> Bool {
        guard ControlFeatureFlag.isEnabled,
              ControlEndpointValidator.isPrivateHost(host),
              let nwPort = NWEndpoint.Port(rawValue: port) else {
            return false
        }
        let timeout = min(max(timeout, 0.5), 10)
        let connection = NWConnection(
            host: NWEndpoint.Host(host), port: nwPort, using: .tcp)
        return await withCheckedContinuation { continuation in
            let lock = NSLock()
            var finished = false
            let finish: (Bool) -> Void = { value in
                lock.lock()
                guard !finished else { lock.unlock(); return }
                finished = true
                lock.unlock()
                connection.stateUpdateHandler = nil
                connection.cancel()
                continuation.resume(returning: value)
            }
            connection.stateUpdateHandler = { state in
                switch state {
                case .ready: finish(true)
                case .failed, .cancelled: finish(false)
                default: break
                }
            }
            connection.start(queue: .global(qos: .userInitiated))
            DispatchQueue.global().asyncAfter(deadline: .now() + timeout) {
                finish(false)
            }
        }
    }

    /// Groq request built from the Keychain key; nil when the flag
    /// is off, no key is stored, or no model is chosen. The model
    /// name is Rafi's setting, never guessed in code.
    static func groqRequest(systemPrompt: String, userText: String,
                            imageDataURI: String? = nil) throws -> URLRequest? {
        guard ControlFeatureFlag.isEnabled,
              let key = ControlKeychain.groqKey, !key.isEmpty else {
            return nil
        }
        let model = UserDefaults.standard.string(forKey: "control.groqModel") ?? ""
        guard !model.isEmpty else { return nil }
        return try GroqRouter.buildRequest(
            apiKey: key, model: model, systemPrompt: systemPrompt,
            userText: userText, imageDataURI: imageDataURI)
    }
}
