import Foundation

struct RelayMessage: Identifiable, Codable, Equatable, Sendable {
    var id: String
    var sender: String
    var body: String
    var receivedAt: Date
    var outgoing: Bool? = nil
    /// Its id on the SIM phone, when that differs from `id` (texts sent from here, old texts).
    var simID: String? = nil
    /// Came with the old texts, not live.
    var imported: Bool? = nil

    /// Without the ending that a second text with the same SIM id gets.
    var baseID: String { id.split(separator: "#").first.map(String.init) ?? id }

    /// The SIM phone's id for this text, or nil when it is not known there.
    var idOnSIMPhone: String? {
        if let simID { return simID }
        return id.uppercased().hasPrefix("5A5A5A5A-") ? baseID : nil
    }
}

struct RelayCall: Identifiable, Codable, Equatable {
    var id: String
    var callerName: String?
    var callerNumber: String
}

struct BridgePacket: Codable {
    var type: String
    var id: String?
    var sender: String?
    var body: String?
    var timestamp: Date?
    var callerName: String?
    var callerNumber: String?
    var entries: [PhoneEntry]? = nil
}

struct RelayRecentCall: Identifiable, Codable, Equatable, Sendable {
    let id: String
    let name: String?
    let number: String
    let outgoing: Bool
    let date: Date
    /// Talking time; nil = unknown.
    var seconds: Int? = nil
    var missed: Bool? = nil
    var simID: String? = nil
    var isMissed: Bool { missed == true }
}

struct ArcConversation: Identifiable, Equatable, Sendable {
    let id: String
    let number: String
    let last: RelayMessage
    let unread: Int
}

struct TextHit: Identifiable, Equatable, Sendable {
    let message: RelayMessage
    let conversation: String
    var id: String { message.id }
}

struct ContactInfo: Equatable, Sendable {
    enum Source: Sendable { case iPhone, arcRing, simPhone }
    var name: String
    var number: String
    var label: String?
    var source: Source
}

struct LinkInfo: Equatable, Sendable {
    enum Way: Sendable { case none, wifi, hotspot, bluetooth }
    var way: Way = .none
    var since: Date?
    var lastSeen: Date?
}
