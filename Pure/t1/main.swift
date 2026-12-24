// Plain check without Xcode (Linux works too). Copy this file as main.swift, then:
// swiftc Sources/Models/RelayModels.swift Sources/Services/{PhoneNumbers,HistoryMerge,TextIndex,SimContacts,ToneMaker}.swift main.swift -o t && ./t
import Foundation

struct PhoneEntry: Codable, Sendable { let name: String; let number: String }      // the real one lives in a SwiftUI file

var count = 0, wrong = 0
func check(_ name: String, _ ok: Bool) { count += 1; if !ok { wrong += 1; print("WRONG", name) } }
let now = Date(timeIntervalSince1970: 1_800_000_000)
func at(_ seconds: Double) -> Date { now.addingTimeInterval(seconds) }
func row(_ n: Int) -> String { "5A5A5A5A-0000-4000-8000-" + String(format: "%012X", n) }
func old(_ n: Int, _ number: String, _ text: String, _ seconds: Double, out: Bool = false) -> HistoryMerge.Text {
    .init(id: row(n), number: number, text: text, date: at(seconds), out: out)
}

// reading
let page = HistoryMerge.object(Data("""
{"id":"A","next":812,"entries":[{"id":"\(row(1))","number":"+989120000000","text":"hi","date":1800000000000,"out":false,"read":true},
{"id":"\(row(2))","number":"","text":"x","date":"1800000001000","out":1},{"id":"\(row(3))","text":" ","date":1800000000000},{"text":"no id","date":1}]}
""".utf8))!
let read = HistoryMerge.texts(page)
check("page: two good rows", read.count == 2 && read[0].date == now && read[1].out && read[1].number == "Unknown")
check("page: next as a number", HistoryMerge.next(page) == "812")
check("page: last page", HistoryMerge.next(["next": NSNull()]) == nil && HistoryMerge.next([:]) == nil && HistoryMerge.next(["next": "0"]) == "0")

// texts
let live = RelayMessage(id: row(5), sender: "0912 000 0000", body: "live", receivedAt: at(0))
let sent = RelayMessage(id: "OWN", sender: "09120000000", body: "ok", receivedAt: at(200), outgoing: true)
let history = [old(5, "+989120000000", "live", 0), old(6, "+989120000000", "ok", 190, out: true), old(4, "+989120000000", "older", -500)]
let once = HistoryMerge.merge([sent, live], with: history, removed: [])
check("merge: only the older one is new", once.messages.count == 3 && once.added == [row(4)])
check("merge: sent text learns its SIM id", once.messages.first { $0.id == "OWN" }?.simID == row(6))
check("merge: one conversation per person", Set(once.messages.map { PhoneNumbers.key($0.sender) }).count == 1)
check("merge: newest first", once.messages.map(\.id) == ["OWN", row(5), row(4)])
let twice = HistoryMerge.merge(once.messages, with: history, removed: [])
check("merge: twice changes nothing", twice.messages == once.messages && twice.added.isEmpty)
let two = HistoryMerge.merge([sent], with: [old(6, "09120000000", "ok", 190, out: true), old(7, "09120000000", "ok", 260, out: true)], removed: [])
check("merge: the same text sent twice stays two", two.messages.count == 2)
let reused = HistoryMerge.merge([live], with: [old(5, "+15550100", "another text", 900)], removed: [])
check("merge: a reused SIM id is another text", reused.messages.count == 2 && Set(reused.messages.map(\.id)).count == 2)
check("merge: … also the second time", HistoryMerge.merge(reused.messages, with: [old(5, "+15550100", "another text", 900)], removed: []).added.isEmpty)
let kept = HistoryMerge.merge([sent], with: [old(9, "09120000000", "ok", 201, out: true), .init(id: "own", number: "09120000000", text: "ok", date: at(195), out: true)], removed: [])
check("merge: our own id wins over a similar text", kept.messages.count == 2 && kept.messages.first { $0.id == "OWN" }?.simID == "own" && kept.messages.first { $0.id == "OWN" }?.receivedAt == at(195))
check("merge: ids without upper and lower case", HistoryMerge.merge([live], with: [.init(id: row(5).lowercased(), number: "x", text: "live", date: at(0), out: false)], removed: []).messages == [live])
let gone = [HistoryMerge.Removed(id: row(4), key: "09120000000", date: at(-500), out: false, hash: HistoryMerge.fingerprint("older")),
            HistoryMerge.Removed(id: nil, key: "09120000000", date: at(200), out: true, hash: HistoryMerge.fingerprint("ok"))]
check("merge: deleted texts stay deleted", HistoryMerge.merge([live], with: history, removed: gone).messages == [live])

// calls
let mine = RelayRecentCall(id: "R", name: nil, number: "0912 000 0000", outgoing: false, date: at(0), seconds: nil, missed: false)
let calls: [HistoryMerge.Call] = [.init(id: "c1", number: "+989120000000", date: at(20), seconds: 61, out: false, missed: true),
                                  .init(id: "c2", number: "+15550100", date: at(-900), seconds: 0, out: false, missed: true)]
let list = HistoryMerge.merge([mine], with: calls, removed: [])
check("calls: no double, gaps filled, own result wins", list.count == 2 && list[0].id == "R" && list[0].seconds == 61 && list[0].missed == false)
check("calls: missed one is added", list[1].isMissed && list[1].simID == "c2")
check("calls: twice changes nothing", HistoryMerge.merge(list, with: calls, removed: []) == list)
check("calls: the same id is the same call", HistoryMerge.merge([mine], with: [.init(id: "r", number: "", date: at(999), seconds: 5, out: false, missed: false)], removed: []).map(\.seconds) == [5])
check("calls: deleted stays deleted", HistoryMerge.merge([], with: calls, removed: [.init(id: "c1", key: "", date: now, out: false, hash: 0),
    .init(id: nil, key: "15550100", date: at(-880), out: false, hash: 0)]).isEmpty)

// contacts
let people = SimContacts.unique([.init(name: "Sara", number: "0912 000 0000", label: nil, hasPhoto: false), .init(name: "Copy", number: "+989120000000", label: nil, hasPhoto: false),
                                 .init(name: "Ali", number: "+15550100", label: nil, hasPhoto: false)])
check("contacts: no doubles, sorted", people.map(\.name) == ["Ali", "Sara"])
check("contacts: replace", SimContacts.replacing("+989120000000", with: .init(name: "Sara N", number: "+15550199", label: nil, hasPhoto: false), in: people).map(\.name) == ["Ali", "Sara N"])
check("contacts: delete", SimContacts.replacing("09120000000", with: nil, in: people).map(\.name) == ["Ali"])
let rows = SimContacts.read(["entries": [["name": "A", "number": "+15550100", "photo": Data([0xFF, 0xD8, 1]).base64EncodedString()], ["name": "", "number": "1"], ["name": "B", "number": "x"]]])
check("contacts: page", rows.count == 1 && rows[0].contact.hasPhoto && rows[0].photo?.count == 3)

// conversations and search
let many = (0..<5000).map { RelayMessage(id: "\($0)", sender: "+1555\(100 + $0 % 50)", body: "text number \($0) سلام علي", receivedAt: at(Double(-$0))) }
let start = Date()
let index = TextIndex(many, key: PhoneNumbers.key, isUnread: { $0.id == "7" })
print("5000 texts indexed in", Int(Date().timeIntervalSince(start) * 1000), "ms")
check("index: conversations", index.conversations.count == 50 && index.conversations[0].last.id == "0" && index.unread == 1)
check("index: thread is oldest first", index.thread(index.conversations[0].id).last?.id == "0")
check("search: every word, newest first, limit", TextIndex.search(many, for: "number سلام", key: { $0 }).first?.id == "0" && TextIndex.search(many, for: "text", key: { $0 }).count == 200)
check("search: Persian digits and letters", TextIndex.search(many, for: "۴۹۹۹ علی", key: { $0 }).map(\.id) == ["4999"])
check("search: empty", TextIndex.search(many, for: "  ", key: { $0 }).isEmpty)

// numbers and tones
check("numbers", PhoneNumbers.key("۰۰۹۸ ۹۱۲ ۰۰۰ ۰۰۰۰") == "09120000000" && PhoneNumbers.pretty("+989120000000") == "+98 912 000 0000" && PhoneNumbers.pretty("Bank") == "Bank")
check("tones", ToneMaker.key("5") != nil && ToneMaker.key("A") == nil && ToneMaker.wav(ToneMaker.key("5")!).count == 44 + 2 * Int(0.12 * 22_050))

print(count, "checks,", wrong, "wrong")
exit(wrong == 0 ? 0 : 1)
