import XCTest

final class ArcRingE2E: XCTestCase {
    let app = XCUIApplication()
    var results: [String] = []

    @discardableResult func sim(_ line: String) -> [String: Any] {
        let fd = socket(AF_INET, SOCK_STREAM, 0); defer { close(fd) }
        var a = sockaddr_in(); a.sin_family = sa_family_t(AF_INET); a.sin_port = in_port_t(47600).bigEndian; a.sin_addr.s_addr = inet_addr("127.0.0.1")
        let ok = withUnsafePointer(to: &a) { $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) } }
        guard ok == 0 else { return [:] }
        let bytes = Array((line + "\n").utf8); _ = write(fd, bytes, bytes.count)
        var data = Data(), buf = [UInt8](repeating: 0, count: 4096)
        while true { let n = read(fd, &buf, buf.count); if n <= 0 { break }; data.append(contentsOf: buf[0..<n]) }
        return (try? JSONSerialization.jsonObject(with: data) as? [String: Any]) ?? [:]
    }
    func check(_ name: String, _ ok: Bool, _ detail: String = "") {
        let line = "E2E \(ok ? "PASS" : "FAIL") \(name) \(detail)"; print(line); results.append(line)
        if !ok { XCTFail(name + " " + detail) }
    }
    func shot(_ name: String) {
        let a = XCTAttachment(screenshot: XCUIScreen.main.screenshot()); a.name = name; a.lifetime = .keepAlways; add(a)
    }
    func until(_ seconds: Double, _ test: () -> Bool) -> Bool {
        let end = Date().addingTimeInterval(seconds)
        repeat { if test() { return true }; Thread.sleep(forTimeInterval: 0.4) } while Date() < end
        return false
    }
    func alerts() {
        let board = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        for _ in 0..<8 {
            var hit = false
            for title in ["Allow", "OK", "Allow While Using App", "Allow Full Access", "Continue"] where board.buttons[title].exists { board.buttons[title].tap(); hit = true; Thread.sleep(forTimeInterval: 1); break }
            if !hit { Thread.sleep(forTimeInterval: 0.7); if !board.alerts.firstMatch.exists { return } }
        }
    }
    func got(_ s: [String: Any]) -> [String] { s["got"] as? [String] ?? [] }
    func number(_ s: [String: Any], _ k: String) -> Double { (s[k] as? NSNumber)?.doubleValue ?? 0 }
    func tab(_ name: String) { let b = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", name)).firstMatch; if b.waitForExistence(timeout: 5) { b.tap() } }

    func press(_ name: String) {                                  // a missing button is a failure, not the end of the test
        let all = app.buttons.matching(NSPredicate(format: "label == %@", name))
        if until(4, { all.allElementsBoundByIndex.contains { $0.isHittable } }), let b = all.allElementsBoundByIndex.first(where: { $0.isHittable }) { b.tap() }
        else { shot("missing-\(name)"); check("button \(name)", false, "not on the screen") }
    }

    /// Apple's call screen: does the call keep ringing, and does Accept reach the SIM phone?
    func testAppleCallScreen() {
        continueAfterFailure = true
        let board = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        app.launch(); Thread.sleep(forTimeInterval: 3); alerts()
        check("connects by itself", until(40) { self.sim("stat")["linked"] as? Bool == true }); Thread.sleep(forTimeInterval: 2); alerts()
        for round in ["open", "background"] {
            if round == "background" { XCUIDevice.shared.press(.home); Thread.sleep(forTimeInterval: 3) }
            sim("ring"); var ended = -1.0; let t0 = Date()
            while Date().timeIntervalSince(t0) < 7 { if got(sim("stat")).contains("call_action:decline") { ended = Date().timeIntervalSince(t0); break }; Thread.sleep(forTimeInterval: 0.3) }
            shot("apple-\(round)")
            print("E2E NOTE apple call screen, app \(round): " + (ended < 0 ? "still ringing after 7 s" : "iOS ended it after \(ended) s") + " buttons: " + board.buttons.allElementsBoundByIndex.prefix(14).map(\.label).joined(separator: ","))
            let accept = board.buttons["Accept"].firstMatch
            if ended < 0, accept.exists { accept.tap(); check("Apple Accept reaches the SIM phone (\(round))", until(8) { self.got(self.sim("stat")).contains("call_action:answer") }); Thread.sleep(forTimeInterval: 5); shot("apple-\(round)-answered") }
            sim("end"); Thread.sleep(forTimeInterval: 4)
        }
    }

    /// Three calls: is there ever a hole in the voice, and when?
    func testVoiceHoles() {
        continueAfterFailure = true
        app.launchEnvironment["ARC_TEST_NO_CALLKIT"] = "1"
        app.launch(); Thread.sleep(forTimeInterval: 3); alerts()
        check("connects by itself", until(40) { self.sim("stat")["linked"] as? Bool == true }); Thread.sleep(forTimeInterval: 2); alerts()
        for call in 1...3 {
            sim("ring"); let answer = app.descendants(matching: .any)["Answer call"].firstMatch
            guard answer.waitForExistence(timeout: 12) else { check("rings \(call)", false); return }
            Thread.sleep(forTimeInterval: 1)
            answer.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.5)).press(forDuration: 0.15, thenDragTo: answer.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.5)))
            Thread.sleep(forTimeInterval: 1); alerts(); Thread.sleep(forTimeInterval: 25)
            let s = sim("stat"), holes = s["gaps"] as? [[Double]] ?? []
            print("E2E NOTE voice call \(call): packets \(number(s, "voice")), [second of the call, length] of each hole: \(holes); the machine itself stood still: \(s["stalls"] ?? "")")
            check("no hole in the voice after the first 3 seconds, call \(call)", number(s, "voice") > 700 && !holes.contains { $0[0] > 3 && $0[1] > 0.3 }, "\(holes)")
            sim("end"); Thread.sleep(forTimeInterval: 5)
        }
    }

    /// With the sample phone: every page to its end, is the last thing above the bar? Then the new pages.
    func testPages() {
        continueAfterFailure = true
        app.launchEnvironment["ARC_TEST_NO_CALLKIT"] = "1"
        app.launch(); Thread.sleep(forTimeInterval: 3); alerts()
        let sample = app.buttons["Look around with a sample"].firstMatch
        if sample.waitForExistence(timeout: 8) { sample.tap() } else { tab("Settings"); app.swipeUp(velocity: .slow); press("Look around with a sample phone") }
        Thread.sleep(forTimeInterval: 2)
        tab("Keypad"); Thread.sleep(forTimeInterval: 1); shot("p0-keypad")
        let bar = app.buttons.matching(NSPredicate(format: "label == %@", "Contacts")).allElementsBoundByIndex.max { $0.frame.minY < $1.frame.minY }!
        print("E2E NOTE bar: top \(bar.frame.minY), bottom \(bar.frame.maxY), screen \(app.frame.height)")
        check("the bar sits low", app.frame.height - bar.frame.maxY <= 24, "\(app.frame.height - bar.frame.maxY) under it")
        func end(_ name: String) {
            for _ in 0..<7 { app.swipeUp(velocity: .fast) }; Thread.sleep(forTimeInterval: 1)
            let top = bar.frame.minY
            var last: CGFloat = 0
            for item in app.staticTexts.allElementsBoundByIndex + app.buttons.allElementsBoundByIndex {
                let f: CGRect = item.frame
                if f.height > 0, f.minX >= 0, f.minY < top - 1 { last = max(last, f.maxY) }
            }
            shot("p-end-" + name); check("last row is above the bar: " + name, last <= top + 1 && last > 100, "last \(last), bar \(top)")
        }
        check("pages have example data", app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Today")).count > 0)
        for name in ["Calls", "Contacts", "Messages", "Settings"] { tab(name); Thread.sleep(forTimeInterval: 1); shot("p-" + name); end(name) }
        tab("Messages"); app.swipeDown(velocity: .fast); app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.32)).tap(); Thread.sleep(forTimeInterval: 1.5); shot("p-conversation"); if app.buttons["Back"].firstMatch.exists { app.buttons["Back"].firstMatch.tap() }
        for (i, name) in ["Emergency numbers", "Calls to return", "Calls and texts in numbers", "Money texts", "Links in texts", "Save as a file"].enumerated() {
            tab("Messages"); tab("Settings"); let row = app.buttons[name].firstMatch
            for _ in 0..<8 where !(row.exists && row.frame.maxY < bar.frame.minY - 10) { app.swipeUp(velocity: .slow) }
            check("page opens: " + name, row.exists && row.isHittable); if row.exists { row.tap() }
            Thread.sleep(forTimeInterval: 1); shot("q\(i)-" + name); check("page has its title: " + name, app.navigationBars.staticTexts[name].firstMatch.exists); end(name)
            if i == 0 {
                for _ in 0..<6 { app.swipeDown(velocity: .fast) }
                let police = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Police")).firstMatch
                check("emergency: police is there", police.exists)
                if police.exists { police.tap(); Thread.sleep(forTimeInterval: 1); shot("q-ask"); check("emergency: asks first", app.buttons["With the SIM phone"].exists && app.buttons["With this iPhone"].exists); if app.buttons["Cancel"].exists { app.buttons["Cancel"].tap() } else { app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.1)).tap() } }
            }
        }
        tab("Keypad"); let today = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Today")).firstMatch
        check("Today is on the keypad page", today.waitForExistence(timeout: 4)); if today.exists { today.tap(); Thread.sleep(forTimeInterval: 1); shot("r-today"); app.swipeUp(); Thread.sleep(forTimeInterval: 1); shot("r-today-2") }
        print("E2E SUMMARY\n" + results.joined(separator: "\n"))
    }

    /// The sample phone in Farsi with a dark look.
    func testFarsi() {
        continueAfterFailure = true
        app.launchEnvironment["ARC_TEST_NO_CALLKIT"] = "1"
        app.launchArguments += ["-AppleLanguages", "(fa)", "-AppleLocale", "fa_IR", "-arcRingLook", "titanium"]
        app.launch(); Thread.sleep(forTimeInterval: 3); alerts()
        let sample = app.buttons["دیدن با گوشی نمونه"].firstMatch
        check("fa: sample starts", sample.waitForExistence(timeout: 10)); if sample.exists { sample.tap() }
        Thread.sleep(forTimeInterval: 2); shot("fa-keypad")
        func at(_ x: Double, _ y: Double) { app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y)).tap(); Thread.sleep(forTimeInterval: 1.5) }
        for (i, x) in [0.9, 0.7, 0.3, 0.1].enumerated() { at(x, 0.945); shot("fa-tab\(i)"); if i == 2 { at(0.5, 0.32); shot("fa-conversation"); at(0.93, 0.10) } }
        let row = app.buttons["شماره‌های اضطراری"].firstMatch
        check("fa: emergency row", row.exists); if row.exists { row.tap(); Thread.sleep(forTimeInterval: 1); shot("fa-emergency") }
        print("E2E SUMMARY\n" + results.joined(separator: "\n"))
    }

    func testCallsAndTexts() {
        continueAfterFailure = true
        app.launchEnvironment["ARC_TEST_NO_CALLKIT"] = "1"
        app.launch(); Thread.sleep(forTimeInterval: 3); alerts()
        check("connects by itself", until(40) { self.sim("stat")["linked"] as? Bool == true })
        Thread.sleep(forTimeInterval: 3); alerts(); shot("01-connected")
        if app.buttons["Later"].exists { app.buttons["Later"].tap() }

        // 1. a text comes in
        sim("sms Hello from the test")
        check("text in: saved and confirmed", until(10) { self.got(self.sim("stat")).contains("sms_received") })
        tab("Messages"); Thread.sleep(forTimeInterval: 1); shot("02-messages")
        let row = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Hello from the test")).firstMatch
        check("text in: shown in the list", row.waitForExistence(timeout: 5)); if row.exists { row.tap() }
        // 2. a text goes out
        let field = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@ AND (elementType == 49 OR elementType == 52)", "Text message")).firstMatch
        if field.waitForExistence(timeout: 5) { field.tap(); field.typeText("Reply 123"); shot("03-typing"); app.buttons["Send"].tap() }
        check("text out: reached the SIM phone", until(10) { self.sim("stat")["text"] as? String == "Reply 123" })
        Thread.sleep(forTimeInterval: 3); shot("04-text-sent")
        if field.exists {
            field.tap(); field.typeText("Later 456"); app.buttons["Send"].press(forDuration: 1.2); Thread.sleep(forTimeInterval: 1); shot("04b-later-menu"); press("In 1 hour"); Thread.sleep(forTimeInterval: 2); shot("04c-waiting")
            check("send later: waits, not sent", sim("stat")["text"] as? String == "Reply 123" && app.buttons["Send now"].firstMatch.exists)
            press("Send now"); check("send later: Send now sends it once", until(10) { self.sim("stat")["text"] as? String == "Later 456" })
        }
        if app.buttons["Back"].firstMatch.exists { app.buttons["Back"].firstMatch.tap() }

        // 3. a call comes in and is answered with the slider
        sim("ring"); let answer = app.descendants(matching: .any)["Answer call"].firstMatch
        check("call in: rings", answer.waitForExistence(timeout: 12)); Thread.sleep(forTimeInterval: 1); shot("05-ringing")
        if answer.exists {
            answer.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.5)).press(forDuration: 0.15, thenDragTo: answer.coordinate(withNormalizedOffset: CGVector(dx: 0.98, dy: 0.5)))
        }
        check("call in: answer reaches the SIM phone", until(8) { self.got(self.sim("stat")).contains("call_action:answer") })
        Thread.sleep(forTimeInterval: 2); alerts(); Thread.sleep(forTimeInterval: 12)
        let s = sim("stat"); shot("06-in-call")
        check("your voice: packets arrive", number(s, "voice") > 200, "packets \(number(s, "voice"))")
        check("your voice: right speed", abs(number(s, "per_second") - 16000) < 800, "\(number(s, "per_second")) a second, longest pause \(number(s, "gapmax")) s, holes \(s["gaps"] ?? "")")
        check("your voice: not silent", number(s, "peak") > 300, "peak \(number(s, "peak")) of 32767")
        // 4. mute
        press("Mute"); check("mute reaches the SIM phone", until(5) { self.got(self.sim("stat")).contains("call_action:mute") }); shot("07-muted")
        press("Mute")
        if let keys = app.buttons.matching(NSPredicate(format: "label == %@", "Keypad")).allElementsBoundByIndex.last(where: { $0.isHittable }) {
            keys.tap(); Thread.sleep(forTimeInterval: 1); if app.buttons["5"].firstMatch.isHittable { app.buttons["5"].firstMatch.tap() }; shot("07b-call-keys")
            check("a key in the call reaches the SIM phone", until(5) { self.got(self.sim("stat")).contains("call_action:dtmf:5") }); press("Hide keypad")
        }
        // 5. caller's voice: the app's own meter
        press("Back to the app"); Thread.sleep(forTimeInterval: 1)
        tab("Settings"); let diag = app.buttons["Call diagnostics"].firstMatch
        for _ in 0..<5 where !diag.isHittable { app.swipeUp() }
        shot("08-settings"); if diag.exists { diag.tap(); Thread.sleep(forTimeInterval: 3) }
        shot("09-diagnostics")
        let texts = app.staticTexts.allElementsBoundByIndex.map(\.label); print("E2E DIAG " + texts.joined(separator: " | "))
        check("caller's voice: moving both ways", texts.contains("Voice is moving in both directions."))
        // 6. link drops in the call, and comes back
        sim("drop"); check("link comes back during a call", until(20) { self.sim("stat")["linked"] as? Bool == true })
        let before = number(sim("stat"), "voice"); Thread.sleep(forTimeInterval: 4)
        check("voice goes on after the drop", number(sim("stat"), "voice") - before > 120)
        sim("wav \(ProcessInfo.processInfo.environment["E2E_WAV"] ?? "/tmp/voice.wav")")
        // 7. the other side hangs up
        sim("end"); Thread.sleep(forTimeInterval: 4); shot("10-ended"); let after = number(sim("stat"), "voice"); Thread.sleep(forTimeInterval: 2)
        check("voice stops after the call", number(sim("stat"), "voice") == after)

        // 8. second call: decline
        sim("ring"); let decline = app.buttons["Decline"].firstMatch
        if decline.waitForExistence(timeout: 12) { decline.tap() }
        check("decline reaches the SIM phone", until(8) { let g = self.got(self.sim("stat")); return g.contains("call_action:decline") || g.contains("call_action:hangup") })
        Thread.sleep(forTimeInterval: 4)
        // 9. app in the background: text and call
        XCUIDevice.shared.press(.home); Thread.sleep(forTimeInterval: 40)
        let held = sim("stat"); check("background 40 s: still connected", held["linked"] as? Bool == true)
        sim("ring"); Thread.sleep(forTimeInterval: 4); shot("11-background-ring"); sim("end")
        app.activate(); Thread.sleep(forTimeInterval: 2)
        // 10. dial
        tab("Keypad"); for k in ["5", "5", "5", "0", "1"] { press(k) }; shot("12-keypad"); press("Call")
        check("dial reaches the SIM phone", until(10) { self.sim("stat")["dialed"] as? String == "55501" }); Thread.sleep(forTimeInterval: 8); shot("13-dialed")
        if app.buttons["End call"].firstMatch.exists { app.buttons["End call"].firstMatch.tap() }
        check("hang-up reaches the SIM phone", until(8) { self.got(self.sim("stat")).contains("call_action:hangup") })
        Thread.sleep(forTimeInterval: 3)
        for (i, t) in ["Calls", "Contacts", "Messages"].enumerated() { tab(t); Thread.sleep(forTimeInterval: 1); shot("\(14 + i)-\(t)") }
        // 11. first words of a long text
        let ad = "Autumn sale at the corner shop this week, everything is cheaper and the coffee is free until Friday evening, come and see us. unsubscribe"
        sim("sms " + ad); Thread.sleep(forTimeInterval: 2); shot("20-long-notice"); tab("Messages"); Thread.sleep(forTimeInterval: 1); shot("21-long-in-list")
        let short = app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH %@ AND label ENDSWITH %@", "Autumn sale", "\u{2026}"))
        check("long text: first words in the list", short.count > 0 || app.buttons.matching(NSPredicate(format: "label CONTAINS %@ AND NOT label CONTAINS %@", "Autumn sale", "unsubscribe")).count > 0)
        let chat = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "Autumn sale")).firstMatch
        if chat.exists {
            chat.tap(); Thread.sleep(forTimeInterval: 1); shot("22-long-closed")
            let more = app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS %@", "Autumn sale")).allElementsBoundByIndex.last
            more?.tap(); Thread.sleep(forTimeInterval: 1); shot("23-long-open")
            press("Back")
        }
        // 12. the new pages
        for (i, name) in ["Emergency numbers", "Calls to return", "Speed dial", "Calls and texts in numbers", "Money texts", "Latest codes", "Links in texts", "Texts to send later", "Saved texts", "Reminders", "Blocked numbers", "Save as a file", "Quick replies", "Quiet times"].enumerated() {
            tab("Messages"); tab("Settings"); let row = app.buttons[name].firstMatch
            for _ in 0..<8 where !(row.exists && row.frame.maxY < app.frame.height - 160) { app.swipeUp(velocity: .slow) }
            check("page opens: " + name, row.exists && row.isHittable)
            if row.exists { row.tap(); Thread.sleep(forTimeInterval: 1); shot("3\(i)-" + name); check("page has its title: " + name, app.navigationBars.staticTexts[name].firstMatch.exists) }
            let back = app.navigationBars.buttons.firstMatch; if back.exists { back.tap() }
        }
        // 13. every look
        func openLook() { tab("Messages"); tab("Settings"); app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", "Look,")).firstMatch.tap(); Thread.sleep(forTimeInterval: 1) }
        for (i, name) in ["Midnight", "Racing Red", "Brushed Silver", "Deep Sea", "Black Cherry", "Champagne", "Emerald Night", "Titanium", "Royal Violet", "Porcelain"].enumerated() {
            openLook()
            let swatch = app.buttons[name].firstMatch
            for _ in 0..<5 where swatch.exists && !(swatch.frame.minX >= 0 && swatch.frame.maxX <= app.frame.width) {
                let y = swatch.frame.midY / app.frame.height, left = swatch.frame.minX < 0
                app.coordinate(withNormalizedOffset: CGVector(dx: left ? 0.25 : 0.75, dy: y)).press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: left ? 0.75 : 0.25, dy: y))); Thread.sleep(forTimeInterval: 0.8)
            }
            if swatch.exists { swatch.tap() }
            Thread.sleep(forTimeInterval: 1); if i == 0 { shot("40-looks") }
            let use = app.buttons["Use this look"].firstMatch
            check("look can be chosen: " + name, use.exists && use.isEnabled)
            if use.exists { use.tap() }
            Thread.sleep(forTimeInterval: 1)
            check("look is on, still on its page: " + name, app.buttons["This is your look"].firstMatch.exists)
            if i == 1 || i == 3 { sim("ring"); Thread.sleep(forTimeInterval: 3); shot("6\(i)-\(name)-ringing"); sim("end"); Thread.sleep(forTimeInterval: 4) }
            for page in ["Keypad", "Calls", "Messages"] where i < 9 { tab(page); Thread.sleep(forTimeInterval: 0.7); shot("5\(i)-\(name)-\(page)") }
        }
        print("E2E SUMMARY\n" + results.joined(separator: "\n"))
    }
}
