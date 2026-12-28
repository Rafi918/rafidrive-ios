import XCTest
@testable import RafiDriveCore

final class EndpointValidatorTests: XCTestCase {
    func testHTTPSPublicHostAllowed() {
        XCTAssertTrue(EndpointValidator.isAllowedServerURL("https://example.com"))
    }

    func testHTTPPrivateIPv4Allowed() {
        XCTAssertTrue(EndpointValidator.isAllowedServerURL("http://192.168.0.110:8787"))
        XCTAssertTrue(EndpointValidator.isAllowedServerURL("http://10.7.0.1"))
        XCTAssertTrue(EndpointValidator.isPrivateHost("127.0.0.1"))
    }

    func testCompactMapSpoofRejected() {
        XCTAssertFalse(EndpointValidator.isPrivateHost("192.168.0.1.evil.com"))
        XCTAssertFalse(EndpointValidator.isAllowedServerURL("http://192.168.0.1.evil.com"))
        XCTAssertFalse(EndpointValidator.isPrivateHost("10.0.0.1.attacker"))
        XCTAssertFalse(EndpointValidator.isAllowedServerURL("http://192.168.evil.com"))
        XCTAssertFalse(EndpointValidator.isPrivateHost("fcbarcelona.com"))
    }

    func testMalformedNumericRejected() {
        XCTAssertFalse(EndpointValidator.isPrivateHost("192.168.0.999"))
        XCTAssertFalse(EndpointValidator.isPrivateHost("192.168.0"))
        XCTAssertFalse(EndpointValidator.isNumericHost("192.168.0.1.5"))
    }

    func testIPv6Masks() {
        XCTAssertTrue(EndpointValidator.isPrivateHost("::1"))
        XCTAssertTrue(EndpointValidator.isPrivateHost("[fd12:3456:789a::1]"))
        XCTAssertFalse(EndpointValidator.isPrivateHost("fe80::1"))
        XCTAssertTrue(EndpointValidator.isPrivateHost("fe80::1", allowLinkLocal: true))
        XCTAssertFalse(EndpointValidator.isPrivateHost("2001:db8::1"))
    }

    func testLocalDNSIsNotAutomaticallyPrivate() {
        XCTAssertFalse(EndpointValidator.isPrivateHost("kali.local"))
        XCTAssertTrue(EndpointValidator.isPrivateHost("localhost"))
    }
}

final class ConfirmationTests: XCTestCase {
    func testPayRequiresAmountAndRecipient() {
        let action = AuthorizedAction(
            kind: .pay, recipient: "علي", content: nil,
            amount: 5000, currency: "IQD")
        XCTAssertFalse(ControlConfirmationLogic.matchesExplicitCommand(
            action, command: "ادفع لعلي"))
        XCTAssertTrue(ControlConfirmationLogic.matchesExplicitCommand(
            action, command: "ادفع لعلي ٥٠٠٠ دينار"))
        XCTAssertFalse(ControlConfirmationLogic.matchesExplicitCommand(
            action, command: "ادفع لعلي ٢٠٠٠ دينار"))
    }

    func testRecipientAloneDoesNotApprovePay() {
        let action = AuthorizedAction(
            kind: .pay, recipient: "علي", content: "فاتورة",
            amount: nil, currency: nil)
        XCTAssertFalse(ControlConfirmationLogic.matchesExplicitCommand(
            action, command: "ادفع لعلي فاتورة"))
    }

    func testIraqiNegationRejects() {
        let action = AuthorizedAction(
            kind: .delete, recipient: "الصور", content: "الصور القديمة",
            amount: nil, currency: nil)
        XCTAssertFalse(ControlConfirmationLogic.matchesExplicitCommand(
            action, command: "لا تحذف الصور القديمة"))
        XCTAssertFalse(ControlConfirmationLogic.matchesExplicitCommand(
            action, command: "مو احذف الصور القديمة"))
    }

    func testSendRequiresRecipientAndText() {
        let action = AuthorizedAction(
            kind: .send, recipient: "07701234567", content: "موعدنا الساعة 8",
            amount: nil, currency: nil)
        XCTAssertTrue(ControlConfirmationLogic.matchesExplicitCommand(
            action, command: "دز 07701234567 موعدنا الساعة 8"))
        XCTAssertFalse(ControlConfirmationLogic.matchesExplicitCommand(
            action, command: "دز 07701234567"))
    }
}

final class RoutingTests: XCTestCase {
    func testEntityMentionsAreNotLocalCommands() {
        XCTAssertTrue(ControlRouting.isCompound("خابر 07701234567 وافتح يوتيوب")
                      || ControlRouting.isCompound("اتصل 07701234567 وافتح يوتيوب"))
        XCTAssertFalse(ControlRouting.isStopCommand("وقف الفيديو"))
        XCTAssertTrue(ControlRouting.isStopCommand("انتهى"))
        XCTAssertTrue(ControlRouting.isCancel("رافي الغي"))
        XCTAssertTrue(ControlRouting.isConfirm("أكيد"))
        XCTAssertTrue(ControlRouting.isConfirm("اي نعم"))
        XCTAssertTrue(ControlRouting.isDeny("لا شكراً"))
        XCTAssertTrue(ControlRouting.isDeny("لا أكّد"))
    }

    func testAttachedConjunctionCompounds() {
        XCTAssertTrue(ControlRouting.isCompound("افتح يوتيوب وافتح واتساب"))
        XCTAssertTrue(ControlRouting.isCompound("اتصل 07701234567 ودز رسالة"))
        XCTAssertTrue(ControlRouting.isCompound("انسخ Hello وانسخ World"))
        XCTAssertTrue(ControlRouting.isCompound("ابحث مطاعم ومن بعدها افتح خرائط"))
        XCTAssertTrue(ControlRouting.isCompound("افتح سفاري عقبها افتح واتساب"))
        XCTAssertTrue(ControlRouting.isCompound("شغل يوتيوب بعد ما تخلص افتح واتساب"))
    }

    func testWakeWordPreservesPayload() {
        XCTAssertEqual(ControlRouting.stripWakeWord("يا رافي انسخ A/B-42", wakeWord: "رافي"),
                       "انسخ A/B-42")
        XCTAssertEqual(ControlRouting.stripWakeWord("رافي", wakeWord: "رافي"), "")
        XCTAssertNil(ControlRouting.stripWakeWord("افتح يوتيوب", wakeWord: "رافي"))
    }

    func testClipboardKeepsRawPayload() {
        let parsed = ParsedUtterance.parse("يا رافي انسخ A/B-42")
        XCTAssertTrue(parsed.raw.contains("A/B-42"))
        XCTAssertEqual(
            ControlRouting.stripWakeWord(parsed.raw, wakeWord: "رافي"),
            "انسخ A/B-42")
    }
}

final class MacroMatcherTests: XCTestCase {
    func testExactWinsOverFuzzy() {
        let candidates = [
            MacroMatcher.Candidate(phrase: "افتح حساب", risky: false, parameterized: false),
            MacroMatcher.Candidate(phrase: "افتح حسابي", risky: false, parameterized: false),
        ]
        XCTAssertEqual(MacroMatcher.match(utterance: "افتح حسابي", candidates: candidates)?.phrase,
                       "افتح حسابي")
    }

    func testTieIsRejected() {
        let candidates = [
            MacroMatcher.Candidate(phrase: "وضع السيارة", risky: false, parameterized: false),
            MacroMatcher.Candidate(phrase: "وضع السياره", risky: false, parameterized: false),
        ]
        XCTAssertNil(MacroMatcher.match(utterance: "وضع السيار", candidates: candidates))
    }

    func testRiskyMacrosDoNotFuzzyMatch() {
        let candidates = [
            MacroMatcher.Candidate(phrase: "احذف الصور", risky: true, parameterized: false),
        ]
        XCTAssertNil(MacroMatcher.match(utterance: "احذف الصورر", candidates: candidates))
        XCTAssertEqual(MacroMatcher.match(utterance: "احذف الصور", candidates: candidates)?.phrase,
                       "احذف الصور")
    }
}

final class UploadAndNameTests: XCTestCase {
    func testHashMustMatchWhenPresent() {
        XCTAssertFalse(UploadVerification.isConfirmed(
            hash: "abc", existsOnServer: false,
            files: [("photo.jpg", "cam", 12, true)],
            itemName: "photo.jpg", itemFolder: "cam", itemSize: 12))
        XCTAssertTrue(UploadVerification.isConfirmed(
            hash: "abc", existsOnServer: true,
            files: [], itemName: "photo.jpg", itemFolder: "cam", itemSize: 12))
    }

    func testNameAndSizeAloneNeverConfirmHashedFile() {
        XCTAssertFalse(UploadVerification.isConfirmed(
            hash: "abc", existsOnServer: false,
            files: [("photo.jpg", "cam", 12, true)],
            itemName: "photo.jpg", itemFolder: "cam", itemSize: 12))
    }

    func testDownloadSanitizer() {
        XCTAssertEqual(FileNameSafety.sanitizedDownloadName(".."), "ملف")
        XCTAssertEqual(FileNameSafety.sanitizedDownloadName("a/b"), "a-b")
        XCTAssertNil(FileNameSafety.archiveEntryComponents("../etc/passwd"))
        XCTAssertNil(FileNameSafety.archiveEntryComponents("/abs"))
        XCTAssertEqual(FileNameSafety.archiveEntryComponents("ok/file.txt"), ["ok", "file.txt"])
    }

    func testLivePhotoManifestRequiresEveryResource() {
        var manifest = BackupManifest(
            assetID: "a", expectedResources: ["photo", "video"], verifiedResources: [])
        manifest.markVerified("photo")
        XCTAssertFalse(manifest.isComplete)
        manifest.markVerified("video")
        XCTAssertTrue(manifest.isComplete)
        manifest.markPending("video")
        XCTAssertFalse(manifest.isComplete)
    }
}

final class ControlProfileTests: XCTestCase {
    func testVoiceSwitching() {
        XCTAssertEqual(ControlProfilePolicy.profile(fromVoice: "وضع القيادة"), .driving)
        XCTAssertEqual(ControlProfilePolicy.profile(fromVoice: "وضع صامت"), .silent)
        XCTAssertEqual(ControlProfilePolicy.profile(fromVoice: "وضع حذر"), .cautious)
        XCTAssertNil(ControlProfilePolicy.profile(fromVoice: "افتح يوتيوب"))
    }

    func testHighRiskAlwaysConfirms() {
        XCTAssertTrue(ControlProfilePolicy.shouldConfirm(command: "احذف الصور", profile: .driving))
        XCTAssertTrue(ControlProfilePolicy.shouldConfirm(command: "ادفع لعلي ٥٠٠٠", profile: .silent))
        XCTAssertFalse(ControlProfilePolicy.shouldCountdown(command: "احذف الصور", profile: .driving))
    }

    func testMediumRiskCountdownUnlessCautious() {
        XCTAssertTrue(ControlProfilePolicy.shouldCountdown(command: "دز رسالة لعلي", profile: .driving))
        XCTAssertTrue(ControlProfilePolicy.shouldCountdown(command: "انشر المنشور", profile: .silent))
        XCTAssertFalse(ControlProfilePolicy.shouldCountdown(command: "دز رسالة لعلي", profile: .cautious))
        XCTAssertTrue(ControlProfilePolicy.shouldConfirm(command: "دز رسالة لعلي", profile: .cautious))
    }

    func testCountdownCancelBeatsProceed() {
        XCTAssertEqual(CountdownPolicy.decide(cancelled: true, elapsed: 3), .cancelled)
        XCTAssertEqual(CountdownPolicy.decide(cancelled: false, elapsed: 3), .proceed)
        XCTAssertNil(CountdownPolicy.decide(cancelled: false, elapsed: 1))
    }

    func testSpeculativeWarmupDebounce() {
        var gate = SpeculativeWarmupGate(minimumInterval: 1.5)
        let now = Date()
        XCTAssertFalse(gate.shouldFire(partial: "افتح", now: now))
        XCTAssertTrue(gate.shouldFire(partial: "رتبلي الصور حسب التاريخ", now: now))
        XCTAssertFalse(gate.shouldFire(partial: "رتبلي الصور حسب التاريخ اليوم", now: now.addingTimeInterval(0.2)))
        XCTAssertFalse(gate.shouldFire(partial: "الغي", now: now.addingTimeInterval(2)))
    }

    func testSteerDetectionAndPayload() {
        XCTAssertEqual(ControlProfilePolicy.steer(from: "تراجع"), .undo)
        XCTAssertEqual(ControlProfilePolicy.steer(from: "لا، افتح الثاني"), .replace("افتح الثاني"))
        let body = ControlCommandPayload.body(
            sessionID: "s", source: "steer", text: "افتح الثاني",
            commandID: "id-1", steer: true, previousCommand: "افتح الأول")
        XCTAssertEqual(body["steer"] as? Bool, true)
        XCTAssertEqual(body["previous_command"] as? String, "افتح الأول")
        XCTAssertEqual(body["text"] as? String, "افتح الثاني")
    }

    func testRichResponseDecodesOptionalAndSnakeCase() throws {
        let empty = try JSONDecoder().decode(ControlRichResponse.self, from: Data("{}".utf8))
        XCTAssertNil(empty.confidence)
        XCTAssertNil(empty.suggestedFollowups)
        let json = """
        {"confidence":0.82,"screen_digest":"الشاشة الرئيسية","step_count":3,
         "needs_clarification":true,"suggested_followups":["افتح الثاني","تراجع"]}
        """.data(using: .utf8)!
        let rich = try JSONDecoder().decode(ControlRichResponse.self, from: json)
        XCTAssertEqual(rich.confidence, 0.82)
        XCTAssertEqual(rich.screenDigest, "الشاشة الرئيسية")
        XCTAssertEqual(rich.stepCount, 3)
        XCTAssertEqual(rich.needsClarification, true)
        XCTAssertEqual(rich.suggestedFollowups, ["افتح الثاني", "تراجع"])
    }
}
