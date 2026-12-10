import Foundation

public struct SuggestionSource: Equatable, Sendable {
    public init(id: String, kind: String, role: String, speaker: String? = nil, origin: String,
                scope: Scope, timestamp: String, text: String) {
        self.id = id; self.kind = kind; self.role = role; self.speaker = speaker; self.origin = origin
        self.scope = scope; self.timestamp = timestamp; self.text = text
    }
    public struct Scope: Equatable, Sendable {
        public init(project: String? = nil, conversation: String? = nil, session: String? = nil) {
            self.project = project; self.conversation = conversation; self.session = session
        }
        public var project: String?
        public var conversation: String?
        public var session: String?
    }

    public let id: String
    public let kind: String
    public let role: String
    public let speaker: String?
    public let origin: String
    public let scope: Scope
    /// UTC `yyyy-MM-ddTHH:mm:ssZ`, so string order is time order.
    public let timestamp: String
    public let text: String
}
