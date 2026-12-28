import Foundation

/// Optional Kali response fields. Missing keys decode as nil so old
/// servers keep working identically.
struct ControlRichResponse: Decodable, Equatable {
    var confidence: Double?
    var screenDigest: String?
    var stepCount: Int?
    var needsClarification: Bool?
    var suggestedFollowups: [String]?

    enum CodingKeys: String, CodingKey {
        case confidence
        case screenDigest
        case screen_digest
        case stepCount
        case step_count
        case needsClarification
        case needs_clarification
        case suggestedFollowups
        case suggested_followups
    }

    init(confidence: Double? = nil, screenDigest: String? = nil,
         stepCount: Int? = nil, needsClarification: Bool? = nil,
         suggestedFollowups: [String]? = nil) {
        self.confidence = confidence
        self.screenDigest = screenDigest
        self.stepCount = stepCount
        self.needsClarification = needsClarification
        self.suggestedFollowups = suggestedFollowups
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        confidence = try container.decodeIfPresent(Double.self, forKey: .confidence)
        screenDigest = try container.decodeIfPresent(String.self, forKey: .screenDigest)
            ?? container.decodeIfPresent(String.self, forKey: .screen_digest)
        stepCount = try container.decodeIfPresent(Int.self, forKey: .stepCount)
            ?? container.decodeIfPresent(Int.self, forKey: .step_count)
        needsClarification = try container.decodeIfPresent(Bool.self, forKey: .needsClarification)
            ?? container.decodeIfPresent(Bool.self, forKey: .needs_clarification)
        suggestedFollowups = try container.decodeIfPresent([String].self, forKey: .suggestedFollowups)
            ?? container.decodeIfPresent([String].self, forKey: .suggested_followups)
    }
}

enum ControlCommandPayload {
    /// Extra fields are ignored by today's Kali server.
    static func body(sessionID: String, source: String, text: String,
                     commandID: String, steer: Bool = false,
                     previousCommand: String? = nil) -> [String: Any] {
        var body: [String: Any] = [
            "session_id": sessionID,
            "source": source,
            "text": text,
            "explicit": true,
            "normalized_text": ControlPhrase.normalize(text),
            "id": commandID,
            "idempotency_key": commandID,
        ]
        if steer {
            body["steer"] = true
            if let previousCommand, !previousCommand.isEmpty {
                body["previous_command"] = previousCommand
            }
        }
        return body
    }
}
