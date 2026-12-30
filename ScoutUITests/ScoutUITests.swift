import XCTest

// Drives Scout in the simulator against a fake listener (see README): send, kill mid-reply, background
// mid-reply, New chat during a reply, long + markdown replies, swipe the keyboard away.
// Screenshots go to $SHOTS (default /tmp/scout-shots). Needs the test listener on 127.0.0.1:8091, token "tok",
// fake Claude taking ~8s, answering "Fake answer to: <q>", a long 8-paragraph answer for "long", markdown for "md".
final class ScoutUITests: XCTestCase {
    let app = XCUIApplication()
    let shots = URL(fileURLWithPath: ProcessInfo.processInfo.environment["SHOTS"] ?? "/tmp/scout-shots")
    var n = 0

    override func setUp() {
        continueAfterFailure = true
        try? FileManager.default.createDirectory(at: shots, withIntermediateDirectories: true)
        app.launchArguments = ["-server", "http://127.0.0.1:8091", "-token", "tok", "-speak", "NO"]
    }

    func shot(_ name: String) {
        n += 1
        let png = XCUIScreen.main.screenshot().pngRepresentation
        try? png.write(to: shots.appendingPathComponent(String(format: "%02d-%@.png", n, name)))
        let a = XCTAttachment(data: png, uniformTypeIdentifier: "public.png"); a.name = name; a.lifetime = .keepAlways; add(a)
    }

    func allowAlerts() {
        let sb = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        for _ in 0..<3 where sb.buttons["Allow"].firstMatch.waitForExistence(timeout: 3) { sb.buttons["Allow"].firstMatch.tap(); sleep(1) }
    }

    var field: XCUIElement {
        app.textFields.count > 0 ? app.textFields.firstMatch : app.textViews.firstMatch  // the only input
    }

    func text(_ s: String) -> XCUIElement {
        app.staticTexts.containing(NSPredicate(format: "label CONTAINS %@", s)).firstMatch
    }

    /// Newest match: earlier runs leave older cards/chips in the history.
    func last(_ label: String) -> XCUIElement {
        let q = app.buttons.matching(identifier: label)
        return q.allElementsBoundByIndex.filter(\.isHittable).max { $0.frame.minY < $1.frame.minY } ?? q.firstMatch  // lowest on screen
    }

    func send(_ q: String) {
        field.tap(); field.typeText(q)
        app.buttons["Send"].tap()
    }

    func test1KillMidReply() {
        app.launch(); allowAlerts()
        send("hello there")
        sleep(2); shot("pending")
        XCTAssertFalse(text("No reply received").exists, "pending message shows red 'No reply received.'")
        app.terminate(); app.launch(); sleep(2); shot("relaunched-mid-reply")
        XCTAssertTrue(text("Thinking").exists, "Thinking indicator gone after relaunch")
        XCTAssertTrue(text("Fake answer to: hello there").waitForExistence(timeout: 25), "reply never landed after relaunch")
        shot("reply-after-relaunch")
    }

    func test2BackgroundMidReply() {
        app.launch(); allowAlerts()
        send("background test")
        sleep(1); XCUIDevice.shared.press(.home); sleep(4)
        app.activate(); sleep(1); shot("foreground-mid-reply")
        XCTAssertTrue(text("Fake answer to: background test").waitForExistence(timeout: 25), "reply never landed after background")
        shot("reply-after-background")
    }

    func test3NewChatDuringReply() {
        app.launch(); allowAlerts()
        send("md please")
        sleep(1); app.buttons["New chat"].tap(); sleep(1); shot("new-chat-tapped")
        XCTAssertTrue(text("Battery is at 85%").waitForExistence(timeout: 25), "markdown reply missing or % mangled")
        sleep(3); shot("md-reply")
        let top = text("Battery").frame.minY
        XCTAssertTrue(top > 100 && top < field.frame.minY, "answer did not scroll into view")
        app.buttons["Settings"].tap()
        XCTAssertTrue(text("Conversation: new").waitForExistence(timeout: 3), "in-flight reply restored the old session")
        shot("settings-after-new-chat")
    }

    func test4LongTypingAndReply() {
        app.launch(); allowAlerts()
        field.tap()
        field.typeText("long answer please, and this question is long too so it should wrap onto a second and third line in the box")
        shot("long-typed")
        XCTAssertGreaterThan(field.frame.height, 50, "long typed message does not wrap")
        // With the simulator's hardware keyboard connected (its default) there is no on-screen keyboard to swipe
        // away and iOS keeps the field focused, so only check the swipe when a software keyboard is up.
        let soft = app.keyboards.firstMatch.exists && app.keyboards.firstMatch.frame.minY < app.frame.maxY  // hardware mode parks it off screen
        app.scrollViews["chat"].swipeDown()  // on the chat list, not the middle of the screen (that can be the mic)
        sleep(1); shot("after-swipe-down")
        if soft { XCTAssertEqual(app.keyboards.count, 0, "keyboard can't be swiped away") }
        // Count this run's answer, not "Thinking" gone: older pending rows from other runs can still be in the history.
        let starts = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Paragraph 1'"))
        let before = starts.count
        app.buttons["Send"].tap()
        let done = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in starts.count > before }, object: nil)
        XCTAssertEqual(XCTWaiter().wait(for: [done], timeout: 25), .completed, "reply never landed")
        sleep(2); shot("long-reply")
        let start = starts.element(boundBy: max(starts.count - 1, 0))
        XCTAssertTrue(start.exists && start.frame.minY > 100 && start.frame.minY < field.frame.minY, "long answer's start not in view")
    }

    func test5PhotoAndShare() {
        app.launch(); allowAlerts()
        XCTAssertFalse(app.buttons["Share answer"].exists && text("Thinking").exists, "share button on a pending reply")
        app.buttons["Send photos"].tap()
        let photo = app.images.matching(NSPredicate(format: "label BEGINSWITH 'Photo'")).firstMatch
        XCTAssertTrue(photo.waitForExistence(timeout: 15), "photo picker shows no photos"); shot("picker")
        photo.tap()
        if app.buttons["Add"].waitForExistence(timeout: 3) { app.buttons["Add"].tap() }
        XCTAssertTrue(text("1 photo attached").waitForExistence(timeout: 10), "picked photo not attached"); shot("attached")
        send("what is this")
        XCTAssertTrue(app.buttons["Send photos"].exists)
        XCTAssertTrue(text("attached 1 photo").waitForExistence(timeout: 30), "Mac never got the photo"); shot("photo-reply")
        XCTAssertTrue(text("📷").exists, "sent message doesn't show the photo marker")
        let share = app.buttons.matching(identifier: "Share answer").element(boundBy: app.buttons.matching(identifier: "Share answer").count - 1)
        XCTAssertTrue(share.exists, "no share button on the answer")
        share.tap(); sleep(2); shot("share-sheet")
        XCTAssertTrue(app.otherElements["ActivityListView"].waitForExistence(timeout: 5) || app.buttons["Copy"].exists, "share sheet didn't open")
    }

    func test6QuestionChips() {
        app.launch(); allowAlerts()
        let tag = "r\(Int.random(in: 1000...9999))"  // older runs leave their questions and chips in the history
        send("test question \(tag)")
        XCTAssertTrue(text("Which day works? \(tag)").waitForExistence(timeout: 30), "question never landed")
        let chip = app.buttons["Friday \(tag)"]
        XCTAssertTrue(chip.waitForExistence(timeout: 3) && app.buttons["Tomorrow \(tag)"].exists, "no option chips"); shot("question-chips")
        sleep(1)  // let the landing scroll finish
        chip.tap()
        XCTAssertTrue(text("Fake answer to: Friday \(tag)").waitForExistence(timeout: 30), "tapped chip wasn't sent")
        let other = app.buttons["Tomorrow \(tag)"]
        XCTAssertFalse(other.exists && other.isEnabled, "old chips still tappable after answering"); shot("chip-answered")
        send("test open question \(tag)")
        XCTAssertTrue(text("What should the email say? \(tag)").waitForExistence(timeout: 30), "open question never landed")
        sleep(1)
        // ponytail: send() already focused the field, so this only proves focus wasn't lost, not that the app set it.
        XCTAssertEqual(field.value(forKey: "hasKeyboardFocus") as? Bool, true, "open question left the text box unfocused"); shot("open-question")
    }

    func test7ConfirmDoItAndCancel() {
        app.launch(); allowAlerts()
        let tag = "r\(Int.random(in: 1000...9999))", tag2 = "r\(Int.random(in: 1000...9999))"
        // This run's card (older runs can leave live cards higher up in the history).
        func card(_ t: String) -> XCUIElement {
            app.otherElements.matching(identifier: "confirm-card").containing(NSPredicate(format: "label CONTAINS %@", t)).firstMatch
        }
        send("test confirm \(tag)")
        XCTAssertTrue(card(tag).buttons["Do it"].waitForExistence(timeout: 30), "no confirm card"); shot("confirm-card")
        XCTAssertTrue(card(tag).staticTexts["What it'll do"].exists, "confirm card missing 'What it'll do' label")
        XCTAssertTrue(card(tag).staticTexts.containing(NSPredicate(format: "label CONTAINS %@", "Email the notes to Sam")).firstMatch.exists,
                      "confirm card missing full task instruction")
        sleep(1)  // let the landing scroll finish: a tap mid-scroll only stops the scroll
        card(tag).buttons["Do it"].tap()
        XCTAssertTrue(text("Thinking").waitForExistence(timeout: 3), "no Thinking state after Do it")
        XCTAssertTrue(text("✓ Email Sam the meeting notes \(tag)").waitForExistence(timeout: 3), "no ✓ exchange")
        XCTAssertTrue(text("Done: Email the notes to Sam").waitForExistence(timeout: 30), "confirmed task's result missing")
        sleep(4)  // a poll after the reply must not add a duplicate of the ✅ row
        XCTAssertEqual(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "✓ Email Sam the meeting notes \(tag)")).count, 1,
                       "confirmed exchange duplicated by sync")
        XCTAssertFalse(card(tag).buttons["Do it"].exists, "card still tappable after Do it")
        XCTAssertTrue(card(tag).staticTexts["Done"].exists, "card not marked Done"); shot("confirm-done")
        send("test confirm \(tag2)")
        XCTAssertTrue(card(tag2).buttons["Cancel"].waitForExistence(timeout: 30), "no second confirm card")
        sleep(1)
        card(tag2).buttons["Cancel"].tap()
        XCTAssertTrue(card(tag2).staticTexts["Cancelled"].waitForExistence(timeout: 3), "card not marked cancelled")
        XCTAssertFalse(card(tag2).buttons["Do it"].exists); shot("confirm-cancelled")
        app.terminate(); app.launch()
        XCTAssertTrue(card(tag2).staticTexts["Cancelled"].waitForExistence(timeout: 5), "card state not persisted")
        XCTAssertFalse(card(tag2).buttons["Do it"].exists, "card state not persisted")
    }

    func test8OfflineFallback() {
        app.launchArguments = ["-server", "http://100.64.0.250:8090", "-token", "tok", "-speak", "NO"]
        app.launch(); allowAlerts()
        send("what is a haiku")
        // The meta label only appears once the phone has answered (not while Thinking).
        let answered = text("on-phone model"), unavailable = text("Apple Intelligence isn't available")
        let either = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in answered.exists || unavailable.exists }, object: nil)
        XCTAssertEqual(XCTWaiter().wait(for: [either], timeout: 80), .completed, "no offline answer or unavailable message")
        sleep(1); shot("offline")
        print("OFFLINE PATH:", answered.exists ? "on-phone model answered" : "Apple Intelligence unavailable")
        XCTAssertFalse(text("didn't answer in time").exists || text("on-phone model failed").exists, "on-phone model errored")
        XCTAssertFalse(text("Can't reach the Mac").exists, "fell back to the old error instead of the phone")
    }
}

// Ad-hoc driver so Claude can tap through the app itself: ./drive.sh steps.txt (one step per line).
//   tap <label>   type <text>   focus   enter   wait <text>   see <text>   gone <label>   shot <name>   sleep <s>   home   open   relaunch   swipe up|down
final class Drive: XCTestCase {
    func testDrive() throws {
        let path = ProcessInfo.processInfo.environment["DRIVE"] ?? "/tmp/scout-drive.txt"
        let steps = try String(contentsOfFile: path, encoding: .utf8).split(separator: "\n").map(String.init)
        let t = ScoutUITests(); let app = t.app
        app.launchArguments = ["-server", "http://127.0.0.1:8091", "-token", "tok", "-speak", "NO"]
        app.launch(); t.allowAlerts()
        for step in steps where !step.trimmingCharacters(in: .whitespaces).isEmpty && !step.hasPrefix("#") {
            let parts = step.split(separator: " ", maxSplits: 1).map(String.init)
            let (cmd, arg) = (parts[0], parts.count > 1 ? parts[1] : "")
            switch cmd {
            case "tap":
                let b = app.buttons[arg].firstMatch
                (b.waitForExistence(timeout: 5) ? b : t.text(arg)).tap()
            case "type": t.field.tap(); t.field.typeText(arg)
            case "focus": t.field.tap()
            case "enter": t.field.typeText("\n")
            case "wait": XCTAssertTrue(t.text(arg).waitForExistence(timeout: 30), "never saw: \(arg)")
            case "see": XCTAssertTrue(app.buttons[arg].exists || t.text(arg).exists, "not on screen: \(arg)")
            case "gone": XCTAssertFalse(app.buttons[arg].exists || t.text(arg).exists, "still on screen: \(arg)")
            case "shot":
                let png = XCUIScreen.main.screenshot().pngRepresentation
                try? FileManager.default.createDirectory(at: t.shots, withIntermediateDirectories: true)
                try? png.write(to: t.shots.appendingPathComponent("drive-\(arg).png"))
            case "sleep": sleep(UInt32(arg) ?? 1)
            case "home": XCUIDevice.shared.press(.home)
            case "open": app.activate()
            case "relaunch": app.terminate(); app.launch()
            case "swipe": arg == "up" ? app.scrollViews["chat"].swipeUp() : app.scrollViews["chat"].swipeDown()
            default: XCTFail("unknown step: \(step)")
            }
        }
    }
}
