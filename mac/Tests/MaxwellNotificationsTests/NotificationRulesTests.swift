import XCTest
@testable import MaxwellNotifications

final class NotificationRulesTests: XCTestCase {
    private let gmailPromotion = PhoneNotification(key: "0|com.google.android.gm|1", package: "com.google.android.gm",
                                                   app: "Gmail", channel: "promotions", category: "email",
                                                   title: "Shop", text: "50% off this weekend")
    private var calendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "UTC")!
        return calendar
    }

    func testAPostedEventIsReadFromTheCompanionsJSON() {
        let line = #"{"event":"posted","key":"k","package":"com.example","app":"Example","postTime":5,"title":"Dana","messages":[{"sender":"Dana","text":"Landing at 6","time":4}],"isGroup":true,"actions":[{"index":0,"title":"Reply","reply":true,"contextual":false}],"silent":false}"#
        guard case .posted(let notification) = PhoneEvent.parse(Data(line.utf8)) else {
            return XCTFail("expected a posted notification")
        }
        XCTAssertEqual(notification.bodyText, "Dana: Landing at 6")
        XCTAssertEqual(notification.actions?.first?.reply, true)
    }

    func testOtherEventsAreRead() {
        XCTAssertEqual(PhoneEvent.parse(Data(#"{"event":"removed","key":"k"}"#.utf8)), .removed(key: "k"))
        XCTAssertEqual(PhoneEvent.parse(Data(#"{"event":"snapshot","keys":["a","b"]}"#.utf8)), .snapshot(keys: ["a", "b"]))
        XCTAssertEqual(PhoneEvent.parse(Data(#"{"event":"presence","screenOn":true,"unlocked":false,"walking":true}"#.utf8)),
                       .presence(PhonePresence(screenOn: true, unlocked: false, walking: true)))
        XCTAssertNil(PhoneEvent.parse(Data(#"{"event":"later"}"#.utf8)))
    }

    func testAnEventInChunksComesOutWhole() {
        var assembler = PhoneEvent.Assembler()
        XCTAssertNil(assembler.append(last: false, bytes: Data(#"{"event":"remo"#.utf8)))
        XCTAssertEqual(assembler.append(last: true, bytes: Data(#"ved","key":"k"}"#.utf8)), .removed(key: "k"))
    }

    func testAnAppThatIsOnTheMacIsSkipped() {
        let whatsApp = PhoneNotification(key: "k", package: "com.whatsapp", app: "WhatsApp")
        let decision = NotificationRules.decide(whatsApp, rules: [NotificationRule(outcome: .alwaysSound)],
                                                situation: Situation(macApps: ["com.whatsapp": "WhatsApp"]))
        XCTAssertEqual(decision.delivery, .skip)
    }

    func testTextsAreSkippedOnlyWhileMessagesIsConnected() {
        let text = PhoneNotification(key: "k", package: NotificationRules.messagesPackage, app: "Messages")
        XCTAssertEqual(NotificationRules.decide(text, rules: [], situation: Situation(messagesConnected: true)).delivery, .skip)
        XCTAssertEqual(NotificationRules.decide(text, rules: [], situation: Situation(messagesConnected: false)).delivery, .sound)
    }

    func testTheFirstMatchingRuleWins() {
        let rules = [NotificationRule(outcome: .skip, package: "com.google.android.gm", channel: "promotions"),
                     NotificationRule(outcome: .alwaysSound, package: "com.google.android.gm")]
        let decision = NotificationRules.decide(gmailPromotion, rules: rules, situation: Situation())
        XCTAssertEqual(decision, NotificationDecision(delivery: .skip, reason: "Rule 1: skip"))
    }

    func testAwayMakesEverythingSilentButAlwaysSound() {
        let away = Situation(away: true, awayReason: "the Mac is locked")
        XCTAssertEqual(NotificationRules.decide(gmailPromotion, rules: [], situation: away).delivery, .silent)
        XCTAssertEqual(NotificationRules.decide(gmailPromotion, rules: [NotificationRule(outcome: .sound)], situation: away).delivery, .silent)
        XCTAssertEqual(NotificationRules.decide(gmailPromotion, rules: [NotificationRule(outcome: .alwaysSound)], situation: away).delivery, .sound)
    }

    func testWordsAndTimesMatch() {
        let rule = NotificationRule(outcome: .silent, words: ["OFF"], fromMinute: 22 * 60, toMinute: 8 * 60)
        let lateNight = Date(timeIntervalSince1970: 23 * 3600)
        let noon = Date(timeIntervalSince1970: 12 * 3600)
        XCTAssertTrue(rule.matches(gmailPromotion, away: false, at: lateNight, calendar: calendar))
        XCTAssertFalse(rule.matches(gmailPromotion, away: false, at: noon, calendar: calendar))
    }

    func testASignInCodeIsFound() {
        XCTAssertEqual(SignInCode.find(in: "Your sign-in code is 482 913"), "482913")
        XCTAssertEqual(SignInCode.find(in: "קוד האימות שלך: 5521"), "5521")
        XCTAssertNil(SignInCode.find(in: "Your order 123456 has shipped"))
    }

    func testTheRequestToClaudeNamesTheAppAndTheButtons() {
        var notification = gmailPromotion
        notification.actions = [PhoneNotification.Action(index: 0, title: "Archive", reply: false)]
        let request = ClaudeRequest.text(for: notification, receivedAt: Date(timeIntervalSince1970: 0))
        XCTAssertTrue(request.contains("App: Gmail"))
        XCTAssertTrue(request.contains("Its buttons on the phone: Archive"))
    }

    func testALongReplyStillFitsInOneMessage() {
        let request = NotificationRequest(act: .reply, key: "k", package: "p", text: String(repeating: "\u{1}", count: 100_000))
        XCTAssertLessThan(request.json.count, 65_536)
    }

    func testAnOrderNumberIsNoSignInCode() {
        XCTAssertNil(SignInCode.find(in: "Your order 12345 is shipping"))
        XCTAssertEqual(SignInCode.find(in: "Your PIN is 4821"), "4821")
    }

    func testTheAppGoesUnderTheTitle() {
        var notification = PhoneNotification(key: "k", package: "com.google.android.apps.cloudconsole", app: "Google Cloud",
                                             title: "New error in weesp-ai")
        XCTAssertEqual(notification.headline.title, "New error in weesp-ai")
        XCTAssertEqual(notification.headline.subtitle, "Google Cloud")
        notification.subText = "weesp-ai"
        XCTAssertEqual(notification.headline.subtitle, "Google Cloud · weesp-ai")
        notification.conversation = "Team"
        XCTAssertEqual(notification.headline.subtitle, "Google Cloud · Team")
        notification.title = nil
        XCTAssertEqual(notification.headline.title, "Google Cloud")
        XCTAssertEqual(notification.headline.subtitle, "Team")
        (notification.conversation, notification.subText) = (nil, nil)
        XCTAssertEqual(notification.headline.subtitle, "")
    }
}
