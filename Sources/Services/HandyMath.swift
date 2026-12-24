import Foundation

// Pure functions behind the handy pages: no state, no screens. Tested in work/e2e/HandyTests.swift.

// MARK: - Where is a number from

/// Province of an Iranian landline, the network a mobile number was given out by, or the country.
/// Source: the numbering plan on Wikipedia, "Telephone numbers in Iran", read on 2026-12-24.
enum NumberPlace: Equatable {
    case landline(String)           // province, in English (the key of its translation)
    case mobile(String?)            // network that gave the number out; people can keep their number when they change
    case abroad(String)             // ISO country code

    private static let provinces: [String: String] = [
        "11": "Mazandaran", "13": "Gilan", "17": "Golestan", "21": "Tehran", "23": "Semnan", "24": "Zanjan", "25": "Qom", "26": "Alborz", "28": "Qazvin",
        "31": "Isfahan", "34": "Kerman", "35": "Yazd", "38": "Chaharmahal and Bakhtiari", "41": "East Azerbaijan", "44": "West Azerbaijan", "45": "Ardabil",
        "51": "Razavi Khorasan", "54": "Sistan and Baluchestan", "56": "South Khorasan", "58": "North Khorasan", "61": "Khuzestan", "66": "Lorestan",
        "71": "Fars", "74": "Kohgiluyeh and Boyer-Ahmad", "76": "Hormozgan", "77": "Bushehr", "81": "Hamadan", "83": "Kermanshah", "84": "Ilam",
        "86": "Markazi", "87": "Kurdistan"]
    static var allProvinces: [String] { provinces.values.sorted() }

    private static let networks: [(name: String, starts: [String])] = [
        ("Hamrah-e Aval", ["910", "911", "912", "913", "914", "915", "916", "917", "918", "919", "990", "991", "992", "993", "994"]),
        ("Irancell", ["900", "901", "902", "903", "904", "905", "930", "933", "935", "936", "937", "938", "939", "941"]),
        ("RighTel", ["920", "921", "922", "923"]), ("Taliya", ["932"]), ("TeleKish", ["934"]), ("Espadan", ["931"]), ("Shatel Mobile", ["998"])]
    static var allNetworks: [String] { networks.map(\.name) }

    private static let countries: [String: String] = [
        "20": "EG", "27": "ZA", "30": "GR", "31": "NL", "32": "BE", "33": "FR", "34": "ES", "36": "HU", "39": "IT", "40": "RO", "41": "CH", "43": "AT", "44": "GB",
        "45": "DK", "46": "SE", "47": "NO", "48": "PL", "49": "DE", "52": "MX", "55": "BR", "60": "MY", "61": "AU", "62": "ID", "63": "PH", "64": "NZ", "65": "SG",
        "66": "TH", "81": "JP", "82": "KR", "84": "VN", "86": "CN", "90": "TR", "91": "IN", "92": "PK", "93": "AF", "94": "LK", "351": "PT", "353": "IE", "357": "CY",
        "358": "FI", "359": "BG", "370": "LT", "371": "LV", "372": "EE", "374": "AM", "380": "UA", "381": "RS", "385": "HR", "420": "CZ", "852": "HK", "961": "LB",
        "962": "JO", "963": "SY", "964": "IQ", "965": "KW", "966": "SA", "967": "YE", "968": "OM", "970": "PS", "971": "AE", "972": "IL", "973": "BH", "974": "QA",
        "992": "TJ", "993": "TM", "994": "AZ", "995": "GE", "996": "KG", "998": "UZ"]

    static func find(_ text: String) -> NumberPlace? {
        guard PhoneNumbers.isNumber(text) else { return nil }
        let clean = PhoneNumbers.dialable(text)
        guard !clean.contains("*"), !clean.contains("#") else { return nil }
        let local = PhoneNumbers.key(clean)
        if local.count == 11, local.hasPrefix("0"), !local.hasPrefix("00") {
            let rest = local.dropFirst()
            if rest.hasPrefix("9") { return .mobile(networks.first { $0.starts.contains(String(rest.prefix(3))) }?.name) }
            return provinces[String(rest.prefix(2))].map { .landline($0) }
        }
        var digits: Substring
        if clean.hasPrefix("+") { digits = clean.dropFirst() } else if clean.hasPrefix("00") { digits = clean.dropFirst(2) } else { return nil }
        guard digits.count >= 8, !digits.hasPrefix("98") else { return nil }
        for length in [3, 2] { if let country = countries[String(digits.prefix(length))] { return .abroad(country) } }
        return nil                  // +1 and +7 belong to several countries, so nothing is said about them
    }
}

// MARK: - Emergency and service numbers

/// Checked on 2026-12-24 in several Iranian lists. Numbers that could not be confirmed are left out.
struct ServiceNumber: Identifiable, Equatable {
    let number: String
    let name: String
    let note: String
    let icon: String
    var id: String { number }

    static let emergency: [ServiceNumber] = [
        .init(number: "110", name: "Police", note: "Crime, danger, accidents", icon: "shield.fill"),
        .init(number: "115", name: "Ambulance", note: "Medical emergency", icon: "cross.case.fill"),
        .init(number: "125", name: "Fire department", note: "Fire, people who are trapped", icon: "flame.fill"),
        .init(number: "112", name: "Red Crescent", note: "Rescue: roads, mountains, floods, earthquakes", icon: "figure.walk.motion"),
        .init(number: "123", name: "Social emergency", note: "Violence at home, children in danger", icon: "person.2.fill")]
    static let home: [ServiceNumber] = [
        .init(number: "194", name: "Gas emergency", note: "Smell of gas: go outside first, then call", icon: "wind"),
        .init(number: "121", name: "Electricity emergency", note: "Power cut, broken cable", icon: "bolt.fill"),
        .init(number: "122", name: "Water emergency", note: "Burst pipe, water and sewage", icon: "drop.fill"),
        .init(number: "137", name: "City services", note: "Problems in the street", icon: "building.2.fill")]
    static let information: [ServiceNumber] = [
        .init(number: "141", name: "Road conditions", note: "Traffic, closed roads", icon: "road.lanes"),
        .init(number: "118", name: "Phone directory", note: "Numbers of shops and offices", icon: "book.fill"),
        .init(number: "134", name: "Weather", note: "Weather forecast", icon: "cloud.sun.fill"),
        .init(number: "191", name: "Pharmacies", note: "Open day and night", icon: "pills.fill"),
        .init(number: "199", name: "Airport information", note: "Flights", icon: "airplane")]
    static let all = emergency + home + information
    static func emergencyOne(_ number: String) -> ServiceNumber? { find(number).flatMap { emergency.contains($0) ? $0 : nil } }
    static func find(_ number: String) -> ServiceNumber? {
        let digits = PhoneNumbers.dialable(number)
        return digits.count == 3 ? all.first { $0.number == digits } : nil
    }
}

// MARK: - Texts about money

/// What a text from a bank says. Nil when it is not clear: a wrong amount is worse than none.
struct MoneyText: Equatable {
    enum Unit: String { case rial = "rial", toman = "toman", none = "" }
    var out: Bool
    var amount: Int
    var balance: Int?
    var unit: Unit

    private static let inWords = ["واریز", "دریافت", "deposit", "credited", "received"]
    private static let outWords = ["برداشت", "خرید", "withdraw", "debited", "purchase", "spent"]
    private static let number = "[-+]?[0-9]{1,3}(?:,[0-9]{3})+[-+]?(?![0-9,])|[-+]?[0-9]{4,}[-+]?(?![0-9,/])"

    static func read(sender: String, body: String) -> MoneyText? {
        let from = PhoneNumbers.key(sender)
        if from.count == 11, from.hasPrefix("09") { return nil }                        // a person, not a bank
        guard CodeFinder.find(in: body) == nil else { return nil }                      // a purchase that still needs its code
        var text = TextKinds.fold(body)
        text = text.replacingOccurrences(of: "(?<=[0-9])[٬،](?=[0-9]{3})", with: ",", options: .regularExpression)
        for mark in ["\u{200C}", "\u{200E}", "\u{200F}"] { text = text.replacingOccurrences(of: mark, with: "") }
        text = text.replacingOccurrences(of: "−", with: "-")
        // "Please pay …" is a request: no money has moved.
        guard !["واریز کن", "واریز نما", "واریز فرما", "پرداخت کن", "پرداخت نما"].contains(where: text.contains) else { return nil }
        let whole = text as NSString

        var balance: Int?, balanceRange = NSRange(location: NSNotFound, length: 0)
        if let match = first("(?:مانده|موجودی|balance)[^0-9\\n+-]{0,24}(" + number + ")", whole) {
            balanceRange = match.range(at: 1)
            balance = value(whole.substring(with: balanceRange))
        }
        let goesIn = inWords.contains(where: text.contains), goesOut = outWords.contains(where: text.contains)
        let unit: Unit = text.contains("تومان") || text.contains("toman") ? .toman : text.contains("ریال") || text.contains("rial") ? .rial : .none
        if balance == nil {
            guard goesIn || goesOut, ["حساب", "کارت", "account", "card"].contains(where: text.contains), !TextKinds.adWords.contains(where: text.contains) else { return nil }
        }
        var found: [(amount: Int, sign: Character?)] = []
        for match in all(number, whole) where NSIntersectionRange(match.range, balanceRange).length == 0 {
            let piece = whole.substring(with: match.range)
            let sign = piece.first.flatMap { "+-".contains($0) ? $0 : nil } ?? piece.last.flatMap { "+-".contains($0) ? $0 : nil }
            if !piece.contains(",") {
                // Plain digits are mostly account numbers and dates: only right after a word for an amount, or before a currency.
                let start = max(0, match.range.location - 14), end = match.range.location + match.range.length
                let before = whole.substring(with: NSRange(location: start, length: match.range.location - start))
                let after = whole.substring(with: NSRange(location: end, length: min(8, whole.length - end)))
                let named = (["مبلغ", "amount"] + inWords + outWords).contains(where: before.contains) && !["حساب", "کارت", "account", "card", "از", "به"].contains(where: before.contains)
                let priced = ["ریال", "تومان", "rial", "toman"].contains(where: after.contains)
                guard named || priced else { continue }
            }
            if let amount = value(piece), amount > 0 { found.append((amount: amount, sign: sign)) }
        }
        guard let one = found.first(where: { $0.sign != nil }) ?? found.first else { return nil }
        guard found.allSatisfy({ $0.amount == one.amount }) else { return nil }          // several amounts (a fee, two transfers): not clear
        if goesIn != goesOut, let sign = one.sign, (sign == "-") != goesOut { return nil }   // word and sign disagree (a refund)
        let out: Bool
        if goesIn != goesOut { out = goesOut } else if let sign = one.sign { out = sign == "-" } else { return nil }
        return MoneyText(out: out, amount: one.amount, balance: balance, unit: unit)
    }

    private static func value(_ text: String) -> Int? { Int(text.filter { ("0"..."9").contains($0) }) }
    private static func first(_ pattern: String, _ text: NSString) -> NSTextCheckingResult? { all(pattern, text).first }
    private static func all(_ pattern: String, _ text: NSString) -> [NSTextCheckingResult] {
        guard let made = try? NSRegularExpression(pattern: pattern) else { return [] }
        return made.matches(in: text as String, range: NSRange(location: 0, length: text.length))
    }

    /// "1,250,000"
    static func grouped(_ number: Int) -> String {
        var out = "", left = String(number)
        while left.count > 3 { out = "," + left.suffix(3) + out; left = String(left.dropLast(3)) }
        return left + out
    }
}

// MARK: - Calls

/// Calls with the same number right after each other, on the same day, are one row.
struct CallGroup: Identifiable, Equatable {
    var calls: [RelayRecentCall]
    var id: String { calls[0].id }
    var newest: RelayRecentCall { calls[0] }

    /// `list`: newest first.
    static func make(_ list: [RelayRecentCall], calendar: Calendar = .current) -> [CallGroup] {
        var groups: [CallGroup] = [], last = ""
        for call in list {
            let key = PhoneNumbers.key(call.number)
            if let top = groups.last?.newest, !key.isEmpty, key == last, top.isMissed == call.isMissed, top.outgoing == call.outgoing, calendar.isDate(top.date, inSameDayAs: call.date) {
                groups[groups.count - 1].calls.append(call)
            } else { groups.append(CallGroup(calls: [call])) }
            last = key
        }
        return groups
    }
}

/// Somebody called, nobody answered, and H has not spoken to them since.
struct CallToReturn: Identifiable, Equatable {
    let id: String
    let number: String
    let name: String?
    var times: Int
    var last: Date

    /// `done`: number key -> when H said it is settled.
    static func open(_ calls: [RelayRecentCall], done: [String: Date], since: Date) -> [CallToReturn] {
        var found: [String: CallToReturn] = [:], settled = done
        for call in calls where !call.isMissed && !call.number.isEmpty {
            let key = PhoneNumbers.key(call.number)
            settled[key] = max(settled[key] ?? .distantPast, call.date)
        }
        for call in calls where call.isMissed && call.date >= since && !PhoneNumbers.dialable(call.number).isEmpty && PhoneNumbers.isNumber(call.number) {
            let key = PhoneNumbers.key(call.number)
            guard call.date > settled[key] ?? .distantPast else { continue }
            var item = found[key] ?? CallToReturn(id: key, number: call.number, name: call.name, times: 0, last: call.date)
            item.times += 1; item.last = max(item.last, call.date)
            found[key] = item
        }
        return found.values.sorted { ($0.last, $1.id) > ($1.last, $0.id) }
    }
}

/// How many calls on each of the last days, and at each hour.
struct CallDays: Equatable {
    struct Day: Equatable, Identifiable { let id: Int; let date: Date; var calls = 0, missed = 0 }
    var days: [Day]                 // oldest first, the last one is today
    var hours = [Int](repeating: 0, count: 24)
    var busiestHour: Int? { let most = hours.max() ?? 0; return most == 0 ? nil : hours.firstIndex(of: most) }

    init(_ calls: [RelayRecentCall], days count: Int, now: Date = Date(), calendar: Calendar = .current) {
        let today = calendar.startOfDay(for: now)
        days = (0..<count).map { Day(id: $0, date: calendar.date(byAdding: .day, value: $0 - count + 1, to: today) ?? today) }
        for call in calls {
            guard let ago = calendar.dateComponents([.day], from: calendar.startOfDay(for: call.date), to: today).day, ago >= 0, ago < count else { continue }
            days[count - 1 - ago].calls += 1
            if call.isMissed { days[count - 1 - ago].missed += 1 }
            hours[calendar.component(.hour, from: call.date)] += 1
        }
    }
}

// MARK: - The letter of a name

enum NameLetter {
    private static let small: [Character: Character] = Dictionary(uniqueKeysWithValues: zip("ᴀʙᴄᴅᴇғɢʜɪᴊᴋʟᴍɴᴏᴘǫʀꜱᴛᴜᴠᴡʏᴢ", "ABCDEFGHIJKLMNOPQRSTUVWYZ"))
    private static let persian = Array("ابپتثجچحخدذرزژسشصضطظعغفقکگلمنوهی")

    /// Fancy letters become plain ones, Arabic ones Persian.
    static func plain(_ text: String) -> String {
        let simple = text.precomposedStringWithCompatibilityMapping.map { small[$0] ?? $0 }
        return String(simple).folding(options: .diacriticInsensitive, locale: nil)
            .replacingOccurrences(of: "ي", with: "ی").replacingOccurrences(of: "ى", with: "ی").replacingOccurrences(of: "ك", with: "ک")
            .replacingOccurrences(of: "أ", with: "ا").replacingOccurrences(of: "إ", with: "ا").replacingOccurrences(of: "آ", with: "ا").replacingOccurrences(of: "ٱ", with: "ا")
    }

    /// The first real letter, also after a dot, a heart or a number. "#" when there is none.
    static func section(_ name: String) -> String {
        guard let first = plain(name).first(where: \.isLetter) else { return "#" }
        return String(String(first).uppercased().prefix(1))
    }

    /// First letters of the first two words that have one.
    static func initials(_ name: String) -> [String] {
        plain(name).split(whereSeparator: { $0 == " " || $0 == "\u{200C}" }).compactMap { word in word.first(where: \.isLetter).map { String(String($0).uppercased().prefix(1)) } }.prefix(2).map { $0 }
    }

    /// Latin and Persian each in their own order; the script of the chosen language first, "#" last.
    static func order(_ section: String, persianFirst: Bool) -> Int {
        guard let letter = section.first, section != "#" else { return 1_000_000 }
        if let place = persian.firstIndex(of: letter) { return (persianFirst ? 0 : 1000) + place }
        if let code = letter.asciiValue { return (persianFirst ? 1000 : 0) + Int(code) }
        return 10_000 + Int(letter.unicodeScalars.first?.value ?? 0) % 900_000
    }
}
