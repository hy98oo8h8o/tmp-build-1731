import Foundation

/// Invented people, texts and calls, to look around without a SIM phone. The numbers belong to nobody (555-01xx).
enum SamplePhone {
    static let people = [("Sara", "+15550101"), ("Omid", "+15550102"), ("Pizza Corner", "+15550103"), ("Dr. Ahmadi", "+15550104")]
        .map { SimContact(name: $0.0, number: $0.1, label: nil, hasPhoto: false) }

    static func messages(_ now: Date = Date()) -> [RelayMessage] {
        let lines: [(String, String, Double, Bool)] = [
            ("+15550101", "Are we still on for tonight?", 12, false), ("+15550101", "Yes, 8 o'clock.", 10, true), ("+15550101", "Great, see you there!", 9, false),
            ("Bank", "Your verification code is 482917.", 95, false), ("+15550103", "Your order is on its way.", 1500, false),
            ("+15550102", "سلام، فردا میای؟", 2900, false), ("+15550102", "آره، ساعت ده.", 2890, true)
        ]
        return lines.enumerated().map { index, line in
            RelayMessage(id: "sample-\(index)", sender: line.0, body: line.1, receivedAt: now.addingTimeInterval(-line.2 * 60), outgoing: line.3 ? true : nil)
        }.sorted { $0.receivedAt > $1.receivedAt }
    }

    static func calls(_ now: Date = Date()) -> [RelayRecentCall] {
        let rows: [(String, Double, Bool, Int, Bool)] = [("+15550102", 40, false, 0, true), ("+15550101", 180, true, 254, false), ("+15550104", 1600, false, 61, false)]
        return rows.enumerated().map { index, row in
            RelayRecentCall(id: "sample-\(index)", name: nil, number: PhoneNumbers.pretty(row.0), outgoing: row.2, date: now.addingTimeInterval(-row.1 * 60), seconds: row.3, missed: row.4)
        }
    }

    static func owns(_ number: String) -> Bool { people.contains { $0.key == PhoneNumbers.key(number) } }
}
