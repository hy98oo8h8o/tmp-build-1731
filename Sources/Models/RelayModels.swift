import Foundation

struct RelayMessage: Identifiable, Codable, Equatable {
    var id: String
    var sender: String
    var body: String
    var receivedAt: Date
    var outgoing: Bool? = nil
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

struct RelayRecentCall: Identifiable, Codable {
    let id: String
    let name: String?
    let number: String
    let outgoing: Bool
    let date: Date
}
