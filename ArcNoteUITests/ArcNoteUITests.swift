import CoreImage
import Vision
import CryptoKit
import XCTest
import os

enum UITestAPIConfiguration {
    static var baseURL: String {
        baseURLOrFail(in: ProcessInfo.processInfo.environment)
    }

    static func baseURL(in environment: [String: String]) -> String {
        baseURLOrFail(in: environment)
    }

    static func resolveBaseURL(
        in environment: [String: String]
    ) throws -> String {
        try APIBaseURLResolver.resolve(
            processEnvironment: environment,
            compiledEnvironment: APIEnvironment.local.rawValue
        ).baseURL.absoluteString
    }

    private static func baseURLOrFail(
        in environment: [String: String]
    ) -> String {
        do {
            return try resolveBaseURL(in: environment)
        } catch {
            preconditionFailure("Invalid UI test API configuration: \(error)")
        }
    }
}

@MainActor
final class ArcNoteUITests: XCTestCase {
    private var app: XCUIApplication!
    private var sparkSessionScope: String!
    private static var cachedSmokeSession: SmokeSession?

    private var sparkSeedCardID: String {
        ProcessInfo.processInfo.environment["CHORAI_UI_TEST_SPARK_CARD_ID"]
            ?? "ast_cs_art_88ba36bc8dea"
    }

    override func setUp() async throws {
        try await super.setUp()
        continueAfterFailure = false
        app = XCUIApplication()
        sparkSessionScope = "\(name).\(UUID().uuidString)"
    }

    private func launchShareHost() {
        app.launchArguments = ["--dev-preview", "--ui-test-share-inbox"]
        app.launchEnvironment["CHORAI_UI_TEST_SHARE_HOST"] = UUID().uuidString
        app.launch()
        XCTAssertTrue(app.buttons["Send text"].waitForExistence(timeout: 12))
    }

    private func openCapture(in host: XCUIApplication) {
        let candidate = host.descendants(matching: .any).matching(NSPredicate(format: "label == 'Chorai'")).firstMatch
        if !candidate.waitForExistence(timeout: 3) {
            let more = host.cells.matching(NSPredicate(format: "label IN %@", ["More", "更多"])).firstMatch
            if more.exists { more.tap() }
        }
        XCTAssertTrue(candidate.waitForExistence(timeout: 5))
        candidate.tap()
        let save = host.buttons["capture.save"]
        XCTAssertTrue(save.waitForExistence(timeout: 8))
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "enabled == true"), object: save
        )], timeout: 8), .completed)
    }

    private func launchVoice(_ scenario: String) throws {
        guard #available(iOS 26, *) else { throw XCTSkip("SpeechAnalyzer requires iOS 26") }
        app.launchArguments.append("--ui-test-card-editor-shell")
        app.launchEnvironment["CHORAI_CARD_EDITOR_FIXTURE_MODE"] = "voice-" + scenario
        app.launch()
        tap("note.voice")
    }

    func testVoiceCreateResumesAfterAppTerminationWithServerReceiptHeld() throws {
        guard #available(iOS 26.0, *), let file = ProcessInfo.processInfo.environment["CHORAI_UI_TEST_RESTART_FIXTURE"] else {
            throw XCTSkip("Requires an isolated local session and a dedicated iOS 26 simulator")
        }
        struct Fixture: Decodable {
            let api_base_url: String
            let login: Login
            struct Login: Decodable { let data: Payload }
            struct Payload: Decodable { let token: String; let user: Actor }
            struct Actor: Decodable { let id: String }
        }
        let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: URL(fileURLWithPath: file)))
        let upstream = try XCTUnwrap(URL(string: fixture.api_base_url))
        guard let port = upstream.port, fixture.api_base_url == "http://127.0.0.1:\(port)" else {
            return XCTFail("Expected a loopback API")
        }
        let actor = fixture.login.data.user.id
        let token = fixture.login.data.token
        let marker = "Relaunch idea"
        let proxy = try OrdinaryGoProxy(upstreamOrigin: fixture.api_base_url)
        let temp = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { app.terminate(); proxy.stop(); try? FileManager.default.removeItem(at: temp) }
        let journal = try OrdinaryFixtureJournal(directory: temp, actor: actor, origin: fixture.api_base_url)
        proxy.captureCreation(journal, token: token, expectedContent: marker)
        proxy.holdCapturedCreateReceipt()
        app.launchArguments = ["--ui-test-voice-restart"]
        let session = SmokeSession(token: token, actorId: actor, email: "restart@example.invalid", username: "Restart")
        try launchOrdinary(session, through: proxy)
        waitForSessionPhase("verified", timeout: 30)
        openOrdinaryLibrary()
        tap("note.voice")
        tap("voice.stop")
        waitFor("cardEditorContent")
        let localID = app.descendants(matching: .any)["note.created-card-id"]
        XCTAssertTrue(localID.waitForExistence(timeout: 20), "restart local identity")
        let local = localID.label
        let held = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in proxy.hasHeldResponse }, object: nil)
        if XCTWaiter.wait(for: [held], timeout: 20) != .completed {
            if proxy.mutations.contains(where: { $0.path == "/api/cards" && $0.receipt != nil }) {
                XCTFail("restart capture missed")
            } else { XCTFail("restart no receipt") }
            return
        }
        XCTAssertNotNil(try journal.snapshot().asset)
        app.terminate()
        XCTAssertEqual(app.state, .notRunning)
        proxy.release()
        app.launch()
        waitForSessionPhase("verified", timeout: 30)
        openOrdinaryLibrary()
        let replayed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            proxy.mutations.filter { $0.method == "POST" && $0.path == "/api/cards" && $0.receipt != nil }.count >= 2
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [replayed], timeout: 30), .completed, "restart no replay")
        let originalRow = waitFor("card.home." + local, timeout: 20)
        XCTAssertEqual(app.staticTexts.matching(NSPredicate(format: "label == %@", marker)).count, 1, "restart duplicate or missing")
        originalRow.tap()
        waitFor("cardEditorContent")
        XCTAssertTrue(app.staticTexts["Synced"].waitForExistence(timeout: 15), "restart confirmation")
        let attempts = proxy.mutations.filter { $0.path == "/api/cards" && $0.method == "POST" }
        XCTAssertEqual(attempts.count, 2)
        XCTAssertTrue(OrdinaryGoProxy.sameFrozenRequest(attempts))
        XCTAssertTrue(attempts.allSatisfy { $0.initialIsPublic == false && $0.status == 201 && $0.key == $0.receipt })
    }

    func testVoiceNoteDeliversOneEditableOfflineDraft() throws {
        try launchVoice("normal")
        tap("voice.stop")
        waitFor("cardEditorContent")
        waitForLabel("voice.local-check", expected: "One private draft")
        if app.keyboards.firstMatch.waitForExistence(timeout: 2) { dismissCardEditorKeyboardWithVerticalDrag() }
        appendToCardEditorParagraph(" More", after: "Friday proposal")
        waitForLabel("voice.local-check", expected: "Edited private draft")
    }

    func testVoiceDownloadCancelAndInterruption() throws {
        try launchVoice("download")
        tap("voice.download")
        XCTAssertTrue(waitForButton("voice.stop").exists)
        app.buttons.matching(identifier: "voice.cancel").firstMatch.tap()
        XCTAssertTrue(waitForButton("note.voice").exists)
        XCTAssertFalse(app.descendants(matching: .any)["cardEditorContent"].exists)
        app.terminate()
        try launchVoice("interrupted")
        tap("voice.stop")
        XCTAssertTrue(waitFor("voice.notice").exists)
        tap("voice.use")
        waitForLabel("voice.local-check", expected: "One private draft")
    }

    func testVoiceRetryKeepsAnInterruptedFragmentOutOfTheNextTake() throws {
        try launchVoice("retry")
        tap("voice.stop")
        waitForLabel("voice.notice", expected: "Recording stopped. The last words may be missing.")
        tap("voice.retry")
        tap("voice.stop")
        waitForLabel("voice.notice", expected: "No speech was recognized.")
        XCTAssertTrue(waitForButton("voice.use").exists)
        XCTAssertFalse(app.descendants(matching: .any)["cardEditorContent"].exists)
        tap("voice.retry")
        tap("voice.stop")
        waitFor("cardEditorContent")
        waitForLabel("voice.local-check", expected: "One private draft")
    }

    func testVoiceTypingFallbackAndSilenceNeverCreateEmptyNotes() throws {
        for scenario in ["unavailable", "denied", "silence"] {
            try launchVoice(scenario)
            if scenario == "silence" { tap("voice.stop") }
            XCTAssertTrue(waitFor("voice.notice").exists)
            tap("voice.type")
            waitFor("cardEditorContent")
            waitForLabel("voice.local-check", expected: "No saved draft")
            app.terminate()
        }
    }

    func testShareExtensionCancelAndPrivateCapture() {
        launchShareHost()
        app.buttons["Send text"].tap()
        openCapture(in: app)
        app.buttons["Cancel"].firstMatch.tap()
        let close = app.buttons["header.closeButton"]
        if close.waitForExistence(timeout: 3) { close.tap() }
        XCTAssertTrue(app.buttons["Send text"].waitForExistence(timeout: 8))
        app.buttons["Read shares"].tap()
        XCTAssertTrue(app.staticTexts["Received 0"].waitForExistence(timeout: 3))
        app.buttons["Send both"].tap()
        openCapture(in: app)
        let thought = app.descendants(matching: .any)["capture.thought"].firstMatch
        XCTAssertTrue(thought.waitForExistence(timeout: 6))
        thought.tap()
        thought.typeText("Friday proposal")
        app.buttons["capture.save"].tap()
        XCTAssertTrue(app.buttons["Read shares"].waitForExistence(timeout: 8))
        app.buttons["Read shares"].tap()
        XCTAssertTrue(app.staticTexts["Received 1"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["Shared idea verified"].exists)
        app.buttons["Finish"].tap()
    }

    func testSafariShareToChorai() throws {
        guard let text = ProcessInfo.processInfo.environment["CHORAI_UI_TEST_SAFARI_SOURCE"],
              let url = URL(string: text), url.scheme == "http", url.host == "127.0.0.1",
              url.port != nil else { throw XCTSkip("Local Safari page required") }
        launchShareHost()
        let safari = XCUIApplication(bundleIdentifier: "com.apple.mobilesafari")
        guard #available(iOS 16.4, *) else { throw XCTSkip("Safari launch requires iOS 16.4") }
        safari.open(url)
        for label in ["Continue", "Not Now", "Done"] where safari.buttons[label].waitForExistence(timeout: 1) {
            safari.buttons[label].tap()
        }
        XCTAssertTrue(safari.webViews.staticTexts["Chorai local reading"].waitForExistence(timeout: 10))
        let closeTip = safari.buttons["xmark.circle.fill"].firstMatch
        if closeTip.exists { closeTip.tap() }
        let share = safari.buttons.matching(NSPredicate(format: "label IN %@", ["Share", "共享", "分享"])).firstMatch
        if !share.exists {
            safari.buttons.matching(NSPredicate(format: "label IN %@", ["More", "更多"])).firstMatch.tap()
        }
        XCTAssertTrue(share.waitForExistence(timeout: 4))
        share.tap()
        openCapture(in: safari)
        safari.buttons["capture.save"].tap()
        XCTAssertTrue(safari.buttons["capture.save"].waitForNonExistence(timeout: 6))
        app.activate()
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 5))
        XCTAssertTrue(app.staticTexts["Received 1"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.staticTexts["Safari link verified"].exists)
        app.buttons["Finish"].tap()
    }

    func testLocalPreviewNavigatesRealTabsWithoutSignIn() {
        app.launchArguments.append("--dev-preview")
        app.launch()
        XCTAssertTrue(app.staticTexts["local-preview.indicator"].waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["welcome.login"].exists)
        for title in ["Library", "Chat", "Curator"] {
            let tab = app.tabBars.buttons[title]
            XCTAssertTrue(tab.waitForExistence(timeout: 5))
            tab.tap()
            XCTAssertTrue(tab.isSelected, "The system tab should expose its selected state")
        }
    }

    func testNativeReformGridReaderAndHomeKeepRealNavigation() {
        app.launchArguments.append("--dev-preview")
        app.launch()
        XCTAssertTrue(app.staticTexts["local-preview.indicator"].waitForExistence(timeout: 10))
        captureVisual("fidelity-explore-deck")
        let mode = app.buttons["explore.browse-mode"]
        XCTAssertTrue(mode.waitForExistence(timeout: 5))
        mode.tap()
        let card = app.buttons["explore.grid.card.preview-field-note"]
        XCTAssertTrue(card.waitForExistence(timeout: 8))
        XCTAssertTrue(card.isHittable)
        let previewReady = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label CONTAINS %@", "Attention is a kind of generosity."),
            object: card
        )
        XCTAssertEqual(XCTWaiter.wait(for: [previewReady], timeout: 5), .completed)
        let gridShot = XCTAttachment(screenshot: app.screenshot())
        gridShot.name = "Native reform Grid"
        gridShot.lifetime = .keepAlways
        add(gridShot)
        card.tap()
        XCTAssertTrue(app.otherElements["screen.detail.content"].waitForExistence(timeout: 8)
            || app.staticTexts["screen.detail.loaded"].exists)
        XCTAssertFalse(app.tabBars.buttons["Curator"].isHittable, "The reader uses the full destination height")
        let detailShot = XCTAttachment(screenshot: app.screenshot())
        detailShot.name = "Native reform reader"
        detailShot.lifetime = .keepAlways
        add(detailShot)
        let ending = app.staticTexts["The things we notice become the things we care about."]
        XCTAssertTrue(ending.waitForExistence(timeout: 5), "The full note includes its final paragraph")
        for _ in 0..<3 where !ending.isHittable { app.scrollViews.firstMatch.swipeUp() }
        XCTAssertTrue(ending.isHittable, "The reader must let a user reach the final paragraph")
        XCTAssertLessThanOrEqual(ending.frame.maxY, app.webViews.firstMatch.frame.maxY + 1,
            "HTML measurement must not clip the bottom of the last paragraph")
        app.navigationBars["Note"].buttons.firstMatch.tap()
        XCTAssertTrue(card.waitForExistence(timeout: 5), "Reader returns to the same Grid")
        XCTAssertEqual(mode.value as? String, "Grid")
        app.tabBars.buttons["Library"].tap()
        XCTAssertTrue(app.buttons["note.create"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.navigationBars["Library"].exists)
        XCTAssertTrue(app.buttons["note.create"].label.contains("New note"))
        let homeShot = XCTAttachment(screenshot: app.screenshot())
        homeShot.name = "Native reform Home"
        homeShot.lifetime = .keepAlways
        add(homeShot)
        app.tabBars.buttons["Curator"].tap()
        XCTAssertTrue(card.waitForExistence(timeout: 5))
        XCTAssertEqual(mode.value as? String, "Grid", "Changing tabs preserves browsing mode")
    }

    func testNativeExploreFixedSummaryAndHistoryKeepTheOriginalCard() {
        app.launchArguments.append("--dev-preview")
        app.launch()
        let first = waitForButton("flow.card.preview-field-note")
        let frame = app.otherElements["flow.card.surface.preview-field-note"].frame
        XCTAssertGreaterThan(frame.height, app.windows.firstMatch.frame.height * 0.6)
        XCTAssertGreaterThan(frame.width, app.windows.firstMatch.frame.width * 0.85)
        XCTAssertFalse(app.buttons["flow.previous"].exists)
        XCTAssertFalse(app.staticTexts["← Skip · Collect →"].exists)
        captureVisual("remediation-explore-summary")
        let start = first.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        start.press(forDuration: 0.05, thenDragTo: start.withOffset(CGVector(dx: 30, dy: 0)))
        XCTAssertFalse(app.staticTexts["screen.detail.loaded"].exists, "Canceled drag must not open a note")
        XCTAssertTrue(first.exists)
        first.swipeLeft()
        let second = waitForButton("flow.card.preview-field-note-1")
        let nextFrame = app.otherElements["flow.card.surface.preview-field-note-1"].frame
        XCTAssertEqual(frame.height, nextFrame.height, accuracy: 1)
        XCTAssertEqual(frame.minY, nextFrame.minY, accuracy: 1)
        XCTAssertTrue(app.buttons["flow.favorite.preview-field-note-1"].isHittable)
        XCTAssertFalse(app.scrollViews["flow.deck.scroll"].exists)
        captureVisual("remediation-explore-long-summary")
        second.tap()
        XCTAssertTrue(app.staticTexts["screen.detail.loaded"].waitForExistence(timeout: 8))
        XCTAssertFalse(app.tabBars.buttons["Curator"].isHittable)
        captureVisual("remediation-reader-document")
        app.navigationBars["Note"].buttons.firstMatch.tap()
        XCTAssertTrue(second.waitForExistence(timeout: 5))
        waitForButton("flow.history").tap()
        waitForButton("flow.history.item.preview-field-note").tap()
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        waitForButton("flow.resume").tap()
        XCTAssertTrue(second.waitForExistence(timeout: 5))
    }

    func testNativeExploreSearchMenuOpensTheSelectedResult() {
        app.launchArguments.append("--dev-preview")
        app.launch()
        waitForButton("explore.search.open").tap()
        let input = app.textFields["explore.search.input"]
        XCTAssertTrue(input.waitForExistence(timeout: 10))
        input.tap()
        input.typeText("field note\n")

        waitForButton("explore.search.next").tap()
        let cardID = "preview-field-note-1"
        waitForButton("explore.search.menu.\(cardID)").tap()
        waitForButton("View").tap()
        XCTAssertEqual(waitFor("screen.detail.loaded-card-id").label, cardID)
    }

    func testNativeReviewSortUsesSystemMenuWithoutExpandingThePage() {
        app.launchArguments.append("--dev-preview")
        app.launch()
        XCTAssertTrue(app.staticTexts["local-preview.indicator"].waitForExistence(timeout: 10))
        app.tabBars.buttons["Library"].tap()
        let filter = waitForButton("home.filter")
        let bodyY = waitFor("home.card.body.preview-note").frame.minY
        filter.tap()
        for option in ["Latest Edited", "Latest Added", "Rarity-High Low", "Rarity-Low High"] {
            XCTAssertTrue(waitForButton("home.sort.\(option)").isHittable)
        }
        captureVisual("review-home-sort-menu")
        waitForButton("home.sort.Latest Added").tap()
        XCTAssertEqual(filter.value as? String, "Latest added")
        XCTAssertEqual(waitFor("home.card.body.preview-note").frame.minY, bodyY, accuracy: 1,
                       "Sorting must not expand an extra row of filter pills")
        waitFor("home.card.body.preview-note").tap()
        waitForButton("cardEditorLeadingAction").tap()
        XCTAssertEqual(waitForButton("home.filter").value as? String, "Latest added",
                       "Returning from an editor must preserve the chosen ordering")
        filter.tap()
        waitForButton("home.sort.Latest Edited").tap()
        XCTAssertEqual(filter.value as? String, "Latest edited")
    }

    func testNativeReviewHomeSpacingAndFullPageDraft() {
        app.launchArguments.append("--dev-preview")
        app.launch()
        XCTAssertTrue(app.staticTexts["local-preview.indicator"].waitForExistence(timeout: 10))
        app.tabBars.buttons["Library"].tap()
        let body = waitFor("home.card.body.preview-note")
        let tags = waitFor("home.card.tags.preview-note")
        XCTAssertEqual(tags.frame.minY - body.frame.maxY, 13, accuracy: 2,
                       "The action hit area must not expand the approved body-to-tags spacing")
        let menu = waitForButton("home.card.menu.preview-note")
        XCTAssertGreaterThanOrEqual(menu.frame.height, 44)
        XCTAssertTrue(menu.isHittable)
        captureVisual("review-home-spacing")
        waitForButton("note.create").tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10))
        captureVisual("review-editor-keyboard")
        dismissCardEditorKeyboardWithVerticalDrag()
        waitForMissing("cardEditorFormattingBar")
        let content = waitFor("cardEditorContent")
        captureVisual("review-editor-after-keyboard-dismiss")
        XCTAssertFalse(app.tabBars.buttons["Library"].isHittable,
                       "A new draft is a full editor destination, including with its keyboard closed")
        XCTAssertGreaterThan(content.frame.height, app.windows.firstMatch.frame.height * 0.55)
        let tools = waitForButton("cardEditorTools")
        XCTAssertGreaterThan(tools.frame.midX, app.windows.firstMatch.frame.width * 0.8)
        XCTAssertGreaterThan(waitFor("cardEditorTagsRow").frame.minY,
                             app.windows.firstMatch.frame.height * 0.77)
        captureVisual("review-editor-empty")
        waitFor("cardEditorBodyWebView").coordinate(
            withNormalizedOffset: CGVector(dx: 0.5, dy: 0.82)
        ).tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5),
                      "The lower blank page must be a real tappable writing surface")
        waitForButton("cardEditorLeadingAction").tap()
        XCTAssertTrue(waitForButton("note.create").isHittable,
                      "Closing an unchanged blank draft restores Home without a save")
        waitForButton("note.create").tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10))
        dismissCardEditorKeyboardWithVerticalDrag()
        waitForButton("cardEditorTools").tap()
        captureVisual("review-editor-tools")
        waitForButton("cardEditorToolsFormat").tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        XCTAssertTrue(waitFor("cardEditorFormattingBar").exists)
        app.typeText("A little room for a thought.")
        dismissCardEditorKeyboardWithVerticalDrag()
        waitForMissing("cardEditorFormattingBar")
        XCTAssertGreaterThan(waitFor("cardEditorContent").frame.height,
                             app.windows.firstMatch.frame.height * 0.55,
                             "Typing must not shrink a new full-page draft back into a small card")
        captureVisual("review-editor-typed")
        waitForButton("cardEditorTools").tap()
        waitForButton("cardEditorToolsAddTag").tap()
        waitFor("cardEditorTagInput").typeText("review\n")
        waitForMissing("cardEditorTagInput")
        let addedTag = waitForButton("cardEditorTag.review")
        addedTag.tap()
        XCTAssertTrue(addedTag.exists, "Opening tag actions must not silently remove a tag")
        waitForButton("cardEditorTagRemove.review").tap()
        waitForMissing("cardEditorTag.review")
    }

    func testNativeFidelityHomeMenuOpensRealUnboxedEditor() throws {
        let server = try RecentNotesServer(libraryFixture: .activeNote)
        defer { app.terminate(); server.stop() }
        app.launchEnvironment[APIEnvironment.overrideEnvironmentKey] = try server.start()
        app.launchEnvironment["CHORAI_UI_TEST"] = "1"
        app.launchEnvironment["CHORAI_UI_TEST_AUTH_TOKEN"] = server.token
        app.launchEnvironment["CHORAI_UI_TEST_ACTOR_ID"] = server.actorID
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["Library"].waitForExistence(timeout: 15))
        app.tabBars.buttons["Library"].tap()
        XCTAssertTrue(app.navigationBars["Library"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["note.create"].label.contains("New note"))
        let noteMenu = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "home.card.menu.")).firstMatch
        XCTAssertTrue(noteMenu.waitForExistence(timeout: 10))
        let noteIdentifier = String(noteMenu.identifier.dropFirst("home.card.menu.".count))
        noteMenu.tap()
        let menuShot = XCTAttachment(screenshot: app.screenshot())
        menuShot.name = "Fidelity native Home menu"
        menuShot.lifetime = .keepAlways
        add(menuShot)
        tapFirstHittableButton(label: "Edit")
        let back = waitForButton("cardEditorLeadingAction")
        XCTAssertTrue(waitFor("cardEditorBodyWebView").exists)
        assertRenderedEditorParagraph("Recent field note 22")
        XCTAssertTrue(app.staticTexts["Note"].exists)
        let editorShot = XCTAttachment(screenshot: app.screenshot())
        editorShot.name = "Fidelity real editor"
        editorShot.lifetime = .keepAlways
        add(editorShot)
        captureVisual("review-editor-existing")
        XCTAssertEqual(back.label, "Close note", "Opening an unchanged note must not request a save")
        back.tap()
        XCTAssertTrue(app.buttons["note.create"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.tabBars.buttons["Library"].isHittable)
        waitFor("home.card.body.\(noteIdentifier)").tap()
        let directBack = waitForButton("cardEditorLeadingAction")
        assertRenderedEditorParagraph("Recent field note 22")
        XCTAssertFalse(app.tabBars.buttons["Library"].isHittable,
                       "Opening an existing note directly must also cover the browsing tab bar")
        directBack.tap()
        XCTAssertTrue(waitForButton("note.create").isHittable)
        XCTAssertTrue(app.tabBars.buttons["Library"].isHittable)
    }

    func testPrivateShareRecoversLinkWhenImageIsUnavailableAndNeverPublishes() throws {
        let server = try RecentNotesServer(libraryFixture: .activeNote)
        defer { app.terminate(); server.stop() }
        app.launchEnvironment = [APIEnvironment.overrideEnvironmentKey: try server.start(), "CHORAI_UI_TEST": "1",
            "CHORAI_UI_TEST_AUTH_TOKEN": server.token, "CHORAI_UI_TEST_ACTOR_ID": server.actorID]
        app.launch()
        openOrdinaryLibrary()
        let menu = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "home.card.menu.local-note:")).firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout: 20))
        menu.tap()
        XCTAssertTrue(waitForButton("popup-menu.item.link").label.contains("Link notes"))
        XCTAssertTrue(waitForButton("popup-menu.item.public").label.contains("Visibility"))
        captureVisual("owner-actions")
        tap("popup-menu.item.share")
        waitForButton("share-card.retry")
        XCTAssertFalse(app.buttons["share-card.link"].exists)
        server.allowShareDetail()
        tap("share-card.retry")
        let copy = waitForButton("share-card.link")
        XCTAssertEqual(copy.label, "Copy link for myself")
        XCTAssertTrue(waitForButton("share-card.retry").isEnabled)
        captureVisual("owner-share")
        copy.tap()
        waitForLabel("share-card.link", expected: "Link copied")
        tapButton("share-card.close")
        menu.tap()
        XCTAssertTrue(waitForButton("popup-menu.item.public").label.contains("Visibility"))
        XCTAssertEqual(server.visibilityPostCount, 0)
    }

    func testLibraryPrivacyRecoversLostReceiptInReopenedEditor() throws {
        continueAfterFailure = false
        let server = try RecentNotesServer(libraryFixture: .activeNote)
        defer { app.terminate(); server.stop() }
        app.launchEnvironment = [APIEnvironment.overrideEnvironmentKey: try server.start(), "CHORAI_UI_TEST": "1",
            "CHORAI_UI_TEST_AUTH_TOKEN": server.token, "CHORAI_UI_TEST_ACTOR_ID": server.actorID]
        app.launch()
        openOrdinaryLibrary()
        let menu = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "home.card.menu.local-note:")).firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout: 20))
        let local = String(menu.identifier.dropFirst("home.card.menu.".count))
        menu.tap()
        tap("popup-menu.item.public")
        audienceAction("Make Public").tap()
        XCTAssertEqual(XCTWaiter.wait(for: [server.privacyCommitLost], timeout: 10), .completed)
        app.terminate()
        app.launch()
        openOrdinaryLibrary()
        tap("home.card.body." + local)
        waitForEnabledButton("cardEditorPrivacyButton").tap()
        audienceAction("Retry previous change").tap()
        let replayed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in server.replayedPrivacyExactly }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [replayed], timeout: 10), .completed)
        waitForLabel("cardEditorPrivacyButton", expected: "Make Public")
        waitForEnabledButton("cardEditorPrivacyButton").tap()
        XCTAssertTrue(audienceAction("Make Private").exists)
        XCTAssertFalse(app.buttons["Retry previous change"].exists)
    }

    private func audienceAction(_ title: String, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        let button = app.sheets["Note audience"].buttons[title]
        XCTAssertTrue(button.waitForExistence(timeout: 10), "Missing audience dialog action " + title, file: file, line: line)
        return button
    }

    private func openPrivacyFixture(_ server: RecentNotesServer, origin: String? = nil) throws {
        app.launchEnvironment = [APIEnvironment.overrideEnvironmentKey: try origin ?? server.start(), "CHORAI_UI_TEST": "1",
            "CHORAI_UI_TEST_AUTH_TOKEN": server.token, "CHORAI_UI_TEST_ACTOR_ID": server.actorID]
        app.launch()
        openOrdinaryLibrary()
    }

    func testHomeReusesEmptyCollectionsAcrossSegmentsAndTabs() throws {
        let server = try RecentNotesServer(libraryFixture: .activeNote)
        defer { app.terminate(); server.stop() }
        try openPrivacyFixture(server)
        let note = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "home.card.menu.local-note:")).firstMatch
        XCTAssertTrue(note.waitForExistence(timeout: 15))
        let empty = app.staticTexts["No favorites yet"]
        let segments = app.segmentedControls.buttons
        segments["Collections"].tap()
        XCTAssertTrue(empty.waitForExistence(timeout: 5))
        XCTAssertEqual(server.favoritesReadCount, 1)
        for tab in ["tab.flow", "tab.chat"] {
            tapButton(tab)
            openOrdinaryLibrary()
            XCTAssertTrue(segments["Collections"].isSelected)
            XCTAssertTrue(empty.exists)
            segments["My Notes"].tap()
            XCTAssertTrue(note.isHittable)
            XCTAssertFalse(app.otherElements["home.list.loading"].exists)
            segments["Collections"].tap()
            XCTAssertTrue(empty.exists)
        }
        XCTAssertEqual(server.favoritesReadCount, 1)
        captureVisual("home-cached-empty")
    }

    func testCollectionsFollowsConfirmedSavesWhileListIsUnavailable() throws {
        continueAfterFailure = false
        let server = try RecentNotesServer(libraryFixture: .collections)
        defer { app.terminate(); server.stop() }
        try openPrivacyFixture(server)
        app.segmentedControls.buttons["Collections"].tap()
        let empty = app.staticTexts["No favorites yet"]
        XCTAssertTrue(empty.waitForExistence(timeout: 10))
        server.failFavoritesReads(true)
        tapButton("tab.flow")
        let save = "flow.favorite.ast_saved_22"
        waitForEnabledButton(save).tap()
        waitForAccessibilityValue(save, expected: "true")
        XCTAssertEqual(server.savedCount, 1)
        openOrdinaryLibrary()
        let row = app.buttons["home.card.menu.ast_saved_22"]
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        XCTAssertFalse(empty.exists)
        XCTAssertFalse(app.buttons["home.collections.retry"].exists)
        XCTAssertEqual(server.favoritesReadCount, 1, "A confirmed card already supplies its preview")
        captureVisual("home-saved-during-outage")
        waitForEnabledButton("Remove from collection").tap()
        XCTAssertTrue(empty.waitForExistence(timeout: 5))
        XCTAssertFalse(row.exists)
        XCTAssertEqual(server.savedCount, 0)
        XCTAssertEqual(server.favoritesReadCount, 1, "A complete collection can remove a row locally")
        tapButton("tab.flow")
        waitForAccessibilityValue(save, expected: "false")
    }

    func testCollectionsRetriesFirstReadAndKeepsRowsThroughFailedPull() throws {
        continueAfterFailure = false
        let server = try RecentNotesServer(libraryFixture: .collections)
        defer { app.terminate(); server.stop() }
        server.setFavoriteCount(1)
        server.failFavoritesReads(true)
        try openPrivacyFixture(server)
        app.segmentedControls.buttons["Collections"].tap()
        let retry = waitForEnabledButton("home.collections.retry")
        XCTAssertFalse(app.staticTexts["No favorites yet"].exists)
        server.failFavoritesReads(false)
        retry.tap()
        let row = app.buttons["home.card.menu.ast_saved_22"]
        XCTAssertTrue(row.waitForExistence(timeout: 5))
        let reads = server.favoritesReadCount
        server.failFavoritesReads(true)
        // A short flick can release before the native refresh control arms.
        let start = app.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.40))
        let end = app.coordinate(withNormalizedOffset: CGVector(dx: 0.45, dy: 0.85))
        start.press(forDuration: 0.1, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.4)
        let attempted = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in server.favoritesReadCount > reads }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [attempted], timeout: 5), .completed)
        XCTAssertTrue(row.isHittable)
        XCTAssertFalse(retry.exists)
        XCTAssertFalse(app.alerts.firstMatch.exists)
        captureVisual("home-cached-after-failed-pull")
    }

    func testHomeKeepsIndependentScrollPositions() throws {
        let server = try RecentNotesServer()
        defer { app.terminate(); server.stop() }
        server.setFavoriteCount(18)
        try openPrivacyFixture(server)
        func visibleRow(_ prefix: String) throws -> (button: XCUIElement, y: CGFloat) {
            let menus = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "home.card.menu." + prefix))
            let row = try XCTUnwrap(menus.allElementsBoundByIndex.first(where: { $0.isHittable }))
            return (app.buttons[row.identifier], row.frame.midY)
        }
        let segments = app.segmentedControls.buttons
        let note = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "home.card.menu.local-note:")).firstMatch
        XCTAssertTrue(note.waitForExistence(timeout: 15))
        let firstNote = app.buttons[note.identifier]
        let subtitleY = app.staticTexts["Your thinking, in progress."].frame.midY
        app.swipeUp()
        XCTAssertFalse(firstNote.isHittable)
        let notesAnchor = try visibleRow("local-note:")
        segments["Collections"].tap()
        let firstFavorite = app.buttons["home.card.menu.ast_saved_22"]
        XCTAssertTrue(firstFavorite.waitForExistence(timeout: 5))
        XCTAssertEqual(app.staticTexts["Ideas worth returning to."].frame.midY, subtitleY, accuracy: 2)
        XCTAssertFalse(app.buttons["home.filter"].exists)
        app.swipeUp()
        app.swipeUp()
        XCTAssertFalse(firstFavorite.isHittable)
        let savedAnchor = try visibleRow("ast_saved_")
        captureVisual("home-before-switch-collections")
        segments["My Notes"].tap()
        XCTAssertTrue(note.waitForExistence(timeout: 5))
        XCTAssertFalse(firstNote.isHittable)
        XCTAssertEqual(notesAnchor.button.frame.midY, notesAnchor.y, accuracy: 5)
        captureVisual("home-restored-notes")
        segments["Collections"].tap()
        XCTAssertFalse(firstFavorite.isHittable)
        XCTAssertEqual(savedAnchor.button.frame.midY, savedAnchor.y, accuracy: 5, "Collections moved after switching segments")
        tapButton("tab.flow")
        openOrdinaryLibrary()
        XCTAssertTrue(segments["Collections"].isSelected)
        XCTAssertFalse(firstFavorite.isHittable)
        XCTAssertEqual(savedAnchor.button.frame.midY, savedAnchor.y, accuracy: 5, "Collections moved after switching tabs")
        XCTAssertEqual(server.favoritesReadCount, 1)
        captureVisual("home-restored-collections")
    }

    func testLibraryPinAndUnpinRoundTripKeepsItsLocalRow() throws {
        continueAfterFailure = false
        let server = try RecentNotesServer(libraryFixture: .activeNote)
        defer { app.terminate(); server.stop() }
        try openPrivacyFixture(server)
        let row = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "home.card.menu.local-note:")).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 15))
        let menu = app.buttons[row.identifier]
        for (index, action) in ["pin", "unpin"].enumerated() {
            waitForEnabledButton(menu.identifier).tap()
            tap("popup-menu.item." + action)
            let received = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in server.receivedPins.count > index }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [received], timeout: 10), .completed)
            XCTAssertEqual(server.receivedPins[index], (index == 0 ? "POST" : "DELETE") + " /api/cards/ast_22/pin")
            waitForMissing("card-action.progress")
        }
        menu.tap()
        XCTAssertTrue(waitForButton("popup-menu.item.pin").exists)
    }

    func testLibraryPinRejectsWrongAssetAndWrongState() throws {
        continueAfterFailure = false
        let server = try RecentNotesServer(libraryFixture: .activeNote)
        defer { app.terminate(); server.stop() }
        try openPrivacyFixture(server)
        let menu = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "home.card.menu.local-note:")).firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout: 15))
        for reply in [RecentNotesServer.PinReply.wrongAsset, .wrongState] {
            server.replyToPin(with: reply)
            menu.tap()
            tap("popup-menu.item.pin")
            let alert = app.alerts["Couldn’t update this note"]
            XCTAssertTrue(alert.waitForExistence(timeout: 10))
            alert.buttons["Cancel"].tap()
        }
        XCTAssertEqual(server.receivedPins, Array(repeating: "POST /api/cards/ast_22/pin", count: 2))
        menu.tap()
        XCTAssertTrue(waitForButton("popup-menu.item.pin").exists)
    }

    func testEditorWaitsForInitialOwnerReadWhenTapped() throws {
        continueAfterFailure = false
        let server = try RecentNotesServer(libraryFixture: .activeNote)
        defer { app.terminate(); server.stop() }
        server.holdOwnerRead()
        try openPrivacyFixture(server)
        app.staticTexts["Recent field note 22"].firstMatch.tap()
        XCTAssertEqual(XCTWaiter.wait(for: [server.ownerRead], timeout: 10), .completed)
        waitForEnabledButton("cardEditorPrivacyButton").tap()
        server.releaseOwnerRead()
        XCTAssertTrue(audienceAction("Make Public").isHittable)
        XCTAssertTrue(audienceAction("Make Private").isHittable)
        XCTAssertFalse(app.alerts.firstMatch.exists)
        XCTAssertEqual(server.ownerReads, 1)
    }

    func testEditorRefreshesExternalPublicationWhileOpen() throws {
        continueAfterFailure = false
        let server = try RecentNotesServer(libraryFixture: .activeNote)
        defer { app.terminate(); server.stop() }
        try openPrivacyFixture(server)
        app.staticTexts["Recent field note 22"].firstMatch.tap()
        XCTAssertEqual(XCTWaiter.wait(for: [server.ownerRead], timeout: 10), .completed)
        waitForLabel("cardEditorPrivacyButton", expected: "Make Public")
        server.publishElsewhere()
        XCUIDevice.shared.press(.home)
        app.activate()
        let detail = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in server.singleReads.contains("ast_22") }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [detail], timeout: 20), .completed)
        waitForLabel("cardEditorPrivacyButton", expected: "Make Private", timeout: 15)
        XCTAssertEqual(app.buttons["cardEditorPrivacyButton"].value as? String, "Public")
    }

    func testReplayedCreateShowsUnresolvedAudienceUntilOwnerReadRecovers() throws {
        continueAfterFailure = false
        let server = try RecentNotesServer(libraryFixture: .lostCreate)
        defer { app.terminate(); server.stop() }
        let marker = "Audience" + UUID().uuidString
        server.expectPrivateCreate(marker)
        let upstream = try server.start()
        let proxy = try OrdinaryGoProxy(upstreamOrigin: upstream)
        defer { proxy.stop() }
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let journal = try OrdinaryFixtureJournal(directory: directory, actor: server.actorID, origin: upstream)
        proxy.captureCreation(journal, token: server.token, expectedContent: marker + "\n")
        try openPrivacyFixture(server, origin: proxy.start())
        tap("note.create")
        XCTAssertFalse(waitForButton("cardEditorPrivacyButton").isEnabled)
        pasteFixtureMarker(marker)
        XCTAssertEqual(XCTWaiter.wait(for: [server.createLost], timeout: 20), .completed)
        XCTAssertEqual(XCTWaiter.wait(for: [server.ownerRead], timeout: 40), .completed)
        XCTAssertEqual(try OrdinaryFixtureJournal(reopening: journal.file).snapshot().asset, "ast_23")
        waitForLabel("cardEditorPrivacyButton", expected: "Check note audience")
        let button = app.buttons["cardEditorPrivacyButton"]
        XCTAssertEqual(button.value as? String, "Unknown")
        server.restoreCreatedPolicy()
        button.tap()
        XCTAssertTrue(app.staticTexts["Current audience: Private"].waitForExistence(timeout: 10))
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.04, dy: 0.52)).tap()
        XCTAssertFalse(app.sheets["Note audience"].exists)
        waitForLabel("cardEditorPrivacyButton", expected: "Make Public")
        XCTAssertEqual(button.value as? String, "Private")
    }

    func testMalformedStaleAndSuccessfulOwnerReadRetainFrozenPrivacyCommand() throws {
        continueAfterFailure = false
        let server = try RecentNotesServer(libraryFixture: .malformedStale)
        defer { app.terminate(); server.stop() }
        try openPrivacyFixture(server)
        app.staticTexts["Recent field note 22"].firstMatch.tap()
        waitForEnabledButton("cardEditorPrivacyButton").tap()
        audienceAction("Make Public").tap()
        XCTAssertEqual(XCTWaiter.wait(for: [server.privacyCommitLost], timeout: 10), .completed)
        XCTAssertTrue(app.staticTexts["The audience change could not be verified."].waitForExistence(timeout: 10))
        app.terminate()
        app.launch()
        openOrdinaryLibrary()
        app.staticTexts["Recent field note 22"].firstMatch.tap()
        waitForEnabledButton("cardEditorPrivacyButton").tap()
        XCTAssertTrue(app.staticTexts["Current audience: Private"].waitForExistence(timeout: 10))
        audienceAction("Retry previous change").tap()
        let replay = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in server.replayedPrivacyExactly }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [replay], timeout: 10), .completed)
    }

    func testRemoteOnlyProfilePrivacyRequiresNewDecisionAfterStalePolicy() throws {
        continueAfterFailure = false
        let server = try RecentNotesServer(libraryFixture: .activeNote, actorID: "act_my_profile_fixture", token: "my-profile-fixture-token")
        defer { app.terminate(); server.stop() }
        app.launchArguments += ["--ui-test-my-profile-actions", "--ui-test-profile-policy"]
        app.launchEnvironment[APIEnvironment.overrideEnvironmentKey] = try server.start()
        app.launchEnvironment["CHORAI_UI_TEST"] = "1"
        app.launch()
        let menu = waitForEnabledButton("profile.card.menu.my-profile-actions-fixture", timeout: 30)
        menu.tap()
        tap("popup-menu.item.private")
        XCTAssertTrue(app.staticTexts["Current audience: Workspace"].waitForExistence(timeout: 10))
        audienceAction("Make Public").tap()
        let alert = app.alerts.firstMatch
        XCTAssertTrue(alert.waitForExistence(timeout: 10))
        alert.buttons.firstMatch.tap()
        menu.tap()
        tap("popup-menu.item.private")
        XCTAssertTrue(app.staticTexts["Current audience: Workspace"].waitForExistence(timeout: 10))
        audienceAction("Make Private").tap()
        let changed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in server.confirmedFreshProfileDecision }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 10), .completed)
        menu.tap()
        XCTAssertTrue(waitForButton("popup-menu.item.public").exists)
    }

    func testHomeRemovalKeepsLocalTrashWhenSyncIsUnavailable() throws {
        let server = try RecentNotesServer(libraryFixture: .activeNote)
        defer { app.terminate(); server.stop() }
        app.launchEnvironment[APIEnvironment.overrideEnvironmentKey] = try server.start()
        app.launchEnvironment["CHORAI_UI_TEST"] = "1"
        app.launchEnvironment["CHORAI_UI_TEST_AUTH_TOKEN"] = server.token
        app.launchEnvironment["CHORAI_UI_TEST_ACTOR_ID"] = server.actorID
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["Library"].waitForExistence(timeout: 15))
        app.tabBars.buttons["Library"].tap()
        let menu = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@", "home.card.menu.local-note:")).firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout: 15))
        let localID = String(menu.identifier.dropFirst("home.card.menu.".count))
        menu.tap()
        tapFirstHittableButton(label: "Remove")
        app.buttons.matching(identifier: "card-action.remove.confirm").firstMatch.tap()
        waitForMissing("home.card.menu.\(localID)")
        XCTAssertFalse(exists("card-action.retry", timeout: 1))
        tapButton("side-menu.open")
        app.buttons["Trash"].tap()
        waitForTrashCardVisible(localID)
        captureVisual("home-removal-retained-in-local-trash")
    }

    func testExploreRetryActionRemainsReadable() throws {
        // The authenticated loopback server deliberately has no feed route.
        let server = try RecentNotesServer(libraryFixture: .activeNote)
        defer { app.terminate(); server.stop() }
        app.launchEnvironment[APIEnvironment.overrideEnvironmentKey] = try server.start()
        app.launchEnvironment["CHORAI_UI_TEST"] = "1"
        app.launchEnvironment["CHORAI_UI_TEST_AUTH_TOKEN"] = server.token
        app.launchEnvironment["CHORAI_UI_TEST_ACTOR_ID"] = server.actorID
        app.launch()
        waitFor("screen.flow.error", timeout: 20)
        let text = try renderedTextFrame(containing: "Retry")
        XCTAssertTrue(app.windows.firstMatch.frame.contains(text),
                      "The recovery action's rendered title must be readable")
        captureVisual("explore-readable-retry")
    }

    func testNativeReviewExistingShortNoteUsesFullWritingPage() {
        launchCardEditorFixture(mode: "legacy-html")
        let body = waitFor("cardEditorBodyWebView")
        XCTAssertGreaterThan(body.frame.height, app.windows.firstMatch.frame.height * 0.55,
                             "An existing short note uses the same full-page writing area as a new draft")
        captureVisual("review-editor-short-existing")
        body.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.82)).tap()
        XCTAssertTrue(waitFor("cardEditorFormattingBar").exists,
                      "The lower writing page must focus the real editor")
        app.typeText(" A continued thought.")
        dismissCardEditorKeyboardWithVerticalDrag()
        waitForMissing("cardEditorFormattingBar")
        XCTAssertGreaterThan(waitFor("cardEditorBodyWebView").frame.height,
                             app.windows.firstMatch.frame.height * 0.55)
    }

    func testNativeReformColdSidebarCollectionsSelectsLibraryScope() {
        app.launchArguments.append("--dev-preview")
        app.launch()
        XCTAssertTrue(app.staticTexts["local-preview.indicator"].waitForExistence(timeout: 10))
        waitForButton("side-menu.open").tap()
        waitForButton("side-menu.item.Favorites").tap()
        XCTAssertTrue(app.tabBars.buttons["Library"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.tabBars.buttons["Library"].isSelected)
        let collections = app.segmentedControls.buttons["Collections"]
        XCTAssertTrue(collections.waitForExistence(timeout: 5))
        XCTAssertTrue(collections.isSelected, "A first visit from the sidebar keeps the requested Collections scope")
    }

    func testNativeFidelityCardMenusPresentSystemSheets() {
        app.launchArguments.append("--dev-preview")
        app.launch()
        XCTAssertTrue(app.staticTexts["local-preview.indicator"].waitForExistence(timeout: 10))
        app.buttons["flow.menu.preview-field-note"].tap()
        captureVisual("fidelity-explore-native-menu")
        waitForButton("popup-menu.item.report").tap()
        XCTAssertTrue(waitFor("screen.content-report").exists)
        XCTAssertTrue(app.navigationBars["Report"].exists)
        captureVisual("fidelity-report")
        waitForButton("content-report.close").tap()
        app.buttons["flow.menu.preview-field-note"].tap()
        waitForButton("popup-menu.item.link").tap()
        XCTAssertTrue(waitFor("linkPopup").exists)
        captureVisual("fidelity-link")
        waitForButton("linkPopupCancel").tap()
        waitForMissing("linkPopup")
        app.tabBars.buttons["Library"].tap()
        waitForButton("home.card.menu.preview-note").tap()
        waitForButton("popup-menu.item.share").tap()
        XCTAssertTrue(waitFor("screen.share-card").exists)
        XCTAssertTrue(app.navigationBars["Share"].exists)
        // Offline transport is deliberately fail-closed for real artifact preparation.
        XCTAssertTrue(waitForButton("share-card.retry").exists)
        captureVisual("fidelity-share-offline-error")
        waitForButton("share-card.close").tap()
        XCTAssertTrue(waitForButton("note.create").isHittable)
    }

    func testNativeFidelitySparkTraversesLoadedIdeasWithoutLeavingItsFlow() {
        app.launchArguments.append("--ui-test-spark-fidelity")
        app.launch()
        XCTAssertTrue(waitFor("spark.fixture.offline").exists)
        XCTAssertTrue(waitFor("screen.spark.loaded").exists)
        let first = waitFor("spark.card.fixture-spark-nia")
        XCTAssertTrue(first.exists)
        captureVisual("fidelity-spark-results")
        // Traverse the actual scroll surface before tapping the pagination below
        // a long result; it must sit above the fixed Continue action.
        let scroll = app.scrollViews.firstMatch
        scroll.swipeUp()
        waitForButton("spark.next").tap()
        XCTAssertTrue(waitFor("spark.card.fixture-spark-leo").exists)
        waitForButton("spark.previous").tap()
        XCTAssertTrue(first.waitForExistence(timeout: 5))
        waitForButton("spark.continue.fixture-spark-nia").tap()
        XCTAssertTrue(waitFor("screen.spark.loaded").exists)
        scroll.swipeDown()
        captureVisual("fidelity-spark-deeper")
    }

    func testNativeFidelityMergeUsesProductionSelectionAndResult() {
        app.launchArguments.append("--ui-test-merge-fidelity")
        app.launch()
        XCTAssertTrue(waitFor("merge.anchor.card").exists)
        let create = waitForButton("merge.action")
        XCTAssertFalse(create.isEnabled, "A single fixed source cannot create a Merge")
        captureVisual("fidelity-merge-selection")
        waitForButton("merge.card.merge-fidelity-candidate").tap()
        XCTAssertTrue(create.isEnabled, "Selecting a second source enables the actual Merge action")
        captureVisual("fidelity-merge-selected")
        create.tap()
        XCTAssertTrue(waitFor("merge.artifact.editor").exists)
        XCTAssertTrue(waitForButton("merge.artifact.accept").exists)
        XCTAssertTrue(waitForButton("merge.artifact.discard").exists)
        captureVisual("fidelity-merge-created-result")
    }

    func testMergeIdentifiesImageWaitingForEvidence() {
        app.launchArguments.append("--ui-test-merge-fidelity")
        app.launchEnvironment["CHORAI_UI_TEST_MERGE_RECOVERY_CODE"] = "MEDIA_UNDERSTANDING_UNAVAILABLE"
        app.launch()
        waitForButton("merge.card.merge-fidelity-candidate").tap()
        waitForButton("merge.action").tap()
        XCTAssertTrue(waitFor("merge.phase.pending-media").exists)
        let detail = waitFor("merge.status.explanation").label
        XCTAssertTrue(detail.contains("source 2"))
        XCTAssertTrue(detail.contains("item 4"))
        XCTAssertTrue(detail.contains("text and images"))
        XCTAssertFalse(app.buttons["merge.artifact.accept"].exists)
        captureVisual("merge-image-pending")
    }

    func testMergeUnconfirmedImageChecksOriginalWithoutCreatingAnotherJob() {
        app.launchArguments.append("--ui-test-merge-fidelity")
        app.launchEnvironment["CHORAI_UI_TEST_MERGE_RECOVERY_CODE"] = "IMAGE_RESULT_UNCONFIRMED"
        app.launch()
        waitForButton("merge.card.merge-fidelity-candidate").tap()
        waitForButton("merge.action").tap()
        XCTAssertTrue(waitFor("merge.phase.result-unconfirmed").exists)
        XCTAssertTrue(waitFor("merge.status.explanation").label.contains("original image"))
        XCTAssertFalse(app.buttons["merge.action"].exists)
        XCTAssertFalse(app.buttons["merge.artifact.accept"].exists)
        captureVisual("merge-image-result-unconfirmed")
    }

    func testMergeUnconfirmedResultExplainsOriginalTask() {
        app.launchArguments.append("--ui-test-merge-fidelity")
        app.launchEnvironment["CHORAI_UI_TEST_MERGE_RECOVERY_CODE"] = "TEXT_RESULT_UNCONFIRMED"
        app.launch()
        waitForButton("merge.card.merge-fidelity-candidate").tap()
        waitForButton("merge.action").tap()
        XCTAssertTrue(waitFor("merge.phase.result-unconfirmed").exists)
        XCTAssertTrue(waitFor("merge.status.explanation").label.contains("original result"))
        XCTAssertFalse(app.buttons["merge.action"].exists)
        XCTAssertFalse(app.buttons["merge.artifact.accept"].exists)
        captureVisual("merge-original-result-unconfirmed")
    }

    func testMergeWithdrawnPermissionStopsAndOffersNoRegeneration() {
        app.launchArguments.append("--ui-test-merge-fidelity")
        app.launchEnvironment["CHORAI_UI_TEST_MERGE_RECOVERY_CODE"] = "AI_PROCESSING_DENIED"
        app.launch()
        waitForButton("merge.card.merge-fidelity-candidate").tap()
        waitForButton("merge.action").tap()
        XCTAssertTrue(waitFor("merge.phase.processing-denied").exists)
        XCTAssertTrue(waitFor("merge.status.explanation").label.contains("permission changed"))
        XCTAssertFalse(app.buttons["merge.retry"].exists)
        XCTAssertTrue(waitForButton("merge.back").isEnabled)
        captureVisual("merge-processing-denied")
    }

    func testMergeImageInputRejectionShowsExplanationAndReturnsToSelection() {
        app.launchArguments.append("--ui-test-merge-fidelity")
        app.launchEnvironment["CHORAI_UI_TEST_MERGE_REJECT_IMAGE_INPUTS"] = "1"
        app.launch()
        waitForButton("merge.card.merge-fidelity-candidate").tap()
        waitForButton("merge.action").tap()
        XCTAssertTrue(waitFor("merge.phase.image-inputs-unavailable").exists)
        XCTAssertTrue(app.staticTexts["Choose text-only notes"].exists)
        XCTAssertFalse(app.buttons["merge.retry"].exists)
        XCTAssertTrue(waitForButton("merge.back").isEnabled)
        captureVisual("merge-image-input-rejected")
        waitForButton("merge.choose-notes").tap()
        XCTAssertTrue(waitFor("merge.anchor.card").exists)
        XCTAssertTrue(waitForButton("merge.card.merge-fidelity-candidate").exists)
        waitForMissing("merge.phase.image-inputs-unavailable")
        XCTAssertTrue(waitForButton("merge.action").isEnabled)
        captureVisual("merge-image-input-reselected")
    }

    func testMergeTaskRailShowsCountAndNumberedStatesWithoutText() {
        app.launchArguments.append("--ui-test-merge-task-rail")
        app.launch()

        let rail = waitForButton("merge.task-rail")
        XCTAssertGreaterThanOrEqual(rail.frame.width, 44)
        XCTAssertGreaterThanOrEqual(rail.frame.height, 44)
        XCTAssertEqual(waitFor("merge.task-count").label, "3")
        XCTAssertFalse(app.staticTexts["Weaving"].exists)
        XCTAssertFalse(app.staticTexts["Preview"].exists)

        rail.tap()
        for number in 1...3 {
            XCTAssertTrue(waitForButton("merge.task.\(number)").exists)
        }
        XCTAssertEqual(
            waitForButton("merge.task.1").value as? String,
            "complete"
        )
        XCTAssertEqual(
            waitForButton("merge.task.2").value as? String,
            "working"
        )
        XCTAssertTrue(
            waitForButton("merge.task.1").label.contains("3 sources")
        )

        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 3))
        window.coordinate(
            withNormalizedOffset: CGVector(dx: 0.15, dy: 0.78)
        ).tap()

        waitForMissing("merge.task.1", timeout: 3)
        XCTAssertTrue(rail.exists)
    }

    func testMergeTaskRailScrollsToAndSelectsFifthTask() {
        app.launchArguments.append("--ui-test-merge-task-rail")
        app.launchEnvironment["CHORAI_UI_TEST_MERGE_TASK_COUNT"] = "5"
        app.launch()

        let rail = waitForButton("merge.task-rail")
        XCTAssertEqual(waitFor("merge.task-count").label, "5")
        XCTAssertEqual(rail.value as? String, "5, failed")
        let deviceLabel = ProcessInfo.processInfo.environment[
            "CHORAI_UI_TEST_DEVICE_LABEL"
        ] ?? "device"
        captureMergeVisual("rail-\(deviceLabel)-collapsed-five")
        rail.tap()

        let newNote = waitForButton("note.create")

        for number in 1...5 {
            let task = waitForButton("merge.task.\(number)")
            XCTAssertGreaterThanOrEqual(task.frame.width, 44)
            XCTAssertGreaterThanOrEqual(task.frame.height, 44)
            XCTAssertFalse(
                task.frame.intersects(newNote.frame),
                "Merge task \(number) must never cover New Note"
            )
        }
        for number in 1...4 {
            let task = waitForButton("merge.task.\(number)")
            XCTAssertTrue(
                task.isHittable,
                "Expected task \(number) inside the four-row viewport"
            )
            XCTAssertLessThanOrEqual(
                task.frame.maxY,
                rail.frame.minY,
                "Expanded tasks must grow upward from the collapsed rail"
            )
        }
        captureMergeVisual("rail-\(deviceLabel)-expanded-five")
        let fifth = waitForButton("merge.task.5")
        XCTAssertFalse(
            fifth.isHittable,
            "Task 5 must begin below the four-row viewport"
        )

        let taskList = waitFor("merge.task-list")
        taskList.swipeUp()
        XCTAssertTrue(fifth.waitForExistence(timeout: 3))
        XCTAssertTrue(fifth.isHittable)
        XCTAssertLessThanOrEqual(fifth.frame.maxY, rail.frame.minY)
        XCTAssertFalse(fifth.frame.intersects(newNote.frame))
        fifth.tap()

        XCTAssertEqual(
            waitFor("merge.fixture.selected-job").label,
            "fixture-fifth"
        )
        XCTAssertEqual(waitFor("merge.task-count").label, "5")
        waitForMissing("merge.task.5", timeout: 3)
    }

    func testMergeTaskRailVisualStateFixturePublishesRequestedSingleState() {
        app.launchArguments.append("--ui-test-merge-task-rail")
        app.launchEnvironment["CHORAI_UI_TEST_MERGE_TASK_VISUAL_STATE"] =
            "working"
        app.launch()

        XCTAssertEqual(
            waitForButton("merge.task-rail").value as? String,
            "1, working"
        )
        captureMergeVisual("rail-working-reduce-motion")
    }

    func testMergeTaskRailPinsSingleControlToRightEdge() {
        app.launchArguments.append("--ui-test-merge-task-rail")
        app.launchEnvironment["CHORAI_UI_TEST_MERGE_TASK_VISUAL_STATE"] =
            "working"
        app.launch()

        let rail = waitForButton("merge.task-rail")
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 3))
        XCTAssertEqual(
            window.frame.maxX - rail.frame.maxX,
            25,
            accuracy: 2,
            "The 44-point Merge control must remain at the right-edge slot"
        )
    }

    func testMergeTaskRailAnchorsTwelvePointsAboveNewNote() {
        app.launchArguments.append("--ui-test-merge-task-rail")
        app.launchEnvironment["CHORAI_UI_TEST_MERGE_TASK_VISUAL_STATE"] =
            "working"
        app.launch()

        let rail = waitForButton("merge.task-rail")
        let newNote = waitForButton("note.create")

        XCTAssertEqual(
            rail.frame.midX,
            newNote.frame.midX,
            accuracy: 1.5,
            "The collapsed Merge rail must share New Note's center line"
        )
        XCTAssertEqual(
            newNote.frame.minY - rail.frame.maxY,
            12,
            accuracy: 2,
            "The collapsed Merge rail must sit 12 points above New Note"
        )
    }

    func testExpandedMergeStateShapesStayCenteredClearOfNumberBadges() {
        app.launchArguments.append("--ui-test-merge-task-rail")
        app.launchEnvironment["CHORAI_UI_TEST_MERGE_TASK_EXPANDED"] = "1"
        app.launch()

        let complete = waitForButton("merge.task.1")
        let failed = waitForButton("merge.task.3")
        let center = CGRect(x: 0.34, y: 0.34, width: 0.32, height: 0.32)
        let topTrailing = CGRect(x: 0.65, y: 0, width: 0.35, height: 0.35)

        let completeCenter = matchingPixelCount(
            in: complete,
            normalizedRect: center
        ) { red, green, blue, _ in
            red > 220 && green > 220 && blue > 220
        }
        let failedCenter = matchingPixelCount(
            in: failed,
            normalizedRect: center
        ) { red, green, blue, _ in
            red > 190 && green < 150 && blue < 170
        }
        let completeBadge = matchingPixelCount(
            in: complete,
            normalizedRect: topTrailing
        ) { red, green, blue, _ in
            red > 100 && green < 190 && blue > 180
        }
        let failedBadge = matchingPixelCount(
            in: failed,
            normalizedRect: topTrailing
        ) { red, green, blue, _ in
            red > 100 && green < 190 && blue > 180
        }

        let metrics = "completeCenter=\(completeCenter), "
            + "failedCenter=\(failedCenter), "
            + "completeBadge=\(completeBadge), "
            + "failedBadge=\(failedBadge)"
        let attachment = XCTAttachment(string: metrics)
        attachment.name = "merge-expanded-state-pixel-counts"
        attachment.lifetime = .keepAlways
        add(attachment)

        XCTAssertTrue(
            completeCenter > 8 && failedCenter > 150
                && completeBadge > 40 && failedBadge > 40,
            "Expected centered state shapes and separate top-trailing badges; "
                + metrics
        )
    }

    func testMergeTaskRailPortalStaysSingleAcrossNavigationRoutes() {
        app.launchArguments.append("--ui-test-merge-task-rail")
        app.launch()

        let homeRail = waitForExactlyOneMergeTaskRail()
        let homeFrame = homeRail.frame
        for route in ["spark", "home-detail", "explore-detail"] {
            waitForButton("merge.portal.route.\(route)").tap()
            waitFor("merge.portal.destination.\(route)")
            let pushedRail = waitForExactlyOneMergeTaskRail()
            assertExactlyOneAccessibleMergeRail()
            XCTAssertEqual(
                pushedRail.frame.midX,
                homeFrame.midX,
                accuracy: 1.5,
                "The cached rail slot must survive pushed routes"
            )
            XCTAssertEqual(
                pushedRail.frame.maxY,
                homeFrame.maxY,
                accuracy: 2,
                "The cached rail slot must not jump vertically"
            )
            waitForButton("merge.portal.route.back").tap()
            waitFor("merge.portal.destination.root")
        }
    }

    func testMergeTaskRailRemapsCachedSlotAcrossPushedRouteRotation() {
        XCUIDevice.shared.orientation = .portrait
        addTeardownBlock {
            XCUIDevice.shared.orientation = .portrait
        }

        app.launchArguments.append("--ui-test-merge-task-rail")
        app.launch()

        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 3))
        let portraitRail = waitForExactlyOneMergeTaskRail()
        let portraitFrame = portraitRail.frame
        let portraitCorner = waitFor("merge.fixture.layout-corner").frame
        let trailingInset = portraitCorner.maxX - portraitFrame.maxX
        let bottomInset = portraitCorner.maxY - portraitFrame.maxY

        waitForButton("merge.portal.route.home-detail").tap()
        waitFor("merge.portal.destination.home-detail")
        assertExactlyOneAccessibleMergeRail()

        XCUIDevice.shared.orientation = .landscapeLeft
        let landscapeExpectation = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                window.frame.width > window.frame.height
            },
            object: window
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [landscapeExpectation], timeout: 5),
            .completed
        )

        let landscapeWindow = window.frame
        let landscapeCorner = waitFor("merge.fixture.layout-corner").frame
        let landscapeRail = waitForExactlyOneMergeTaskRail()
        assertExactlyOneAccessibleMergeRail()
        XCTAssertTrue(landscapeRail.isHittable)
        XCTAssertGreaterThanOrEqual(
            landscapeRail.frame.minX,
            landscapeWindow.minX
        )
        XCTAssertLessThanOrEqual(
            landscapeRail.frame.maxX,
            landscapeWindow.maxX
        )
        XCTAssertGreaterThanOrEqual(
            landscapeRail.frame.minY,
            landscapeWindow.minY
        )
        XCTAssertLessThanOrEqual(
            landscapeRail.frame.maxY,
            landscapeWindow.maxY
        )
        XCTAssertEqual(
            landscapeCorner.maxX - landscapeRail.frame.maxX,
            trailingInset,
            accuracy: 2,
            "The cached rail must preserve its safe-area trailing slot"
        )
        XCTAssertEqual(
            landscapeCorner.maxY - landscapeRail.frame.maxY,
            bottomInset,
            accuracy: 2,
            "The cached rail must preserve its safe-area bottom slot"
        )

        XCUIDevice.shared.orientation = .portrait
        let portraitExpectation = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                window.frame.height > window.frame.width
            },
            object: window
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [portraitExpectation], timeout: 5),
            .completed
        )

        let restoredRail = waitForExactlyOneMergeTaskRail()
        assertExactlyOneAccessibleMergeRail()
        XCTAssertEqual(restoredRail.frame.midX, portraitFrame.midX, accuracy: 2)
        XCTAssertEqual(restoredRail.frame.maxY, portraitFrame.maxY, accuracy: 2)
    }

    func testMergeTaskRailColdFallbackAdaptsExpansionInLandscape() {
        XCUIDevice.shared.orientation = .portrait
        addTeardownBlock {
            XCUIDevice.shared.orientation = .portrait
        }

        app.launchArguments.append("--ui-test-merge-task-rail")
        app.launchEnvironment["CHORAI_UI_TEST_MERGE_TASK_COUNT"] = "5"
        app.launchEnvironment["CHORAI_UI_TEST_MERGE_START_DETAIL"] = "1"
        app.launch()

        waitFor("merge.portal.destination.home-detail")
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 3))

        XCUIDevice.shared.orientation = .landscapeLeft
        let landscapeExpectation = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                window.frame.width > window.frame.height
            },
            object: window
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [landscapeExpectation], timeout: 5),
            .completed
        )

        waitForButton("merge.task-rail").tap()
        let taskList = waitFor("merge.task-list")
        XCTAssertGreaterThanOrEqual(taskList.frame.minY, window.frame.minY)
        XCTAssertLessThanOrEqual(taskList.frame.maxY, window.frame.maxY)
        XCTAssertGreaterThanOrEqual(taskList.frame.height, 44)
        let first = waitForButton("merge.task.1")
        XCTAssertTrue(first.isHittable)
        XCTAssertGreaterThanOrEqual(first.frame.width, 44)
        XCTAssertGreaterThanOrEqual(first.frame.height, 44)
        for number in 1...5 {
            let task = waitForButton("merge.task.\(number)")
            guard task.isHittable else { continue }
            XCTAssertGreaterThanOrEqual(task.frame.minY, window.frame.minY)
            XCTAssertLessThanOrEqual(task.frame.maxY, window.frame.maxY)
        }
        let fifth = waitForButton("merge.task.5")
        XCTAssertFalse(fifth.isHittable)
        taskList.swipeUp()
        XCTAssertTrue(fifth.isHittable)
        XCTAssertGreaterThanOrEqual(fifth.frame.minY, window.frame.minY)
        XCTAssertLessThanOrEqual(fifth.frame.maxY, window.frame.maxY)
    }

    func testMergeTaskRailMeasuredAnchorAdaptsExpansionInLandscape() {
        XCUIDevice.shared.orientation = .portrait
        addTeardownBlock {
            XCUIDevice.shared.orientation = .portrait
        }

        app.launchArguments.append("--ui-test-merge-task-rail")
        app.launchEnvironment["CHORAI_UI_TEST_MERGE_TASK_COUNT"] = "5"
        app.launch()

        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 3))
        let newNote = waitForButton("note.create")

        XCUIDevice.shared.orientation = .landscapeLeft
        let landscapeExpectation = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                window.frame.width > window.frame.height
            },
            object: window
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [landscapeExpectation], timeout: 5),
            .completed
        )

        let rail = waitForButton("merge.task-rail")
        XCTAssertEqual(newNote.frame.minY - rail.frame.maxY, 12, accuracy: 2)
        rail.tap()

        let taskList = waitFor("merge.task-list")
        XCTAssertGreaterThanOrEqual(taskList.frame.minY, window.frame.minY)
        XCTAssertLessThanOrEqual(taskList.frame.maxY, window.frame.maxY)
        XCTAssertFalse(taskList.frame.intersects(newNote.frame))
        XCTAssertGreaterThanOrEqual(taskList.frame.height, 44)
        let first = waitForButton("merge.task.1")
        XCTAssertTrue(first.isHittable)
        XCTAssertGreaterThanOrEqual(first.frame.width, 44)
        XCTAssertGreaterThanOrEqual(first.frame.height, 44)
        for number in 1...5 {
            let task = waitForButton("merge.task.\(number)")
            guard task.isHittable else { continue }
            XCTAssertGreaterThanOrEqual(task.frame.minY, window.frame.minY)
            XCTAssertLessThanOrEqual(task.frame.maxY, window.frame.maxY)
            XCTAssertFalse(task.frame.intersects(newNote.frame))
        }

        let fifth = waitForButton("merge.task.5")
        XCTAssertFalse(fifth.isHittable)
        taskList.swipeUp()
        XCTAssertTrue(fifth.isHittable)
        XCTAssertGreaterThanOrEqual(fifth.frame.minY, window.frame.minY)
        XCTAssertLessThanOrEqual(fifth.frame.maxY, window.frame.maxY)
        XCTAssertFalse(fifth.frame.intersects(newNote.frame))
    }

    func testWorkingMergeCancelConfirmsCanonicalCallAndCleanupDuringActivePoll() {
        app.launchArguments.append("--ui-test-merge-task-rail")
        app.launchEnvironment["CHORAI_UI_TEST_MERGE_TASK_FIXTURE"] =
            "working-cancel"
        app.launch()

        XCTAssertEqual(
            waitFor("merge.fixture.persisted-job-id").label,
            "fixture-working-job"
        )
        XCTAssertEqual(
            waitFor("merge.fixture.poll-state").label,
            "active"
        )
        XCTAssertEqual(
            waitFor("merge.job.id").label,
            "fixture-working-job"
        )
        XCTAssertEqual(waitFor("merge.job.status").label, "GENERATING")
        XCTAssertTrue(waitFor("merge.phase.weaving").exists)

        let cancel = waitForButton("merge.cancel")
        XCTAssertEqual(cancel.label, "Cancel")
        XCTAssertEqual(waitFor("merge.fixture.cancel-calls").label, "none")

        cancel.tap()
        let dialog = app.sheets["Cancel Merge?"]
        XCTAssertTrue(dialog.waitForExistence(timeout: 3))
        XCTAssertEqual(waitFor("merge.fixture.cancel-calls").label, "none")
        XCTAssertEqual(waitFor("merge.fixture.target-state").label, "retained")

        let dismissRegion = app.descendants(matching: .any)[
            "PopoverDismissRegion"
        ]
        XCTAssertTrue(dismissRegion.waitForExistence(timeout: 2))
        dismissRegion.tap()
        let dismissed = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"),
            object: dialog
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [dismissed], timeout: 2),
            .completed
        )
        XCTAssertEqual(waitFor("merge.fixture.cancel-calls").label, "none")
        XCTAssertEqual(waitFor("merge.fixture.target-state").label, "retained")

        cancel.tap()
        XCTAssertTrue(dialog.waitForExistence(timeout: 3))
        let confirmation = dialog.buttons["Cancel Merge"]
        XCTAssertTrue(confirmation.waitForExistence(timeout: 2))
        confirmation.tap()

        XCTAssertEqual(
            waitFor("merge.fixture.cancel-calls").label,
            "fixture-working-job"
        )
        XCTAssertEqual(
            waitFor("merge.fixture.target-state").label,
            "removed"
        )
        waitForMissing("merge.cancel", timeout: 3)
    }

    func testRootLifecycleLogoutClearsPresentedTaskAndRejectsStaleActorLoad() {
        app.launchArguments.append("--ui-test-merge-task-rail")
        app.launchEnvironment["CHORAI_UI_TEST_MERGE_TASK_FIXTURE"] =
            "root-lifecycle"
        app.launch()

        XCTAssertEqual(
            waitFor("merge.lifecycle.presentation").label,
            "fixture-actor-1-job"
        )
        XCTAssertEqual(waitFor("merge.lifecycle.summary-count").label, "1")
        XCTAssertEqual(
            waitFor("merge.lifecycle.actor-1-durable").label,
            "retained"
        )
        XCTAssertEqual(
            waitFor("merge.lifecycle.onboarding-phase").label,
            "loading"
        )
        XCTAssertEqual(
            waitFor("merge.lifecycle.contextual-actor").label,
            "actor_1"
        )

        waitForButton("merge.lifecycle.logout").tap()
        XCTAssertEqual(waitFor("merge.lifecycle.presentation").label, "none")
        XCTAssertEqual(waitFor("merge.lifecycle.summary-count").label, "0")
        XCTAssertEqual(
            waitFor("merge.lifecycle.actor-1-durable").label,
            "retained"
        )
        XCTAssertEqual(
            waitFor("merge.lifecycle.onboarding-phase").label,
            "idle"
        )
        XCTAssertEqual(waitFor("merge.lifecycle.contextual-actor").label, "none")

        waitForButton("merge.lifecycle.activate-actor-2").tap()
        waitForButton("merge.lifecycle.resolve-actor-2").tap()
        XCTAssertEqual(
            waitFor("merge.lifecycle.onboarding-session").label,
            "fixture-actor-2-session"
        )
        XCTAssertEqual(
            waitFor("merge.lifecycle.contextual-actor").label,
            "actor_2"
        )

        waitForButton("merge.lifecycle.resolve-stale-actor-1").tap()
        XCTAssertEqual(
            waitFor("merge.lifecycle.onboarding-session").label,
            "fixture-actor-2-session"
        )
        XCTAssertEqual(
            waitFor("merge.lifecycle.contextual-actor").label,
            "actor_2"
        )
        XCTAssertEqual(waitFor("merge.lifecycle.presentation").label, "none")
    }

    private func assertExactlyOneAccessibleMergeRail(
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let rail = waitForExactlyOneMergeTaskRail(file: file, line: line)
        XCTAssertEqual(rail.elementType, .button, file: file, line: line)
        XCTAssertFalse(rail.label.isEmpty, file: file, line: line)
        XCTAssertTrue(rail.isHittable, file: file, line: line)
        XCTAssertGreaterThanOrEqual(rail.frame.width, 44, file: file, line: line)
        XCTAssertGreaterThanOrEqual(rail.frame.height, 44, file: file, line: line)
    }

    func testAdaptiveLayoutFixtureKeepsSurfaceInsideWindowGutters() {
        app.launchArguments.append("--ui-test-adaptive-layout")
        app.launch()

        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        let surface = waitFor("adaptive-layout.surface")

        XCTAssertGreaterThanOrEqual(surface.frame.minX, window.frame.minX + 15)
        XCTAssertLessThanOrEqual(surface.frame.maxX, window.frame.maxX - 15)
        XCTAssertLessThan(surface.frame.width, window.frame.width)
        captureVisual("adaptive-layout-fixture")
    }

    func testMergeSelectionFixtureUsesCountAndSafeAreaAction() {
        app.launchArguments.append("--ui-test-merge-selection")
        app.launch()

        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        let anchor = waitFor("merge.anchor.card")
        let candidate = waitFor("merge.card.merge-fixture-candidate")
        let anyAction = app.descendants(matching: .any)["merge.action"]
        XCTAssertTrue(
            anyAction.waitForExistence(timeout: 3),
            "Missing merge.action in hierarchy:\n\(app.debugDescription)"
        )
        XCTAssertEqual(
            anyAction.elementType,
            .button,
            "merge.action has wrong element type:\n\(app.debugDescription)"
        )
        let action = waitForButton("merge.action")

        XCTAssertGreaterThan(action.frame.minY, window.frame.midY)
        XCTAssertLessThanOrEqual(action.frame.maxY, window.frame.maxY)
        XCTAssertLessThan(candidate.frame.minY, action.frame.minY)
        XCTAssertGreaterThanOrEqual(action.frame.width, 120)
        XCTAssertEqual(action.label, "Merge 2 cards")
        XCTAssertFalse(app.staticTexts["Selected notes"].exists)
        XCTAssertTrue(window.frame.insetBy(dx: -1, dy: -1).contains(anchor.frame))
        XCTAssertFalse(anchor.label.isEmpty, "The starting source must remain readable to accessibility")

        captureVisual("fidelity-merge-selection")
        action.tap()
        waitForAccessibilityValue("merge.action", expected: "merged")
        captureMergeVisual("selection-zen-action")
    }

    func testMergeSelectionFixtureSelectsWhenTappingCardContent() {
        app.launchArguments.append("--ui-test-merge-selection")
        app.launch()

        let candidate = waitFor("merge.card.merge-fixture-candidate")

        candidate.coordinate(
            withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)
        ).tap()
        waitForAccessibilityValue(
            "merge.card.merge-fixture-candidate",
            expected: "unselected"
        )

        candidate.coordinate(
            withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)
        ).tap()
        waitForAccessibilityValue(
            "merge.card.merge-fixture-candidate",
            expected: "selected"
        )
    }

    func testMergeArtifactImmediateBackReopensWithBodyAndPendingTag() {
        app.launchArguments.append("--ui-test-merge-artifact")
        app.launchEnvironment["CHORAI_UI_TEST_MERGE_SESSION_SCOPE"] = "\(name).\(UUID().uuidString)"
        app.launch()

        let heading = app.staticTexts["A durable merged insight"]
        XCTAssertTrue(heading.waitForExistence(timeout: 10))
        heading.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        app.typeText(" immediate-drain-body")
        waitForButton("merge.artifact.back").tap()
        waitForMissing("screen.merge.artifact")
        waitForExactlyOneMergeTaskRail().tap()
        XCTAssertTrue(app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "immediate-drain-body")
        ).firstMatch.waitForExistence(timeout: 10))

        waitForButton("merge.artifact.add-tag").tap()
        waitFor("merge.artifact.tag-input").typeText("immediate-drain-tag")
        waitForButton("merge.artifact.back").tap()
        waitForMissing("screen.merge.artifact")
        waitForExactlyOneMergeTaskRail().tap()
        XCTAssertTrue(waitForButton("merge.artifact.tag.immediate-drain-tag").exists)

        XCTAssertTrue(app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "immediate-drain-body")
        ).firstMatch.waitForExistence(timeout: 10))
    }

    func testMergeArtifactEditsInPlaceAndRestoresDraft() throws {
        app.launchArguments.append("--ui-test-merge-artifact")
        app.launchEnvironment["CHORAI_UI_TEST_MERGE_SESSION_SCOPE"] =
            "\(name).stable"
        app.launch()

        XCTAssertTrue(waitFor("screen.merge.artifact").exists)
        let level = waitFor("merge.artifact.level")
        XCTAssertEqual(level.label, "Notable")
        let standaloneThreePattern = #".*\b3\b.*"#
        XCTAssertEqual(
            app.descendants(matching: .any).matching(
                NSPredicate(
                    format: "label MATCHES %@ OR value MATCHES %@",
                    standaloneThreePattern,
                    standaloneThreePattern
                )
            ).count,
            0,
            "The numeric rate must not leak into visual or accessibility output"
        )
        XCTAssertFalse(app.buttons["Preview"].exists)
        XCTAssertFalse(app.buttons["Edit"].exists)
        captureMergeVisual("artifact-preview-open-no-rail")

        let editor = waitFor("merge.artifact.editor")
        let firstHeading = app.staticTexts["A durable merged insight"]
        XCTAssertTrue(firstHeading.waitForExistence(timeout: 10))
        let finalParagraph = app.staticTexts[
            "Final WYSIWYG fixture paragraph."
        ]
        let headingYBeforeScroll = firstHeading.frame.minY
        editor.swipeUp()
        XCTAssertLessThan(
            firstHeading.frame.minY,
            headingYBeforeScroll - 10,
            "The single WYSIWYG body must scroll vertically"
        )
        XCTAssertTrue(finalParagraph.waitForExistence(timeout: 5))
        XCTAssertTrue(finalParagraph.isHittable)

        let frameBeforeFocus = editor.frame
        editor.coordinate(
            withNormalizedOffset: CGVector(dx: 0.35, dy: 0.35)
        ).tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10))
        waitForAccessibilityValue(
            "merge.artifact.editor",
            expected: "Editing"
        )
        XCTAssertEqual(editor.frame.minX, frameBeforeFocus.minX, accuracy: 1.5)
        XCTAssertEqual(editor.frame.minY, frameBeforeFocus.minY, accuracy: 1.5)
        XCTAssertEqual(editor.frame.width, frameBeforeFocus.width, accuracy: 1.5)
        XCTAssertEqual(editor.frame.height, frameBeforeFocus.height, accuracy: 1.5)
        app.typeText(" restored-body")

        let keyboard = app.keyboards.firstMatch
        let layoutSettled = expectation(description: "Keyboard layout settled")
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            layoutSettled.fulfill()
        }
        wait(for: [layoutSettled], timeout: 2)

        XCTAssertEqual(editor.frame.minX, frameBeforeFocus.minX, accuracy: 1.5)
        XCTAssertEqual(editor.frame.minY, frameBeforeFocus.minY, accuracy: 1.5)
        XCTAssertEqual(editor.frame.width, frameBeforeFocus.width, accuracy: 1.5)
        XCTAssertEqual(editor.frame.height, frameBeforeFocus.height, accuracy: 1.5)

        let discardAction = waitForButton("merge.artifact.discard")
        let typedLine = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "restored-body")
        ).firstMatch
        XCTAssertTrue(typedLine.waitForExistence(timeout: 3))
        let visibleTop = editor.frame.minY
        let visibleBottom = min(
            editor.frame.maxY,
            discardAction.frame.minY - 8,
            keyboard.frame.minY - 8
        )
        XCTAssertTrue(typedLine.isHittable)
        XCTAssertGreaterThanOrEqual(typedLine.frame.minY, visibleTop)
        XCTAssertLessThanOrEqual(typedLine.frame.maxY, visibleBottom)
        XCTAssertGreaterThanOrEqual(visibleBottom - visibleTop, 48)
        let origin = app.coordinate(withNormalizedOffset: .zero)

        origin.withOffset(
            CGVector(dx: typedLine.frame.maxX - 12, dy: typedLine.frame.midY)
        ).press(
            forDuration: 0.55,
            thenDragTo: origin.withOffset(
                CGVector(dx: typedLine.frame.minX + 12, dy: typedLine.frame.midY)
            )
        )
        waitForAccessibilityValue(
            "merge.artifact.editor",
            expected: "Editing"
        )
        XCTAssertTrue(keyboard.exists)
        app.typeText(" horizontal-safe-input-keeps-editing")
        waitForAccessibilityValue(
            "merge.artifact.editor",
            expected: "Editing"
        )
        XCTAssertTrue(keyboard.exists)
        let replacementLine = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "horizontal-safe-input")
        ).firstMatch
        XCTAssertTrue(replacementLine.waitForExistence(timeout: 3))
        XCTAssertTrue(replacementLine.isHittable)
        // WebKit exposes the entire paragraph as one AX element. Selection can
        // scroll its earlier lines above the viewport while the edited line is
        // fully visible. Measure the rendered replacement, not that paragraph.
        let editedTextFrame = try renderedTextFrame(containing: "horizontal-safe-input")
        XCTAssertGreaterThanOrEqual(editedTextFrame.minY, visibleTop)
        XCTAssertLessThanOrEqual(editedTextFrame.maxY, visibleBottom)

        origin.withOffset(
            CGVector(
                dx: editedTextFrame.midX,
                dy: editedTextFrame.midY
            )
        ).press(
            forDuration: 0.08,
            thenDragTo: origin.withOffset(
                CGVector(
                    dx: editedTextFrame.midX,
                    dy: min(editedTextFrame.midY + 72, visibleBottom - 4)
                )
            )
        )
        waitForAccessibilityValue(
            "merge.artifact.editor",
            expected: "Preview",
            timeout: 3
        )
        XCTAssertEqual(editor.frame.minX, frameBeforeFocus.minX, accuracy: 1.5)
        XCTAssertEqual(editor.frame.minY, frameBeforeFocus.minY, accuracy: 1.5)
        XCTAssertEqual(editor.frame.width, frameBeforeFocus.width, accuracy: 1.5)
        XCTAssertEqual(editor.frame.height, frameBeforeFocus.height, accuracy: 1.5)
        let keyboardDismissed = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"),
            object: keyboard
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [keyboardDismissed], timeout: 5),
            .completed,
            "Scrolling the WYSIWYG body must dismiss its keyboard"
        )
        XCTAssertEqual(editor.frame.minX, frameBeforeFocus.minX, accuracy: 1.5)
        XCTAssertEqual(editor.frame.minY, frameBeforeFocus.minY, accuracy: 1.5)
        XCTAssertEqual(editor.frame.width, frameBeforeFocus.width, accuracy: 1.5)
        XCTAssertEqual(editor.frame.height, frameBeforeFocus.height, accuracy: 1.5)

        let originalTag = waitForButton("merge.artifact.tag.Design")
        originalTag.tap()
        waitForMissing("merge.artifact.tag.Design")
        waitForButton("merge.artifact.add-tag").tap()
        let input = waitFor("merge.artifact.tag-input")
        input.typeText("restored-tag\n")
        XCTAssertTrue(waitForButton("merge.artifact.tag.restored-tag").exists)

        waitForButton("merge.artifact.back").tap()
        waitForMissing("screen.merge.artifact")
        let rail = waitForExactlyOneMergeTaskRail()
        XCTAssertEqual(rail.value as? String, "1, complete")
        captureMergeVisual("artifact-preview-closed-complete-rail")
        rail.tap()

        XCTAssertTrue(waitFor("screen.merge.artifact").exists)
        XCTAssertTrue(
            app.staticTexts.matching(
                NSPredicate(format: "label CONTAINS %@", "horizontal-safe-input")
            ).firstMatch.waitForExistence(timeout: 10)
        )
        XCTAssertTrue(waitForButton("merge.artifact.tag.restored-tag").exists)
        XCTAssertFalse(app.buttons["merge.artifact.tag.Design"].exists)

        let restoredEditor = waitFor("merge.artifact.editor")
        restoredEditor.coordinate(
            withNormalizedOffset: CGVector(dx: 0.35, dy: 0.35)
        ).tap()
        let restoredKeyboard = app.keyboards.firstMatch
        XCTAssertTrue(restoredKeyboard.waitForExistence(timeout: 10))
        waitForAccessibilityValue(
            "merge.artifact.editor",
            expected: "Editing"
        )
        let done = app.buttons["Done"]
        XCTAssertTrue(done.waitForExistence(timeout: 3))
        XCTAssertTrue(done.isHittable)
        done.tap()
        waitForAccessibilityValue(
            "merge.artifact.editor",
            expected: "Preview"
        )
        let restoredKeyboardDismissed = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"),
            object: restoredKeyboard
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [restoredKeyboardDismissed], timeout: 5),
            .completed
        )
        captureMergeVisual("artifact-wysiwyg-restored")
    }

    func testMergeArtifactReflowsAndRestoresAcrossRotation() {
        XCUIDevice.shared.orientation = .portrait
        addTeardownBlock {
            XCUIDevice.shared.orientation = .portrait
        }

        app.launchArguments.append("--ui-test-merge-artifact-long")
        app.launchEnvironment["CHORAI_UI_TEST_MERGE_SESSION_SCOPE"] =
            "\(name).stable"
        app.launch()

        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 3))
        let editor = waitFor("merge.artifact.editor")
        let portraitEditorHeight = editor.frame.height

        XCUIDevice.shared.orientation = .landscapeLeft
        let landscapeExpectation = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                window.frame.width > window.frame.height
            },
            object: window
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [landscapeExpectation], timeout: 5),
            .completed
        )
        XCTAssertGreaterThanOrEqual(editor.frame.height, 180)
        XCTAssertLessThanOrEqual(editor.frame.height, 360)
        for actionID in [
            "merge.artifact.discard",
            "merge.artifact.accept",
        ] {
            let action = waitForButton(actionID)
            let settledAction = XCTNSPredicateExpectation(
                predicate: NSPredicate { _, _ in
                    action.isHittable
                        && action.frame.minY >= window.frame.minY
                        && action.frame.maxY <= window.frame.maxY
                },
                object: action
            )
            XCTAssertEqual(
                XCTWaiter.wait(for: [settledAction], timeout: 5),
                .completed,
                "\(actionID) must remain in the visible landscape viewport; "
                    + "action=\(action.frame), window=\(window.frame)"
            )
        }

        XCUIDevice.shared.orientation = .portrait
        let portraitExpectation = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                window.frame.height > window.frame.width
                    && abs(editor.frame.height - portraitEditorHeight) <= 1.5
            },
            object: window
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [portraitExpectation], timeout: 5),
            .completed,
            "The container-relative editor height must restore after rotation"
        )
    }

    func testMergeArtifactFocusedRotationDismissesSafelyAndRestores() {
        XCUIDevice.shared.orientation = .portrait
        addTeardownBlock {
            XCUIDevice.shared.orientation = .portrait
        }

        app.launchArguments.append("--ui-test-merge-artifact-long")
        app.launchEnvironment["CHORAI_UI_TEST_MERGE_SESSION_SCOPE"] =
            "\(name).stable"
        app.launch()

        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 3))
        let editor = waitFor("merge.artifact.editor")
        let finalParagraph = app.staticTexts[
            "Final WYSIWYG fixture paragraph."
        ]
        editor.swipeUp()
        XCTAssertTrue(finalParagraph.waitForExistence(timeout: 5))
        XCTAssertTrue(finalParagraph.isHittable)
        let portraitFrame = editor.frame
        editor.coordinate(
            withNormalizedOffset: CGVector(dx: 0.35, dy: 0.35)
        ).tap()
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 10))
        waitForAccessibilityValue(
            "merge.artifact.editor",
            expected: "Editing"
        )
        app.typeText(" focused-rotation-marker")

        let marker = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "focused-rotation-marker")
        ).firstMatch
        XCTAssertTrue(marker.waitForExistence(timeout: 3))
        let portraitSettled = expectation(
            description: "Focused portrait layout settled"
        )
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            portraitSettled.fulfill()
        }
        wait(for: [portraitSettled], timeout: 2)
        assertFocusedMergeBodyLineIsReadable(
            marker,
            editor: editor,
            keyboard: keyboard
        )

        XCUIDevice.shared.orientation = .landscapeLeft
        let landscapeExpectation = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                window.frame.width > window.frame.height
            },
            object: window
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [landscapeExpectation], timeout: 5),
            .completed
        )
        let landscapeSettled = expectation(
            description: "Focused landscape layout settled"
        )
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            landscapeSettled.fulfill()
        }
        wait(for: [landscapeSettled], timeout: 2)
        waitForAccessibilityValue(
            "merge.artifact.editor",
            expected: "Preview"
        )
        let keyboardDismissedForRotation = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"),
            object: keyboard
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [keyboardDismissedForRotation], timeout: 5),
            .completed
        )
        XCTAssertTrue(marker.exists)
        XCTAssertTrue(marker.isHittable)
        XCTAssertTrue(marker.frame.intersects(editor.frame))
        XCTAssertGreaterThanOrEqual(editor.frame.height, 180)
        XCTAssertLessThanOrEqual(editor.frame.height, 360)
        for actionID in [
            "merge.artifact.discard",
            "merge.artifact.accept",
        ] {
            let action = waitForButton(actionID)
            XCTAssertTrue(action.isHittable)
            XCTAssertGreaterThanOrEqual(action.frame.minY, window.frame.minY)
            XCTAssertLessThanOrEqual(action.frame.maxY, window.frame.maxY)
        }

        XCUIDevice.shared.orientation = .portrait
        let portraitExpectation = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                window.frame.height > window.frame.width
            },
            object: window
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [portraitExpectation], timeout: 5),
            .completed
        )
        let restoredSettled = expectation(
            description: "Focused portrait layout restored"
        )
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            restoredSettled.fulfill()
        }
        wait(for: [restoredSettled], timeout: 2)
        waitForAccessibilityValue(
            "merge.artifact.editor",
            expected: "Preview"
        )
        XCTAssertFalse(keyboard.exists)
        XCTAssertTrue(marker.exists)
        XCTAssertTrue(marker.isHittable)
        XCTAssertEqual(editor.frame.minX, portraitFrame.minX, accuracy: 1.5)
        XCTAssertEqual(editor.frame.minY, portraitFrame.minY, accuracy: 1.5)
        XCTAssertEqual(editor.frame.width, portraitFrame.width, accuracy: 1.5)
        XCTAssertEqual(editor.frame.height, portraitFrame.height, accuracy: 1.5)

        editor.coordinate(
            withNormalizedOffset: CGVector(dx: 0.35, dy: 0.35)
        ).tap()
        XCTAssertTrue(keyboard.waitForExistence(timeout: 10))
        waitForAccessibilityValue(
            "merge.artifact.editor",
            expected: "Editing"
        )
        let done = app.buttons["Done"]
        XCTAssertTrue(done.waitForExistence(timeout: 3))
        XCTAssertTrue(done.isHittable)
        done.tap()
        waitForAccessibilityValue(
            "merge.artifact.editor",
            expected: "Preview"
        )
        let keyboardDismissed = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"),
            object: keyboard
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [keyboardDismissed], timeout: 5),
            .completed
        )
        XCTAssertEqual(editor.frame.minX, portraitFrame.minX, accuracy: 1.5)
        XCTAssertEqual(editor.frame.minY, portraitFrame.minY, accuracy: 1.5)
        XCTAssertEqual(editor.frame.width, portraitFrame.width, accuracy: 1.5)
        XCTAssertEqual(editor.frame.height, portraitFrame.height, accuracy: 1.5)
    }

    func testMergeArtifactTagFocusCannotPoisonRotatedViewportSlot() {
        XCUIDevice.shared.orientation = .portrait
        addTeardownBlock {
            XCUIDevice.shared.orientation = .portrait
        }

        app.launchArguments.append("--ui-test-merge-artifact")
        app.launchEnvironment["CHORAI_UI_TEST_MERGE_SESSION_SCOPE"] =
            "\(name).stable"
        app.launch()

        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 3))
        let editor = waitFor("merge.artifact.editor")
        let addTag = waitForButton("merge.artifact.add-tag")
        addTag.tap()
        let tagInput = waitFor("merge.artifact.tag-input")
        let tagKeyboard = app.keyboards.firstMatch
        XCTAssertTrue(tagKeyboard.waitForExistence(timeout: 10))
        tagInput.typeText("rotation-slot-tag")

        XCUIDevice.shared.orientation = .landscapeLeft
        let landscapeExpectation = XCTNSPredicateExpectation(
            predicate: NSPredicate { _, _ in
                window.frame.width > window.frame.height
            },
            object: window
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [landscapeExpectation], timeout: 5),
            .completed
        )
        XCTAssertTrue(tagKeyboard.exists)
        let tagKeyboardSettled = expectation(
            description: "Tag keyboard outlasted viewport slot settling"
        )
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            tagKeyboardSettled.fulfill()
        }
        wait(for: [tagKeyboardSettled], timeout: 2)
        app.typeText("\n")
        XCTAssertTrue(
            waitForButton("merge.artifact.tag.rotation-slot-tag").exists
        )
        let tagKeyboardDismissed = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"),
            object: tagKeyboard
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [tagKeyboardDismissed], timeout: 5),
            .completed
        )
        let landscapeSettled = expectation(
            description: "Tag-focused landscape layout settled"
        )
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            landscapeSettled.fulfill()
        }
        wait(for: [landscapeSettled], timeout: 2)
        let restingLandscapeFrame = editor.frame

        let focusLine = [
            "A durable merged insight",
            "Clarity comes from keeping related ideas visible on one editable surface.",
            "Scrolling is preview, and a tap edits the exact same document.",
            "The card keeps its typography, frame, and material while focus changes.",
            "Tags stay aligned with the Card Editor and never gain colored dots.",
            "Local snapshots survive minimizing the completed task.",
            "Final WYSIWYG fixture paragraph.",
        ]
            .map { app.staticTexts[$0] }
            .first { $0.exists && $0.isHittable }
        XCTAssertNotNil(
            focusLine,
            "At least one WYSIWYG body line must remain reachable after tag input"
        )
        focusLine?.tap()
        let bodyKeyboard = app.keyboards.firstMatch
        XCTAssertTrue(bodyKeyboard.waitForExistence(timeout: 10))
        waitForAccessibilityValue(
            "merge.artifact.editor",
            expected: "Editing"
        )
        let bodyLayoutSettled = expectation(
            description: "Rotated body keyboard layout settled"
        )
        DispatchQueue.main.asyncAfter(deadline: .now() + 1) {
            bodyLayoutSettled.fulfill()
        }
        wait(for: [bodyLayoutSettled], timeout: 2)
        app.typeText(" rotated-body-slot-marker")
        let marker = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS %@", "rotated-body-slot-marker")
        ).firstMatch
        XCTAssertTrue(marker.waitForExistence(timeout: 3))
        let focusedLandscapeFrame = editor.frame
        let frameDiagnostic = "resting=\(restingLandscapeFrame), "
            + "focused=\(focusedLandscapeFrame), marker=\(marker.frame), "
            + "keyboard=\(bodyKeyboard.frame), window=\(window.frame)"
        XCTAssertEqual(
            focusedLandscapeFrame.minX,
            restingLandscapeFrame.minX,
            accuracy: 1.5,
            frameDiagnostic
        )
        XCTAssertLessThanOrEqual(
            focusedLandscapeFrame.minY,
            restingLandscapeFrame.minY - 24,
            "Landscape focus must reveal the body within the existing surface; "
                + frameDiagnostic
        )
        XCTAssertEqual(
            focusedLandscapeFrame.width,
            restingLandscapeFrame.width,
            accuracy: 1.5,
            frameDiagnostic
        )
        XCTAssertEqual(
            focusedLandscapeFrame.height,
            restingLandscapeFrame.height,
            accuracy: 1.5,
            frameDiagnostic
        )
        XCTAssertTrue(marker.isHittable, frameDiagnostic)
        XCTAssertLessThan(
            focusedLandscapeFrame.minY,
            bodyKeyboard.frame.minY - 8,
            frameDiagnostic
        )
        XCTAssertLessThanOrEqual(
            marker.frame.maxY,
            bodyKeyboard.frame.minY - 8,
            frameDiagnostic
        )
        XCTAssertTrue(
            marker.frame.intersects(focusedLandscapeFrame),
            frameDiagnostic
        )
        let visibleBodyTop = max(
            marker.frame.minY,
            focusedLandscapeFrame.minY
        )
        let visibleBodyBottom = min(
            marker.frame.maxY,
            focusedLandscapeFrame.maxY,
            bodyKeyboard.frame.minY - 8
        )
        XCTAssertGreaterThanOrEqual(
            visibleBodyBottom - visibleBodyTop,
            24,
            "Landscape focus must keep at least one readable body line "
                + "inside the editor and above the keyboard; "
                + frameDiagnostic
        )
        let done = app.buttons["Done"]
        XCTAssertTrue(done.waitForExistence(timeout: 3))
        XCTAssertTrue(done.isHittable)
        done.tap()
        waitForAccessibilityValue(
            "merge.artifact.editor",
            expected: "Preview"
        )
        let bodyKeyboardDismissed = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"),
            object: bodyKeyboard
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [bodyKeyboardDismissed], timeout: 5),
            .completed
        )
        let previewSettled = expectation(
            description: "Landscape preview preserves its reading position"
        )
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) {
            previewSettled.fulfill()
        }
        wait(for: [previewSettled], timeout: 3)
        XCTAssertTrue(marker.exists)
        XCTAssertTrue(marker.isHittable)
        let postDismissFrame = editor.frame
        let postDismissDiagnostic = "resting=\(restingLandscapeFrame), "
            + "focused=\(focusedLandscapeFrame), post=\(postDismissFrame), "
            + "marker=\(marker.frame), window=\(window.frame)"
        XCTAssertEqual(
            postDismissFrame.minX,
            restingLandscapeFrame.minX,
            accuracy: 1.5,
            postDismissDiagnostic
        )
        XCTAssertEqual(
            postDismissFrame.width,
            restingLandscapeFrame.width,
            accuracy: 1.5,
            postDismissDiagnostic
        )
        XCTAssertEqual(
            postDismissFrame.height,
            restingLandscapeFrame.height,
            accuracy: 1.5,
            postDismissDiagnostic
        )
        XCTAssertGreaterThanOrEqual(
            postDismissFrame.minY,
            min(focusedLandscapeFrame.minY, restingLandscapeFrame.minY) - 1.5,
            postDismissDiagnostic
        )
        XCTAssertLessThanOrEqual(
            postDismissFrame.minY,
            max(focusedLandscapeFrame.minY, restingLandscapeFrame.minY) + 1.5,
            postDismissDiagnostic
        )
        XCTAssertGreaterThanOrEqual(postDismissFrame.minY, window.frame.minY)
        XCTAssertLessThanOrEqual(postDismissFrame.maxY, window.frame.maxY)
        XCTAssertTrue(marker.frame.intersects(postDismissFrame))
        for actionID in [
            "merge.artifact.discard",
            "merge.artifact.accept",
        ] {
            let action = waitForButton(actionID)
            XCTAssertTrue(action.isHittable)
            XCTAssertGreaterThanOrEqual(action.frame.minY, window.frame.minY)
            XCTAssertLessThanOrEqual(action.frame.maxY, window.frame.maxY)
        }
    }

    func testMergeArtifactVisualMatrixCapturesNotableStatesAndTags() {
        app.launchArguments.append("--ui-test-merge-artifact")
        app.launchEnvironment["CHORAI_UI_TEST_MERGE_SESSION_SCOPE"] =
            "\(name).stable"
        app.launch()

        let variant = ProcessInfo.processInfo.environment[
            "CHORAI_UI_TEST_VISUAL_VARIANT"
        ] ?? "standard"
        XCTAssertTrue(waitFor("screen.merge.artifact").exists)
        XCTAssertEqual(waitFor("merge.artifact.level").label, "Notable")
        captureMergeVisual("artifact-notable-\(variant)-unfocused-tags-3")

        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 3))
        for actionID in [
            "merge.artifact.discard",
            "merge.artifact.accept",
        ] {
            let action = waitForButton(actionID)
            XCTAssertTrue(
                action.isHittable,
                "\(actionID) must remain visible and hittable on every supported iPhone; "
                    + "action=\(action.frame), window=\(window.frame)"
            )
            XCTAssertGreaterThanOrEqual(action.frame.minY, window.frame.minY)
            XCTAssertLessThanOrEqual(
                action.frame.maxY,
                window.frame.maxY,
                "\(actionID) is clipped below the visible window"
            )
        }
        let tagViewport = waitFor("merge.artifact.tags")
        let addTag = waitForButton("merge.artifact.add-tag")
        if !addTag.isHittable || addTag.frame.maxX > tagViewport.frame.maxX {
            tagViewport.swipeLeft()
        }
        XCTAssertTrue(
            addTag.isHittable,
            "One horizontal swipe must make Add Tag hittable"
        )
        XCTAssertGreaterThanOrEqual(
            addTag.frame.minX,
            tagViewport.frame.minX,
            "Add Tag remains clipped before the tag viewport after one swipe"
        )
        XCTAssertLessThanOrEqual(
            addTag.frame.maxX,
            tagViewport.frame.maxX,
            "Add Tag remains clipped after one horizontal swipe"
        )
        guard variant == "standard" else { return }

        let editor = waitFor("merge.artifact.editor")
        editor.coordinate(
            withNormalizedOffset: CGVector(dx: 0.35, dy: 0.35)
        ).tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10))
        captureMergeVisual("artifact-notable-standard-focused")
        editor.swipeDown()
        let keyboard = app.keyboards.firstMatch
        let keyboardDismissed = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"),
            object: keyboard
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [keyboardDismissed], timeout: 5),
            .completed,
            "The visual matrix must restore the unfocused surface before editing tags"
        )

        for tag in ["Design", "Inspiration", "Nature"] {
            waitForButton("merge.artifact.tag.\(tag)").tap()
        }
        captureMergeVisual("artifact-notable-standard-tags-0")

        for index in 1...10 {
            let tag = String(format: "matrix-%02d", index)
            let tagViewport = waitFor("merge.artifact.tags")
            let addTag = waitForButton("merge.artifact.add-tag")
            for _ in 0..<3
            where !addTag.isHittable
                || addTag.frame.maxX > tagViewport.frame.maxX {
                tagViewport.swipeLeft()
            }
            XCTAssertTrue(
                addTag.isHittable,
                "Add Tag must remain reachable through horizontal overflow"
            )
            XCTAssertLessThanOrEqual(
                addTag.frame.maxX,
                tagViewport.frame.maxX,
                "Add Tag must be fully visible before adding tag \(index)"
            )
            addTag.tap()
            waitFor("merge.artifact.tag-input").typeText(tag + "\n")
            XCTAssertTrue(waitForButton("merge.artifact.tag.\(tag)").exists)
        }
        captureMergeVisual("artifact-notable-standard-tags-10")
    }

    func testMergeArtifactVisualMatrixCapturesLongBodyDefault() {
        app.launchArguments.append("--ui-test-merge-artifact-long")
        app.launchEnvironment["CHORAI_UI_TEST_MERGE_SESSION_SCOPE"] =
            "\(name).stable"
        app.launch()

        XCTAssertTrue(waitFor("screen.merge.artifact").exists)
        XCTAssertEqual(waitFor("merge.artifact.level").label, "Notable")
        captureMergeVisual("artifact-notable-long-body-default")
    }

    func testCardLevelVisualMatrixCapturesSixTiers() {
        let tiers: [(label: String, rate: Int)] = [
            ("basic", 1),
            ("notable", 3),
            ("valuable", 9),
            ("significant", 27),
            ("exceptional", 81),
            ("definitive", 243),
        ]

        for tier in tiers {
            if app.state != .notRunning {
                app.terminate()
            }
            app = XCUIApplication()
            app.launchArguments.append("--ui-test-library-preview")
            app.launchEnvironment["CHORAI_UI_TEST_LIBRARY_RATE"] =
                String(tier.rate)
            app.launch()
            _ = waitFor("card.home.library-preview-fixture", timeout: 10)
            RunLoop.current.run(until: Date().addingTimeInterval(0.4))
            captureMergeVisual(
                "card-level-\(tier.label)-rate-\(tier.rate)"
            )
        }
    }

    func testMergeArtifactAccessibilityTypeKeepsActionsReachable() {
        app.launchArguments.append("--ui-test-merge-artifact-long")
        app.launchEnvironment["CHORAI_UI_TEST_MERGE_DYNAMIC_TYPE"] = "AX5"
        app.launchEnvironment["CHORAI_UI_TEST_MERGE_SESSION_SCOPE"] =
            "\(name).stable"
        app.launch()

        XCTAssertTrue(waitFor("screen.merge.artifact").exists)
        captureMergeVisual("artifact-notable-long-dynamic-type")
        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 3))
        let actions = [
            waitForButton("merge.artifact.discard"),
            waitForButton("merge.artifact.accept"),
        ]
        for action in actions {
            XCTAssertTrue(action.isHittable)
            XCTAssertGreaterThanOrEqual(action.frame.width, 44)
            XCTAssertGreaterThanOrEqual(action.frame.height, 44)
            XCTAssertGreaterThanOrEqual(action.frame.minY, window.frame.minY)
            XCTAssertLessThanOrEqual(action.frame.maxY, window.frame.maxY)
        }
        let editor = waitFor("merge.artifact.editor")
        XCTAssertTrue(editor.isHittable)
        let tagViewport = waitFor("merge.artifact.tags")
        let syncState = waitFor("merge.artifact.sync-state")
        let actionTop = actions.map(\.frame.minY).min() ?? window.frame.maxY
        XCTAssertLessThanOrEqual(
            editor.frame.maxY,
            tagViewport.frame.minY - 8,
            "AX editor and tag row must remain separate; "
                + "editor=\(editor.frame), tags=\(tagViewport.frame)"
        )
        XCTAssertLessThanOrEqual(
            syncState.frame.maxY,
            editor.frame.minY - 8,
            "AX sync state must precede the editor without overlap; "
                + "sync=\(syncState.frame), editor=\(editor.frame)"
        )
        XCTAssertLessThanOrEqual(
            syncState.frame.maxY,
            actionTop - 8,
            "AX sync state must be fully visible above the pinned actions; "
                + "sync=\(syncState.frame), actionTop=\(actionTop)"
        )
        XCTAssertGreaterThanOrEqual(syncState.frame.minY, window.frame.minY)
        // At AX5 the outer surface scrolls; the editor and tags do not need
        // to fit at once. Drag outside the nested WebKit editor to reveal tags.
        for _ in 0..<5 {
            if tagViewport.frame.maxY <= actionTop - 8 {
                break
            }
            let start = window.coordinate(
                withNormalizedOffset: CGVector(dx: 0.98, dy: 0.72)
            )
            let end = window.coordinate(
                withNormalizedOffset: CGVector(dx: 0.98, dy: 0.28)
            )
            start.press(forDuration: 0.05, thenDragTo: end)
        }
        XCTAssertGreaterThanOrEqual(tagViewport.frame.minY, window.frame.minY)
        XCTAssertLessThanOrEqual(
            tagViewport.frame.maxY,
            actionTop - 8,
            "AX tags must scroll fully above the pinned actions"
        )
        let addTag = waitForButton("merge.artifact.add-tag")
        if !addTag.isHittable || addTag.frame.maxX > tagViewport.frame.maxX {
            tagViewport.swipeLeft()
        }
        XCTAssertTrue(addTag.isHittable)
        XCTAssertGreaterThanOrEqual(addTag.frame.minX, tagViewport.frame.minX)
        XCTAssertLessThanOrEqual(addTag.frame.maxX, tagViewport.frame.maxX)
        for action in actions {
            XCTAssertTrue(action.isHittable)
            XCTAssertGreaterThanOrEqual(action.frame.width, 44)
            XCTAssertGreaterThanOrEqual(action.frame.height, 44)
        }
        captureMergeVisual("artifact-accessibility-tags-and-pinned-actions")
    }

    func testMergeArtifactLocksEditorDuringDelayedAccept() {
        app.launchArguments.append("--ui-test-merge-artifact")
        app.launchEnvironment[
            "CHORAI_UI_TEST_MERGE_COMMIT_DELAY_NANOSECONDS"
        ] = "5000000000"
        app.launchEnvironment[
            "CHORAI_UI_TEST_MERGE_COMMIT_SHOULD_FAIL"
        ] = "1"
        app.launchEnvironment["CHORAI_UI_TEST_MERGE_SESSION_SCOPE"] =
            "\(name).stable"
        app.launch()

        let editor = waitFor("merge.artifact.editor")
        XCTAssertTrue(editor.isHittable)
        let accept = waitForButton("merge.artifact.accept")
        waitForEnabled(accept).tap()

        let accepting = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label CONTAINS %@", "Accepting"),
            object: accept
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [accepting], timeout: 5),
            .completed
        )
        let commitCount = waitFor("fixture.merge.commit-call-count")
        let oneCommit = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label == %@", "1"),
            object: commitCount
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [oneCommit], timeout: 5),
            .completed
        )
        XCTAssertTrue(waitFor("screen.merge.artifact").exists)
        waitForAccessibilityValue(
            "merge.artifact.editor",
            expected: "Locked"
        )
        app.coordinate(
            withNormalizedOffset: CGVector(dx: 0, dy: 0)
        ).withOffset(
            CGVector(dx: editor.frame.midX, dy: editor.frame.midY)
        ).tap()
        XCTAssertFalse(app.keyboards.firstMatch.waitForExistence(timeout: 0.5))

        let failureState = waitFor("merge.artifact.sync-state")
        let failed = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label CONTAINS %@", "didn’t finish"),
            object: failureState
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [failed], timeout: 10),
            .completed
        )
        waitForAccessibilityValue(
            "merge.artifact.editor",
            expected: "Preview"
        )
        editor.coordinate(
            withNormalizedOffset: CGVector(dx: 0.35, dy: 0.35)
        ).tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(commitCount.label, "1")
    }

    func testMergeArtifactDiscardRequiresConfirmation() {
        app.launchArguments.append("--ui-test-merge-artifact")
        app.launchEnvironment[
            "CHORAI_UI_TEST_MERGE_CANCEL_DELAY_NANOSECONDS"
        ] = "5000000000"
        app.launchEnvironment[
            "CHORAI_UI_TEST_MERGE_CANCEL_SHOULD_FAIL"
        ] = "1"
        app.launchEnvironment["CHORAI_UI_TEST_MERGE_SESSION_SCOPE"] =
            "\(name).stable"
        app.launch()

        let editor = waitFor("merge.artifact.editor")
        let cancelCount = waitFor("fixture.merge.cancel-call-count")
        XCTAssertEqual(cancelCount.label, "0")
        captureVisual("fidelity-merge-result")
        waitForButton("merge.artifact.discard").tap()
        let dialog = app.sheets["Discard Merge?"]
        XCTAssertTrue(dialog.waitForExistence(timeout: 5))
        XCTAssertEqual(cancelCount.label, "0")
        let dismissRegion = app.descendants(matching: .any)[
            "PopoverDismissRegion"
        ]
        XCTAssertTrue(dismissRegion.waitForExistence(timeout: 2))
        dismissRegion.tap()
        let dismissed = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"),
            object: dialog
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [dismissed], timeout: 2),
            .completed
        )

        XCTAssertTrue(waitFor("screen.merge.artifact").exists)
        XCTAssertEqual(cancelCount.label, "0")
        waitForButton("merge.artifact.discard").tap()
        XCTAssertTrue(dialog.waitForExistence(timeout: 5))
        let confirmDiscard = dialog.buttons["Discard"]
        XCTAssertTrue(confirmDiscard.waitForExistence(timeout: 2))
        confirmDiscard.tap()

        let oneCancel = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label == %@", "1"),
            object: cancelCount
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [oneCancel], timeout: 5),
            .completed
        )
        waitForAccessibilityValue(
            "merge.artifact.editor",
            expected: "Locked"
        )
        app.coordinate(
            withNormalizedOffset: CGVector(dx: 0, dy: 0)
        ).withOffset(
            CGVector(dx: editor.frame.midX, dy: editor.frame.midY)
        ).tap()
        XCTAssertFalse(app.keyboards.firstMatch.waitForExistence(timeout: 0.5))

        let failureState = waitFor("merge.artifact.sync-state")
        let failed = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label CONTAINS %@", "didn’t finish"),
            object: failureState
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [failed], timeout: 10),
            .completed
        )
        waitForAccessibilityValue(
            "merge.artifact.editor",
            expected: "Preview"
        )
        editor.coordinate(
            withNormalizedOffset: CGVector(dx: 0.35, dy: 0.35)
        ).tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        XCTAssertEqual(cancelCount.label, "1")
    }

    func testMergeArtifactBackRetainsLossyDraftAndCompletedTag() {
        app.launchArguments.append("--ui-test-merge-artifact")
        app.launchEnvironment[
            "CHORAI_UI_TEST_MERGE_LOSSY_PASSTHROUGH"
        ] = "1"
        app.launchEnvironment["CHORAI_UI_TEST_MERGE_SESSION_SCOPE"] =
            "\(name).stable"
        app.launch()

        let editor = waitFor("merge.artifact.editor")
        let quote = app.staticTexts["Preserved passthrough quote"]
        XCTAssertTrue(quote.waitForExistence(timeout: 10))
        for _ in 0..<3 where
            quote.frame.minY < editor.frame.minY
                || quote.frame.maxY > editor.frame.maxY {
            editor.swipeUp()
        }
        XCTAssertGreaterThanOrEqual(quote.frame.minY, editor.frame.minY)
        XCTAssertLessThanOrEqual(quote.frame.maxY, editor.frame.maxY)
        app.coordinate(
            withNormalizedOffset: CGVector(dx: 0, dy: 0)
        ).withOffset(
            CGVector(dx: quote.frame.midX, dy: quote.frame.midY)
        ).tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 5))
        app.typeText(" mutated")

        let syncState = waitFor("merge.artifact.sync-state")
        let rejected = XCTNSPredicateExpectation(
            predicate: NSPredicate(
                format: "label CONTAINS %@",
                "without losing information"
            ),
            object: syncState
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [rejected], timeout: 5),
            .completed
        )

        editor.swipeDown()
        let keyboard = app.keyboards.firstMatch
        let keyboardDismissed = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"),
            object: keyboard
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [keyboardDismissed], timeout: 5),
            .completed
        )
        waitForButton("merge.artifact.add-tag").tap()
        let tagInput = waitFor("merge.artifact.tag-input")
        tagInput.typeText("pending-back-tag")
        XCTAssertEqual(tagInput.value as? String, "pending-back-tag")

        waitForButton("merge.artifact.back").tap()

        XCTAssertFalse(
            app.buttons["merge.task-rail"].waitForExistence(timeout: 2),
            "A rejected snapshot must not minimize the artifact"
        )
        XCTAssertTrue(waitFor("screen.merge.artifact").exists)
        XCTAssertTrue(
            waitFor("merge.artifact.tag.pending-back-tag").exists,
            "Back completes the pending tag before snapshot capture and retains it on failure"
        )
        XCTAssertTrue(
            waitFor("merge.artifact.sync-state").label.contains(
                "without losing information"
            )
        )
    }

    func testMergeArtifactRetriesTimeoutWithExactPendingOperation() {
        app.launchArguments.append("--ui-test-merge-artifact")
        app.launchEnvironment[
            "CHORAI_UI_TEST_MERGE_SAVE_FAILS_ONCE_TIMEOUT"
        ] = "1"
        app.launchEnvironment["CHORAI_UI_TEST_MERGE_SESSION_SCOPE"] =
            "\(name).stable"
        app.launch()

        let accept = waitForButton("merge.artifact.accept")
        waitForEnabled(accept)
        waitForButton("merge.artifact.tag.Design").tap()

        let retry = waitForButton("merge.artifact.retry-sync", timeout: 10)
        XCTAssertFalse(accept.isEnabled)
        XCTAssertEqual(waitFor("fixture.merge.save-call-count").label, "1")
        retry.tap()

        let twoSaves = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label == %@", "2"),
            object: waitFor("fixture.merge.save-call-count")
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [twoSaves], timeout: 5),
            .completed
        )
        XCTAssertEqual(
            waitFor("fixture.merge.retry-same-payload").label,
            "true"
        )
        XCTAssertEqual(
            waitFor("fixture.merge.retry-same-key").label,
            "true"
        )
        let saved = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label == %@", "Saved"),
            object: waitFor("merge.artifact.sync-state")
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [saved], timeout: 5),
            .completed
        )
        waitForEnabled(accept)
        waitForMissing("merge.artifact.retry-sync")
    }

    func testMergeArtifactCleanConflictAdoptsCanonicalServerDraftBeforeAccept() {
        app.launchArguments.append("--ui-test-merge-artifact")
        app.launchEnvironment[
            "CHORAI_UI_TEST_MERGE_SAVE_CONFLICTS_ONCE_WITH_REMOTE"
        ] = "1"
        app.launchEnvironment[
            "CHORAI_UI_TEST_MERGE_SAVE_CONFLICT_DELAY_NANOSECONDS"
        ] = "10000000000"
        app.launchEnvironment["CHORAI_UI_TEST_MERGE_SESSION_SCOPE"] =
            "\(name).stable"
        app.launch()

        XCTAssertTrue(
            app.staticTexts["A durable merged insight"]
                .waitForExistence(timeout: 10)
        )
        waitForButton("merge.artifact.tag.Nature").tap()
        waitForMissing("merge.artifact.tag.Nature")

        let saveCount = waitFor("fixture.merge.save-call-count")
        let firstSaveStarted = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label == %@", "1"),
            object: saveCount
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [firstSaveStarted], timeout: 5),
            .completed
        )

        waitForButton("merge.artifact.add-tag").tap()
        waitFor("merge.artifact.tag-input").typeText("Nature\n")
        XCTAssertTrue(waitForButton("merge.artifact.tag.Nature").exists)
        XCTAssertEqual(
            waitFor("fixture.merge.draft-matches-artifact-document").label,
            "true"
        )
        XCTAssertEqual(
            waitFor("fixture.merge.draft-matches-artifact-tags").label,
            "true",
            "The local draft must be back at acknowledged A before 409"
        )

        let saved = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label == %@", "Saved"),
            object: waitFor("merge.artifact.sync-state")
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [saved], timeout: 10),
            .completed,
            "The clean 409 path must auto-adopt the canonical server draft"
        )
        XCTAssertEqual(saveCount.label, "1")

        XCTAssertTrue(
            app.staticTexts["Server canonical revision B"]
                .waitForExistence(timeout: 5),
            "The editor must reproject the clean server document"
        )
        XCTAssertTrue(waitForButton("merge.artifact.tag.Remote").exists)
        XCTAssertTrue(waitForButton("merge.artifact.tag.Canonical").exists)
        XCTAssertFalse(app.buttons["merge.artifact.tag.Design"].exists)
        XCTAssertFalse(app.buttons["merge.artifact.tag.Nature"].exists)

        waitForEnabled(waitForButton("merge.artifact.accept")).tap()
        let committed = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label == %@", "1"),
            object: waitFor("fixture.merge.commit-call-count")
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [committed], timeout: 5),
            .completed
        )
        XCTAssertEqual(
            saveCount.label,
            "1",
            "Accept must not PUT the stale local projection over revision B"
        )
    }

    func testMergeArtifactCleanConflictPreservesPendingTagOnServerReprojection() {
        app.launchArguments.append("--ui-test-merge-artifact")
        app.launchEnvironment[
            "CHORAI_UI_TEST_MERGE_SAVE_CONFLICTS_ONCE_WITH_REMOTE"
        ] = "1"
        app.launchEnvironment[
            "CHORAI_UI_TEST_MERGE_SAVE_CONFLICT_DELAY_NANOSECONDS"
        ] = "16000000000"
        app.launchEnvironment["CHORAI_UI_TEST_MERGE_SESSION_SCOPE"] =
            "\(name).stable"
        app.launch()

        XCTAssertTrue(
            app.staticTexts["A durable merged insight"]
                .waitForExistence(timeout: 10)
        )
        waitForButton("merge.artifact.tag.Nature").tap()
        waitForMissing("merge.artifact.tag.Nature")

        let saveCount = waitFor("fixture.merge.save-call-count")
        let firstSaveStarted = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label == %@", "1"),
            object: saveCount
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [firstSaveStarted], timeout: 5),
            .completed
        )
        waitForButton("merge.artifact.add-tag").tap()
        waitFor("merge.artifact.tag-input").typeText("Nature\n")
        XCTAssertTrue(waitForButton("merge.artifact.tag.Nature").exists)
        XCTAssertEqual(
            waitFor("fixture.merge.draft-matches-artifact-document").label,
            "true"
        )
        XCTAssertEqual(
            waitFor("fixture.merge.draft-matches-artifact-tags").label,
            "true",
            "The Store draft must be clean A before server adoption"
        )

        waitForButton("merge.artifact.add-tag").tap()
        let pendingTag = waitFor("merge.artifact.tag-input")
        pendingTag.typeText("LocalAfterServer")
        XCTAssertEqual(pendingTag.value as? String, "LocalAfterServer")

        let saved = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label == %@", "Saved"),
            object: waitFor("merge.artifact.sync-state")
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [saved], timeout: 15),
            .completed
        )
        XCTAssertTrue(
            app.staticTexts["Server canonical revision B"]
                .waitForExistence(timeout: 5)
        )
        let preservedTag = waitFor("merge.artifact.tag-input", timeout: 3)
        XCTAssertEqual(
            preservedTag.value as? String,
            "LocalAfterServer",
            "Automatic server adoption must retain controller-only tag input"
        )
        XCTAssertTrue(waitForButton("merge.artifact.tag.Remote").exists)
        XCTAssertTrue(waitForButton("merge.artifact.tag.Canonical").exists)

        preservedTag.typeText("\n")
        XCTAssertTrue(
            waitForButton("merge.artifact.tag.LocalAfterServer").exists
        )
        let secondSave = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label == %@", "2"),
            object: saveCount
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [secondSave], timeout: 5),
            .completed
        )
        XCTAssertEqual(
            waitFor("fixture.merge.second-save-uses-server-base").label,
            "true",
            "The preserved tag must save on top of canonical revision B"
        )

        let savedAgain = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label == %@", "Saved"),
            object: waitFor("merge.artifact.sync-state")
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [savedAgain], timeout: 5),
            .completed
        )
        waitForEnabled(waitForButton("merge.artifact.accept")).tap()
        let committed = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label == %@", "1"),
            object: waitFor("fixture.merge.commit-call-count")
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [committed], timeout: 5),
            .completed
        )
        XCTAssertEqual(saveCount.label, "2")
    }

    func testNativeOnboardingFixtureCompletesLibraryTipFromItsRealTarget() {
        app.launchArguments.append("--ui-test-native-onboarding")
        app.launch()

        let tip = waitFor("onboarding.tip.library", timeout: 3)
        XCTAssertEqual(tip.label, "Tap + to capture your first note.")
        XCTAssertFalse(app.buttons["onboarding.tip.dismiss"].exists)
        XCTAssertFalse(app.buttons["onboarding.tip.acknowledge"].exists)

        waitForButton("onboarding.fixture.library.target", timeout: 3).tap()

        waitForMissing("onboarding.tip.library", timeout: 3)
        XCTAssertEqual(
            waitFor("onboarding.fixture.library.outcome", timeout: 3).label,
            "completed"
        )
    }

    func testNativeOnboardingFixtureSilentlyDismissesLibraryTipOutsideTarget() {
        app.launchArguments.append("--ui-test-native-onboarding")
        app.launch()

        waitFor("onboarding.tip.library", timeout: 3)
        waitForButton("onboarding.fixture.library.outside", timeout: 3).tap()

        waitForMissing("onboarding.tip.library", timeout: 3)
        XCTAssertEqual(
            waitFor("onboarding.fixture.library.outcome", timeout: 3).label,
            "dismissed"
        )
    }

    func testNativeOnboardingCalloutTapIsInert() {
        app.launchArguments.append("--ui-test-native-onboarding")
        app.launch()

        let tip = waitFor("onboarding.tip.library", timeout: 3)
        tip.tap()

        XCTAssertTrue(tip.exists)
        XCTAssertEqual(
            waitFor("onboarding.fixture.library.outcome", timeout: 3).label,
            "eligible"
        )
    }

    func testPrivateBetaEntryUsesTheCurrentSignupSystemWithoutDuplicateCode() {
        launchPrivateBetaEntry(fixture: "available")
        captureVisual("remediation-private-beta")

        replaceShortFixtureText("private-beta.code", with: "CRAI-7KQ9")
        waitForButton("private-beta.continue", timeout: 3).tap()

        waitFor("signup.email", timeout: 3)
        waitForButton("signup.continue", timeout: 3)
        waitForButton("auth.google", timeout: 3)
        waitForButton("auth.apple", timeout: 3)
        XCTAssertFalse(app.descendants(matching: .any)["signup.access-code"].exists)
        captureVisual("remediation-sign-up")
    }

    func testPrivateBetaEntryRejectsMalformedCodeBeforeRegistration() {
        launchPrivateBetaEntry(fixture: "available")

        replaceShortFixtureText("private-beta.code", with: "SHORT")
        waitForButton("private-beta.continue", timeout: 3).tap()

        XCTAssertEqual(
            waitFor("private-beta.message", timeout: 3).label,
            "Enter a valid Product Access Code."
        )
        XCTAssertFalse(app.descendants(matching: .any)["signup.email"].exists)
    }

    func testPrivateBetaEntryRejectsAuthoritativelyInvalidCodeBeforeSignup() {
        launchPrivateBetaEntry(
            fixture: "invalid",
            storedCode: "CRAI-BR8K"
        )

        XCTAssertEqual(
            waitFor("private-beta.code").value as? String,
            "CRAI-BR8K",
            "The pending code must be restored before the authoritative check"
        )
        waitForButton("private-beta.continue", timeout: 3).tap()

        XCTAssertEqual(
            waitFor("private-beta.message", timeout: 3).label,
            "This Product Access Code is invalid or no longer available."
        )
        XCTAssertEqual(
            waitFor("private-beta.fixture.saved-code", timeout: 3).label,
            "<empty>"
        )
        XCTAssertFalse(app.descendants(matching: .any)["signup.email"].exists)
    }

    func testPrivateBetaEntryShowsRateLimitWithoutClearingPendingCode() {
        launchPrivateBetaEntry(
            fixture: "rate_limited",
            storedCode: "CRAI-7KQ9"
        )

        waitForButton("private-beta.continue", timeout: 3).tap()

        XCTAssertEqual(
            waitFor("private-beta.message", timeout: 3).label,
            "Too many checks. Try again in 37 seconds."
        )
        XCTAssertEqual(
            waitFor("private-beta.fixture.saved-code", timeout: 3).label,
            "CRAI-7KQ9"
        )
    }

    func testPrivateBetaEntryShowsTemporaryFailureWithoutClearingPendingCode() {
        launchPrivateBetaEntry(
            fixture: "unavailable",
            storedCode: "CRAI-7KQ9"
        )

        waitForButton("private-beta.continue", timeout: 3).tap()

        XCTAssertEqual(
            waitFor("private-beta.message", timeout: 3).label,
            "Code verification is temporarily unavailable. Try again."
        )
        XCTAssertEqual(
            waitFor("private-beta.fixture.saved-code", timeout: 3).label,
            "CRAI-7KQ9"
        )
    }

    func testPrivateBetaEntryDisablesDuplicateSubmissionWhileChecking() {
        launchPrivateBetaEntry(fixture: "delayed_available")
        replaceShortFixtureText("private-beta.code", with: "CRAI-7KQ9")

        let button = waitForButton("private-beta.continue", timeout: 3)
        button.tap()

        waitFor("private-beta.checking", timeout: 3)
        XCTAssertFalse(button.isEnabled)
        waitForLabel(
            "private-beta.fixture.call-count",
            expected: "1",
            timeout: 3
        )
        waitFor("signup.email", timeout: 7)
    }

    func testPrivateBetaEntryCancellationDoesNotPersistOrNavigateAfterLateSuccess() {
        launchPrivateBetaEntry(fixture: "late_available_after_cancellation")
        replaceShortFixtureText("private-beta.code", with: "CRAI-7KQ9")
        waitForButton("private-beta.continue", timeout: 3).tap()
        waitFor("private-beta.checking", timeout: 3)

        waitForButton("private-beta.fixture.cancel", timeout: 3).tap()
        waitFor("private-beta.fixture-host", timeout: 3)
        waitForLabel(
            "private-beta.fixture.late-completion-count",
            expected: "1",
            timeout: 3
        )

        XCTAssertEqual(
            waitFor("private-beta.fixture.saved-code", timeout: 3).label,
            "<empty>"
        )
        XCTAssertFalse(app.descendants(matching: .any)["signup.email"].exists)
    }

    func testProfilePrimarySurfaceKeepsResponsiveWindowGutter() {
        launchProfileTestRoute(actorID: "act_45ea902d-5bc3-49")

        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 10))
        let surface = waitFor("profile.primary-surface")

        XCTAssertGreaterThanOrEqual(surface.frame.minX, window.frame.minX + 15)
        XCTAssertLessThanOrEqual(surface.frame.maxX, window.frame.maxX - 15)
        XCTAssertLessThan(surface.frame.width, window.frame.width)
        captureVisual("profile-responsive-gutter")
    }

    func testCardEditorShellEmptyHierarchyIsHeaderlessAndAccessible() {
        launchCardEditorFixture(mode: "empty")

        let content = waitFor("cardEditorContent")
        let tags = waitFor("cardEditorTagsRow")
        XCTAssertLessThan(content.frame.maxY, tags.frame.minY)
        XCTAssertFalse(
            app.descendants(matching: .any)["cardEditorLinksRow"].exists,
            "An empty editor must omit the related-notes section"
        )
        XCTAssertFalse(app.descendants(matching: .any)["cardEditorHeader"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["cardEditorTitleField"].exists)

        let structuralIdentifiers = [
            "cardEditorContent",
            "cardEditorTagsRow",
        ]
        let accessibilityOrder = app.descendants(matching: .any)
            .matching(
                NSPredicate(
                    format: "identifier IN %@",
                    structuralIdentifiers
                )
            )
            .allElementsBoundByIndex
            .map(\.identifier)
        XCTAssertEqual(accessibilityOrder, structuralIdentifiers)

        let back = waitForButton("cardEditorLeadingAction")
        let privacy = waitForButton("cardEditorPrivacyButton")
        let more = waitForButton("cardEditorMoreButton")
        let addTag = waitForButton("cardEditorAddTag")
        for (identifier, control) in [
            ("cardEditorLeadingAction", back),
            ("cardEditorPrivacyButton", privacy),
            ("cardEditorMoreButton", more),
            ("cardEditorAddTag", addTag),
        ] {
            assertPrimaryControl(control, identifier: identifier)
        }
        assertReadingOrder(back, before: privacy)
        assertReadingOrder(privacy, before: more)
        XCTAssertEqual(privacy.label, "Make Public")
        XCTAssertEqual(privacy.value as? String, "Private")
        captureVisual("card-editor-empty")
        captureVisual("card-editor-top-controls")
    }

    func testCardEditorLeadingControlChangesFromBackToSaveAndBack() {
        launchCardEditorFixture(mode: "empty")

        let leading = waitForButton("cardEditorLeadingAction")
        XCTAssertEqual(leading.label, "Close note")
        waitForButton("cardEditorPrivacyButton").tap()
        waitForLabel("cardEditorLeadingAction", expected: "Save note")

        saveCardEditor()

        waitForLabel("cardEditorLeadingAction", expected: "Close note")
        XCTAssertTrue(exists("cardEditorContent", timeout: 2))
        XCTAssertFalse(
            app.descendants(matching: .any)["cardEditorSave"].exists
        )

        waitForButton("cardEditorLeadingAction").tap()
        waitForMissing("cardEditorContent", timeout: 30)
    }

    func testCardEditorShellPopulatedLinksAreCollapsedThenExpanded() {
        launchCardEditorFixture(mode: "populated")

        let lastTag = waitFor("cardEditorTag.research")
        let tools = waitForButton("cardEditorTools")
        assertReadingOrder(lastTag, before: tools)
        assertPrimaryControl(tools, identifier: "cardEditorTools")

        let disclosure = waitForButton("cardEditorLinksDisclosure")
        assertPrimaryControl(
            disclosure,
            identifier: "cardEditorLinksDisclosure"
        )
        XCTAssertEqual(disclosure.label, "Related notes")
        XCTAssertEqual(disclosure.value as? String, "Collapsed")
        for identifier in [
            cardEditorFixtureLinkIdentifier("ast_fixture_a"),
            cardEditorFixtureLinkIdentifier("ast_fixture_b"),
            cardEditorFixtureLinkIdentifier(
                "ast_fixture_source",
                sourceID: "ast_fixture_c"
            ),
            cardEditorFixtureLinkIdentifier("ast_fixture_d"),
            cardEditorFixtureLinkIdentifier("ast_fixture_e"),
        ] {
            XCTAssertFalse(
                app.descendants(matching: .any)[identifier].exists,
                "Related rows must stay hidden while collapsed"
            )
        }
        XCTAssertFalse(app.descendants(matching: .any)["cardEditorAddLink"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["cardEditorLinkOverflow"].exists)
        captureVisual("card-editor-populated-collapsed")

        disclosure.tap()
        let firstLink = waitFor(cardEditorFixtureLinkIdentifier("ast_fixture_a"))
        let secondLink = waitFor(cardEditorFixtureLinkIdentifier("ast_fixture_b"))
        let thirdLink = waitFor(
            cardEditorFixtureLinkIdentifier(
                "ast_fixture_source",
                sourceID: "ast_fixture_c"
            )
        )
        let fourthLink = waitFor(cardEditorFixtureLinkIdentifier("ast_fixture_d"))
        let fifthLink = waitFor(cardEditorFixtureLinkIdentifier("ast_fixture_e"))
        assertReadingOrder(firstLink, before: secondLink)
        assertReadingOrder(secondLink, before: thirdLink)
        assertReadingOrder(thirdLink, before: fourthLink)
        assertReadingOrder(fourthLink, before: fifthLink)
        XCTAssertEqual(disclosure.value as? String, "Expanded")
        XCTAssertFalse(
            app.buttons[cardEditorFixtureLinkIdentifier("ast_fixture_a")].exists
        )
        captureVisual("card-editor-populated-expanded")
    }

    func testCardEditorShellBackgroundStopsBeforeMetadata() {
        launchCardEditorFixture(mode: "background")

        let content = waitFor("cardEditorContent")
        let tags = waitFor("cardEditorTagsRow")
        XCTAssertLessThan(content.frame.maxY, tags.frame.minY)
        for decorativeIdentifier in [
            "cardEditorBodyBackground",
            "cardEditorPendingBackgroundImage",
            "cardEditorBackgroundImage",
        ] {
            XCTAssertFalse(
                app.descendants(matching: .any)[decorativeIdentifier].exists,
                "Decorative background layers must stay out of accessibility"
            )
        }
        captureVisual("card-editor-background")
    }

    func testCardEditorBackgroundDialogRemovesAndRestoresLocally() {
        launchCardEditorFixture(mode: "background")
        waitForButton("cardEditorMoreButton").tap()
        waitForEditorCardAction(
            "cardEditorBackgroundButton",
            requireHittable: true
        ).tap()

        let remove = waitForBackgroundDialogButton(
            "cardEditorRemoveBackgroundButton"
        )
        XCTAssertTrue(
            waitForBackgroundDialogButton(
                "cardEditorReplaceBackgroundButton"
            ).exists
        )
        remove.tap()
        waitForLabel("cardEditorLeadingAction", expected: "Save note")

        waitForButton("cardEditorMoreButton").tap()
        waitForEditorCardAction(
            "cardEditorBackgroundButton",
            requireHittable: true
        ).tap()
        XCTAssertTrue(
            waitForBackgroundDialogButton(
                "cardEditorRestoreBackgroundButton"
            ).exists
        )
        waitForBackgroundDialogButton(
            "cardEditorRestoreBackgroundButton"
        ).tap()
        waitForLabel("cardEditorLeadingAction", expected: "Close note")

        waitForButton("cardEditorMoreButton").tap()
        waitForEditorCardAction(
            "cardEditorBackgroundButton",
            requireHittable: true
        ).tap()
        dismissBackgroundActionDialog()
        waitForLabel("cardEditorLeadingAction", expected: "Close note")
    }

    func testCardEditorLegacyHTMLRendersWithoutLiteralMarkup() {
        launchCardEditorFixture(mode: "legacy-html")

        let renderedLegacyText = app.staticTexts.matching(
            NSPredicate(format: "label CONTAINS[c] %@", "Legacy")
        ).firstMatch
        XCTAssertTrue(
            renderedLegacyText.waitForExistence(timeout: 20),
            "Legacy HTML content did not hydrate into visible editor text"
        )
        for fragment in ["Legacy", "rich", "text"] {
            XCTAssertTrue(
                app.staticTexts.matching(
                    NSPredicate(format: "label CONTAINS[c] %@", fragment)
                ).firstMatch.waitForExistence(timeout: 10),
                "Missing hydrated legacy text fragment: \(fragment)"
            )
        }
        for literalTag in ["<p>", "</p>", "<strong>", "</strong>"] {
            XCTAssertFalse(
                app.descendants(matching: .any).matching(
                    NSPredicate(format: "label CONTAINS %@", literalTag)
                ).firstMatch.exists,
                "Legacy HTML tag appeared as literal text: \(literalTag)"
            )
        }
        captureVisual("card-editor-legacy-html")
    }

    func testCardEditorBridgeFailureFallbackRetriesIntoFreshWebView() {
        app.launchArguments.append("--ui-test-card-editor-shell")
        app.launchEnvironment["CHORAI_CARD_EDITOR_FIXTURE_MODE"] =
            "bridge-failure"
        app.launch()

        waitFor("screen.card-editor-shell")
        XCTAssertTrue(waitFor("cardEditorBridgeFailureFallback").isHittable)
        XCTAssertTrue(waitFor("cardEditorBridgeFailureNotice").isHittable)
        XCTAssertFalse(
            app.descendants(matching: .any)["cardEditorBodyWebView"].exists
        )
        let leading = waitForButton("cardEditorLeadingAction")
        XCTAssertEqual(leading.label, "Close note")
        XCTAssertTrue(leading.isEnabled)
        let retry = waitForButton("cardEditorBridgeRetry")
        assertPrimaryControl(retry, identifier: "cardEditorBridgeRetry")
        captureVisual("card-editor-bridge-failure")

        retry.tap()
        XCTAssertTrue(
            waitFor("cardEditorBodyWebView", timeout: 20).isHittable,
            "Retry must mount a fresh body WebView"
        )
        waitForEnabled(leading, timeout: 20)
        XCTAssertFalse(
            app.descendants(matching: .any)["cardEditorBridgeFailureNotice"]
                .exists
        )
        captureVisual("card-editor-bridge-recovered")
    }

    func testCardEditorShellCompatibilityBlockIsReadOnlyAndCannotSave() {
        launchCardEditorFixture(mode: "blocked")

        XCTAssertTrue(waitFor("cardEditorCompatibilityNotice").isHittable)
        XCTAssertEqual(
            waitFor("cardEditorReadOnlyFallback").label,
            "A note from a newer editor"
        )
        XCTAssertFalse(
            app.descendants(matching: .any)["cardEditorBodyWebView"].exists
        )
        let leading = waitForButton("cardEditorLeadingAction")
        XCTAssertEqual(leading.label, "Close note")
        XCTAssertTrue(leading.isEnabled)
        XCTAssertFalse(waitForButton("cardEditorTools").isEnabled)
        XCTAssertFalse(waitForButton("cardEditorTag.archive").isEnabled)
        XCTAssertFalse(app.descendants(matching: .any)["cardEditorAddLink"].exists)
        XCTAssertFalse(app.buttons["cardEditorFormatBold"].exists)
        XCTAssertTrue(leading.isEnabled)

        let disclosure = waitForButton("cardEditorLinksDisclosure")
        XCTAssertEqual(disclosure.value as? String, "Collapsed")
        disclosure.tap()
        XCTAssertTrue(
            waitFor("cardEditorLink.ast_blocked--ast_blocked_target").exists
        )
        XCTAssertEqual(disclosure.value as? String, "Expanded")
        XCTAssertFalse(
            app.buttons["cardEditorLink.ast_blocked--ast_blocked_target"].exists
        )
        XCTAssertFalse(
            app.descendants(matching: .any)["cardEditorLinksSheet"].exists
        )

        let privacy = waitForButton("cardEditorPrivacyButton")
        let more = waitForButton("cardEditorMoreButton")
        XCTAssertFalse(privacy.isEnabled)
        XCTAssertFalse(more.isEnabled)
        assertReadingOrder(privacy, before: more)
        XCTAssertFalse(
            app.descendants(matching: .any)["cardEditorActionsOverlay"].exists
        )
        captureVisual("card-editor-compatibility-blocked")
    }

    func testCardEditorFormattingBarPinsPhotoAndTagAndReflectsSelection() throws {
        launchCardEditorFixture(mode: "keyboard")

        let body = waitFor("cardEditorBodyWebView")
        body.coordinate(
            withNormalizedOffset: CGVector(dx: 0.25, dy: 0.04)
        ).tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10))
        let formattingBar = waitFor("cardEditorFormattingBar")
        let photo = waitForButton("cardEditorFormatInlineImage")
        let tag = waitForButton("cardEditorAddTag")
        let paragraph = waitForButton("cardEditorFormatParagraph")
        let heading2 = waitForButton("cardEditorFormatHeading2")
        let bold = waitForButton("cardEditorFormatBold")
        XCTAssertLessThan(photo.frame.maxX, tag.frame.minX)
        XCTAssertLessThan(tag.frame.maxX, paragraph.frame.minX)
        XCTAssertFalse(
            app.descendants(matching: .any)["cardEditorKeyboardDismiss"].exists,
            "Keyboard dismissal must use native gestures, not a redundant toolbar action"
        )
        XCTAssertEqual(
            app.buttons.matching(identifier: "cardEditorFormatInlineImage").count,
            1,
            "Photo must be exposed exactly once while the body is focused"
        )
        XCTAssertEqual(heading2.value as? String, "selected")
        XCTAssertEqual(bold.value as? String, "selected")
        for (identifier, element) in [
            ("cardEditorFormatInlineImage", photo),
            ("cardEditorAddTag", tag),
            ("cardEditorFormatParagraph", paragraph),
            ("cardEditorFormatHeading2", heading2),
            ("cardEditorFormatBold", bold),
        ] {
            assertPrimaryControl(element, identifier: identifier)
        }

        let fixedPhotoFrame = photo.frame
        let fixedTagFrame = tag.frame
        let formattingStrip = formattingBar.scrollViews.firstMatch
        XCTAssertTrue(
            formattingStrip.waitForExistence(timeout: 2),
            "The formatting bar must expose its horizontal command strip"
        )
        XCTAssertGreaterThanOrEqual(
            formattingStrip.frame.minX,
            tag.frame.maxX,
            "The formatting strip must begin after the fixed Photo and Tag controls"
        )
        XCTAssertTrue(
            formattingBar.frame.insetBy(dx: -1, dy: -1)
                .contains(formattingStrip.frame),
            "The formatting gesture must be scoped to the strip inside the formatting bar"
        )

        let checklist = app.buttons["cardEditorFormatChecklist"]
        XCTAssertFalse(
            checklist.isHittable,
            "The later command must begin outside the visible strip"
        )
        for _ in 0..<4 where !checklist.isHittable {
            formattingStrip.swipeLeft()
        }

        XCTAssertTrue(
            checklist.isHittable,
            "Horizontally scrolling the formatting strip must reveal later commands"
        )
        for (identifier, element, fixedFrame) in [
            ("cardEditorFormatInlineImage", photo, fixedPhotoFrame),
            ("cardEditorAddTag", tag, fixedTagFrame),
        ] {
            assertPrimaryControl(element, identifier: identifier)
            XCTAssertEqual(
                element.frame.minX,
                fixedFrame.minX,
                accuracy: 1,
                "\(identifier) must not move with the formatting strip"
            )
            XCTAssertEqual(
                element.frame.midY,
                fixedFrame.midY,
                accuracy: 1,
                "\(identifier) must remain on the fixed-control row"
            )
        }
        captureVisual("card-editor-formatting")

        dismissCardEditorKeyboardWithVerticalDrag()
        waitForMissing("cardEditorFormattingBar")
        XCTAssertFalse(app.buttons["cardEditorAddTag"].exists,
                       "Closing the keyboard leaves tag creation in the editor tools menu")
        waitForButton("cardEditorTools").tap()
        XCTAssertTrue(waitForButton("cardEditorToolsAddTag").isHittable)
        XCTAssertTrue(waitForButton("cardEditorToolsFormat").isHittable)
    }

    func testCardEditorInlineImageChooserDismissesKeyboardAndShowsSources() {
        launchCardEditorFixture(mode: "keyboard")

        let body = waitFor("cardEditorBodyWebView")
        body.coordinate(
            withNormalizedOffset: CGVector(dx: 0.25, dy: 0.04)
        ).tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10))
        waitForButton("cardEditorFormatInlineImage").tap()

        waitForElementToDisappear(app.keyboards.firstMatch)
        waitForMissing("cardEditorFormattingBar")
        let photoLibrary = app.buttons.matching(
            identifier: "cardEditorInlineImagePhotoLibrary"
        ).firstMatch
        XCTAssertTrue(photoLibrary.waitForExistence(timeout: 10))
        XCTAssertEqual(photoLibrary.label, "Photo Library")
        let camera = app.buttons.matching(
            identifier: "cardEditorInlineImageCamera"
        ).firstMatch
        XCTAssertTrue(camera.waitForExistence(timeout: 10))
        XCTAssertEqual(
            camera.label,
            "Take Photo — Unavailable on this device"
        )
        XCTAssertTrue(camera.isEnabled)
        XCTAssertTrue(camera.isHittable)
        captureVisual("card-editor-inline-image-sources")

        camera.tap()
        XCTAssertTrue(waitFor("cardEditorBodyWebView").exists)
    }

    func testWideTableCellBringsRowControlsIntoTheExistingBar() {
        launchCardEditorFixture(mode: "wide-table")
        let web = waitFor("cardEditorBodyWebView")
        XCTAssertTrue(app.textViews.firstMatch.waitForExistence(timeout: 12))
        let text = web.staticTexts["Music"].firstMatch
        XCTAssertTrue(text.waitForExistence(timeout: 10))
        let start = web.coordinate(withNormalizedOffset: .zero)
        let y = text.frame.midY - web.frame.minY
        start.withOffset(CGVector(dx: 285, dy: y)).press(forDuration: 0.08,
            thenDragTo: start.withOffset(CGVector(dx: 48, dy: y)))
        let owner = web.staticTexts["Jordan"].firstMatch
        XCTAssertTrue(owner.waitForExistence(timeout: 10))
        XCTAssertTrue(web.frame.contains(CGPoint(x: owner.frame.midX, y: owner.frame.midY)))
        owner.coordinate(withNormalizedOffset: CGVector(dx: 0.55, dy: 0.5)).tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 8))
        let add = waitForButton("cardEditorAddTableRow")
        let remove = waitForButton("cardEditorRemoveTableRow")
        XCTAssertTrue(add.isEnabled)
        XCTAssertFalse(remove.isEnabled)
        captureVisual("wide-table")
        add.tap()
        XCTAssertTrue(remove.wait(for: \.isEnabled, toEqual: true, timeout: 8))
        app.typeText("Another")
        remove.tap()
        XCTAssertTrue(remove.wait(for: \.isEnabled, toEqual: false, timeout: 8))
        tap("cardEditorFormatUndo")
        XCTAssertTrue(remove.wait(for: \.isEnabled, toEqual: true, timeout: 8))
        captureVisual("wide-table-undo")
    }

    func testMapSwitchKeepsCleanThenReturnContinuesTheOutline() {
        launchCardEditorFixture(mode: "note-tools")
        let web = waitFor("cardEditorBodyWebView")
        func element(_ query: XCUIElementQuery, _ english: String, _ chinese: String) -> XCUIElement {
            query.matching(NSPredicate(format: "label IN %@", [english, chinese])).firstMatch
        }
        let outline = element(web.buttons, "Outline", "大纲")
        XCTAssertTrue(outline.waitForExistence(timeout: 12))
        let initial = waitForButton("cardEditorLeadingAction").label
        XCTAssertNotEqual(initial, "Save note")
        outline.tap()
        let diagram = element(web.buttons, "Map", "导图")
        XCTAssertTrue(diagram.waitForExistence(timeout: 10))
        diagram.tap()
        XCTAssertTrue(outline.waitForExistence(timeout: 10))
        XCTAssertEqual(waitForButton("cardEditorLeadingAction").label, initial)
        outline.tap()
        let child = element(web.textViews, "Outline item 1", "大纲第 1")
        XCTAssertTrue(child.waitForExistence(timeout: 10))
        child.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 8))
        app.typeText("\nDawn")
        let row = element(web.textViews, "Outline item 2", "大纲第 2")
        XCTAssertTrue(row.waitForExistence(timeout: 6))
        XCTAssertEqual(row.value as? String, "Dawn")
        XCTAssertTrue(app.keyboards.firstMatch.exists)
        let indent = element(web.buttons, "Indent", "缩进")
        let outdent = element(web.buttons, "Outdent", "提级")
        let keyboard = app.keyboards.firstMatch
        func tapAction(_ button: XCUIElement) {
            let visible = NSPredicate { _, _ in
                let frame = button.frame
                return frame.minY > 100 && frame.maxY < keyboard.frame.minY
            }
            _ = waitForEnabled(button)
            let expectation = XCTNSPredicateExpectation(predicate: visible, object: button)
            guard XCTWaiter.wait(for: [expectation], timeout: 5) == .completed else {
                XCTFail("Focused topic action hidden by the keyboard")
                return
            }
            button.tap()
        }
        tapAction(indent)
        tapAction(outdent)
        tapAction(indent)
        captureVisual("map-outline")
        diagram.tap()
        waitForLabel("cardEditorLeadingAction", expected: "Save note")
        XCTAssertTrue(outline.waitForExistence(timeout: 10))
        captureVisual("map-figure")
    }

    func testCanvasSelectsASyntheticLibraryPhotoAndReopensIt() throws {
        guard ProcessInfo.processInfo.environment["CHORAI_UI_TEST_PHOTO_FIXTURE"] == "1" else {
            throw XCTSkip("Requires a dedicated simulator seeded with synthetic photos")
        }
        launchCardEditorFixture(mode: "note-tools")
        func button(_ english: String, _ chinese: String) -> XCUIElement {
            app.buttons.matching(NSPredicate(format: "label IN %@", [english, chinese])).firstMatch
        }
        let open = button("Open canvas", "打开画布")
        XCTAssertTrue(open.waitForExistence(timeout: 12))
        open.tap()
        let add = button("Add photo", "添加图片")
        XCTAssertTrue(add.waitForExistence(timeout: 10))
        add.tap()
        let picker = app.images.matching(NSPredicate(
            format: "label CONTAINS[c] %@ OR label CONTAINS %@", "Screenshot", "截屏"
        )).firstMatch
        XCTAssertTrue(picker.waitForExistence(timeout: 12))
        // Photos exposes the thumbnail as an accessibility image inside
        // the grid. The enclosing grid owns the touch target.
        let tile = picker.frame
        XCTAssertTrue(app.frame.contains(tile))
        app.coordinate(withNormalizedOffset: .zero)
            .withOffset(CGVector(dx: tile.midX, dy: tile.midY)).tap()
        let replace = button("Replace photo", "换图")
        XCTAssertTrue(replace.waitForExistence(timeout: 15))
        XCTAssertEqual(app.switches.matching(identifier: "Canvas photo").count, 2)
        captureVisual("canvas-selected")
        button("Done", "完成").tap()
        waitForLabel("cardEditorLeadingAction", expected: "Save note")
        XCTAssertTrue(open.waitForExistence(timeout: 8))
        open.tap()
        XCTAssertTrue(add.waitForExistence(timeout: 10))
        XCTAssertEqual(app.switches.matching(identifier: "Canvas photo").count, 2)
        button("Done", "完成").tap()
    }

    func testCanvasFullScreenKeepsOneEditorAndPhotoSelection() {
        launchCardEditorFixture(mode: "note-tools")
        let web = waitFor("cardEditorBodyWebView")
        func button(_ english: String, _ chinese: String) -> XCUIElement {
            app.buttons.matching(NSPredicate(format: "label IN %@", [english, chinese])).firstMatch
        }
        let open = button("Open canvas", "打开画布")
        XCTAssertTrue(open.waitForExistence(timeout: 12))
        let initial = waitForButton("cardEditorLeadingAction").label
        let originalWidth = web.frame.width
        let originalWebElements = app.webViews.count
        open.tap()
        let done = button("Done", "完成")
        XCTAssertTrue(done.waitForExistence(timeout: 8))
        let stage = app.webViews.firstMatch
        XCTAssertGreaterThan(stage.frame.width, originalWidth + 30)
        XCTAssertGreaterThan(stage.frame.height, app.frame.height * 0.75)
        XCTAssertEqual(app.webViews.count, originalWebElements)
        captureVisual("canvas-first")
        done.tap()
        XCTAssertTrue(open.waitForExistence(timeout: 8))
        XCTAssertEqual(waitForButton("cardEditorLeadingAction").label, initial)
        XCTAssertEqual(web.frame.width, originalWidth, accuracy: 1)
        open.tap()
        let photo = app.switches["Canvas photo"].firstMatch
        XCTAssertTrue(photo.waitForExistence(timeout: 8))
        photo.tap()
        let replace = button("Replace photo", "换图")
        XCTAssertTrue(replace.waitForExistence(timeout: 8))
        replace.tap()
        let cancel = app.buttons.matching(NSPredicate(format: "label IN %@", ["Cancel", "取消", "Close", "关闭"])).firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: 10))
        cancel.tap()
        XCTAssertTrue(waitForEnabled(replace).exists)
        XCTAssertTrue(photo.exists)
        done.tap()
        XCTAssertTrue(open.waitForExistence(timeout: 8))
        XCTAssertEqual(waitForButton("cardEditorLeadingAction").label, initial)
        open.tap()
        let text = app.switches["Capture"].firstMatch
        XCTAssertTrue(text.waitForExistence(timeout: 8))
        let start = text.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        let before = text.frame
        start.press(forDuration: 0.14, thenDragTo: start.withOffset(CGVector(dx: 48, dy: 90)))
        XCTAssertGreaterThan(text.frame.midX, before.midX + 30)
        XCTAssertGreaterThan(text.frame.midY, before.midY + 60)
        captureVisual("canvas-moved")
        done.tap()
        waitForLabel("cardEditorLeadingAction", expected: "Save note")
        XCTAssertTrue(open.waitForExistence(timeout: 8))
        XCTAssertFalse(app.keyboards.firstMatch.exists)
    }

    func testCardEditorLoadsMindmapAndCanvasPhotoWithEditableText() {
        launchCardEditorFixture(mode: "note-tools")
        let webView = waitFor("cardEditorBodyWebView")
        let shell = waitFor("screen.card-editor-shell")
        let delivered = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == %@", "canvas-photo-served"), object: shell
        )
        XCTAssertEqual(XCTWaiter.wait(for: [delivered], timeout: 15), .completed)
        XCTAssertFalse(app.descendants(matching: .any)["cardEditorCompatibilityNotice"].exists)
        XCTAssertGreaterThan(webView.frame.width, 250)
        captureVisual("card-editor-note-tools")
        let body = app.textViews.firstMatch
        XCTAssertTrue(body.waitForExistence(timeout: 10))
        body.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10))
        app.typeText(" Draft")
        waitForLabel("cardEditorLeadingAction", expected: "Save note")
    }

    func testCardEditorInlineImageRendersPixelsWithinPhoneViewport() {
        launchCardEditorFixture(mode: "inline-image")

        let webView = waitFor("cardEditorBodyWebView")
        let image = app.images.matching(
            NSPredicate(format: "label == %@", "Inline image fixture")
        ).firstMatch
        XCTAssertTrue(
            image.waitForExistence(timeout: 20),
            "The hydrated BlockNote image must render as an image, not alt text"
        )
        XCTAssertGreaterThan(image.frame.width, 240)
        XCTAssertGreaterThan(image.frame.height, 160)
        XCTAssertGreaterThanOrEqual(image.frame.minX, webView.frame.minX - 1)
        XCTAssertLessThanOrEqual(image.frame.maxX, webView.frame.maxX + 1)
        XCTAssertFalse(
            app.staticTexts["Inline image fixture"].exists,
            "A successful image load must not expose broken-image fallback text"
        )
        captureVisual("card-editor-inline-image")
    }

    func testCardEditorSlashTypesWithoutOpeningCommandMenu() {
        launchCardEditorFixture(mode: "empty")

        _ = waitFor("cardEditorBodyWebView")
        let textView = app.textViews.firstMatch
        XCTAssertTrue(textView.waitForExistence(timeout: 10))
        textView.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10))
        app.typeText("/")

        XCTAssertFalse(
            app.staticTexts["Paragraph"].waitForExistence(timeout: 1)
        )
        XCTAssertFalse(
            app.staticTexts["Enter text or type '/' for commands"].exists
        )
        XCTAssertTrue(waitFor("cardEditorBodyWebView").exists)
    }

    func testCardEditorFormattingBarDismissesOnBodyScroll() {
        launchCardEditorFixture(mode: "keyboard")

        waitFor("cardEditorBodyWebView")
        let visibleParagraph = app.staticTexts["Scroll fixture paragraph 0"]
        XCTAssertTrue(visibleParagraph.waitForExistence(timeout: 10))
        XCTAssertTrue(visibleParagraph.isHittable)
        visibleParagraph.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10))
        let formattingBar = waitFor("cardEditorFormattingBar")

        let scroll = app.scrollViews.firstMatch
        let screenOrigin = app.coordinate(
            withNormalizedOffset: CGVector(dx: 0, dy: 0)
        )
        let startY = formattingBar.frame.minY - 32
        let start = screenOrigin.withOffset(
            CGVector(dx: scroll.frame.midX, dy: startY)
        )
        let end = screenOrigin.withOffset(
            CGVector(dx: scroll.frame.midX, dy: startY - 96)
        )
        start.press(forDuration: 0.05, thenDragTo: end)
        waitForMissing("cardEditorFormattingBar")
        waitForElementToDisappear(app.keyboards.firstMatch)

        XCTAssertTrue(visibleParagraph.isHittable)
        visibleParagraph.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10))
        waitFor("cardEditorFormattingBar")
    }

    func testCardEditorNativeMenuDismissesKeyboardBeforePresentation() {
        launchCardEditorFixture(mode: "keyboard")
        let body = waitFor("cardEditorBodyWebView")
        body.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.04)).tap()
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 10))
        waitFor("cardEditorFormattingBar")
        waitForButton("cardEditorMoreButton").tap()
        captureVisual("fidelity-editor-menu-from-keyboard")
        waitForElementToDisappear(keyboard)
        let actions = editorActionButtons()
        waitForMissing("cardEditorFormattingBar")
        assertEditorActionsInsideWindow(actions)
        captureVisual("card-editor-native-menu-keyboard-dismissed")
        dismissEditorCardActions()
    }

    func testInlineTagEntryCommitsOnReturnWithoutBodyFormattingBar() {
        launchCardEditorFixture(mode: "empty")

        waitForButton("cardEditorAddTag").tap()
        let input = waitFor("cardEditorTagInput")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10))
        XCTAssertFalse(app.descendants(matching: .any)["cardEditorFormattingBar"].exists)
        XCTAssertFalse(app.buttons["cardEditorAddTag"].exists)

        input.typeText("## native-tag\n")

        waitForMissing("cardEditorTagInput")
        XCTAssertTrue(waitFor("cardEditorTag.native-tag").exists)
        XCTAssertFalse(app.buttons["cardEditorAddTag"].exists)
        XCTAssertTrue(waitForButton("cardEditorTools").isEnabled)
    }

    func testInlineTagEntryStaysOpenWhenItsFieldIsTapped() {
        launchCardEditorFixture(mode: "empty")

        waitForButton("cardEditorAddTag").tap()
        let input = waitFor("cardEditorTagInput")
        input.typeText("still-editing")
        input.tap()

        XCTAssertTrue(input.exists)
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 2))
        XCTAssertFalse(app.buttons["cardEditorAddTag"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["cardEditorTag.still-editing"].exists)
        captureVisual("card-editor-tag-entry-active")
    }

    func testInlineTagEntryCompletesIntoBodyEditingInOneTap() {
        launchCardEditorFixture(mode: "empty")

        waitForButton("cardEditorAddTag").tap()
        waitFor("cardEditorTagInput").typeText("body-tag")
        let body = waitFor("cardEditorBodyWebView")
        body.coordinate(
            withNormalizedOffset: CGVector(dx: 0.5, dy: 0.35)
        ).tap()

        XCTAssertTrue(waitFor("cardEditorTag.body-tag").exists)
        waitForMissing("cardEditorTagInput")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 2))
        XCTAssertTrue(
            waitFor("cardEditorFormattingBar", timeout: 5).exists,
            "The body tap must keep editing in the WKWebView after completing the tag"
        )
    }

    func testInlineTagEntryCommitsFromViewportBlankSpace() {
        launchCardEditorFixture(mode: "empty")

        waitForButton("cardEditorAddTag").tap()
        waitFor("cardEditorTagInput").typeText("blank-space-tag")
        let content = waitFor("cardEditorContent")
        let tags = waitFor("cardEditorTagsRow")
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 10))

        let spaceBelowTags = keyboard.frame.minY - tags.frame.maxY
        let blankPoint: CGPoint
        if spaceBelowTags >= 80 {
            blankPoint = CGPoint(
                x: app.frame.midX,
                y: (tags.frame.maxY + keyboard.frame.minY) / 2
            )
            XCTAssertGreaterThan(
                blankPoint.y,
                tags.frame.maxY,
                "The test tap must land in blank viewport below the metadata"
            )
        } else {
            blankPoint = CGPoint(
                x: app.frame.minX + 8,
                y: (content.frame.maxY + tags.frame.minY) / 2
            )
            XCTAssertLessThan(
                blankPoint.x,
                content.frame.minX,
                "Compact layouts must use the visible shell gutter"
            )
        }
        XCTAssertLessThan(
            blankPoint.y,
            keyboard.frame.minY,
            "The test tap must remain above the software keyboard"
        )
        XCTAssertFalse(content.frame.contains(blankPoint))
        XCTAssertFalse(tags.frame.contains(blankPoint))

        let origin = app.coordinate(
            withNormalizedOffset: CGVector(dx: 0, dy: 0)
        )
        origin.withOffset(
            CGVector(dx: blankPoint.x, dy: blankPoint.y)
        ).tap()

        XCTAssertTrue(waitFor("cardEditorTag.blank-space-tag").exists)
        waitForMissing("cardEditorTagInput")
        waitForElementToDisappear(keyboard)
        captureVisual("card-editor-tag-entry-completed")
    }

    func testInlineTagEntryCommitsFromGutterAfterLongContentScroll() {
        app.launchEnvironment["CHORAI_CARD_EDITOR_FIXTURE_VIEWPORT_HEIGHT"] =
            "520"
        launchCardEditorFixture(mode: "keyboard")

        let tools = waitForButton("cardEditorTools")
        let initialMetadataMaxY = tools.frame.maxY
        let screenOrigin = app.coordinate(
            withNormalizedOffset: CGVector(dx: 0, dy: 0)
        )
        let dragStart = screenOrigin.withOffset(
            CGVector(dx: app.frame.minX + 8, dy: 480)
        )
        let dragEnd = screenOrigin.withOffset(
            CGVector(dx: app.frame.minX + 8, dy: app.frame.midY - 100)
        )
        for _ in 0..<6 where !tools.isHittable
            || tools.frame.maxY > app.frame.maxY - 220 {
            dragStart.press(forDuration: 0.05, thenDragTo: dragEnd)
        }
        XCTAssertLessThan(
            tools.frame.maxY,
            initialMetadataMaxY,
            "The long fixture must move before Tag entry"
        )
        XCTAssertTrue(tools.isHittable)
        beginCardEditorTagEntryFromTools()
        waitFor("cardEditorTagInput").typeText("scrolled-gutter-tag")
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 10))
        let content = waitFor("cardEditorContent")
        let tags = waitFor("cardEditorTagsRow")
        XCTAssertLessThan(
            (content.frame.maxY + tags.frame.minY) / 2,
            keyboard.frame.minY,
            "The test gutter must remain inside the editor viewport"
        )
        tapCardEditorNonEditorGutter()

        XCTAssertTrue(waitFor("cardEditorTag.scrolled-gutter-tag").exists)
        waitForMissing("cardEditorTagInput")
        waitForElementToDisappear(keyboard)
    }

    func testInlineTagEntryCommitsFromShellGutterAndRejectsBlankOrHashOnlyInput() {
        launchCardEditorFixture(mode: "empty")

        waitForButton("cardEditorAddTag").tap()
        waitFor("cardEditorTagInput").typeText("focus-tag")
        tapCardEditorNonEditorGutter()
        XCTAssertTrue(waitFor("cardEditorTag.focus-tag").exists)
        waitForElementToDisappear(app.keyboards.firstMatch)

        let tags = app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "cardEditorTag.")
        )
        let countBeforeBlank = tags.count
        beginCardEditorTagEntryFromTools()
        let blankInput = waitFor("cardEditorTagInput")
        XCTAssertTrue(blankInput.isHittable)
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10))
        blankInput.typeText("   ")
        tapCardEditorNonEditorGutter()
        XCTAssertEqual(tags.count, countBeforeBlank)
        XCTAssertTrue(waitForButton("cardEditorTools").isEnabled)

        beginCardEditorTagEntryFromTools()
        waitFor("cardEditorTagInput").typeText("### ")
        tapCardEditorNonEditorGutter()
        XCTAssertEqual(tags.count, countBeforeBlank)
        XCTAssertTrue(waitForButton("cardEditorTools").isEnabled)
    }

    func testInlineTagEntryCompletesBeforePrivacyToggleInOneTap() {
        launchCardEditorFixture(mode: "empty")

        waitForButton("cardEditorAddTag").tap()
        waitFor("cardEditorTagInput").typeText("privacy-tag")
        let privacy = waitForButton("cardEditorPrivacyButton")
        privacy.tap()

        XCTAssertTrue(waitFor("cardEditorTag.privacy-tag").exists)
        waitForMissing("cardEditorTagInput")
        XCTAssertEqual(privacy.label, "Make Private")
        XCTAssertEqual(privacy.value as? String, "Public")
    }

    func testInlineTagEntryCompletesBeforeLinksDisclosureInOneTap() {
        launchCardEditorFixture(mode: "populated")

        beginCardEditorTagEntryFromTools()
        waitFor("cardEditorTagInput").typeText("links-tag")
        let disclosure = waitForButton("cardEditorLinksDisclosure")
        disclosure.tap()

        XCTAssertTrue(waitFor("cardEditorTag.links-tag").exists)
        waitForMissing("cardEditorTagInput")
        XCTAssertEqual(disclosure.value as? String, "Expanded")
        XCTAssertTrue(waitFor(cardEditorFixtureLinkIdentifier("ast_fixture_a")).exists)
    }

    func testCardEditorRelatedNotesRequireConfirmationForEveryDirection() {
        launchCardEditorFixture(mode: "populated")

        waitForButton("cardEditorLinksDisclosure").tap()
        let outgoing = waitFor(cardEditorFixtureLinkIdentifier("ast_fixture_a"))
        let incoming = waitFor(
            cardEditorFixtureLinkIdentifier(
                "ast_fixture_source",
                sourceID: "ast_fixture_c"
            )
        )
        XCTAssertFalse(
            app.buttons[cardEditorFixtureLinkIdentifier("ast_fixture_a")].exists
        )
        XCTAssertFalse(
            app.buttons[
                cardEditorFixtureLinkIdentifier(
                    "ast_fixture_source",
                    sourceID: "ast_fixture_c"
                )
            ].exists
        )

        let removeOutgoing = waitForButton(
            cardEditorFixtureRemoveLinkIdentifier("ast_fixture_a")
        )
        assertPrimaryControl(
            removeOutgoing,
            identifier: cardEditorFixtureRemoveLinkIdentifier("ast_fixture_a")
        )
        let removeIncoming = waitForButton(
            cardEditorFixtureRemoveLinkIdentifier(
                "ast_fixture_source",
                sourceID: "ast_fixture_c"
            )
        )
        assertPrimaryControl(
            removeIncoming,
            identifier: cardEditorFixtureRemoveLinkIdentifier(
                "ast_fixture_source",
                sourceID: "ast_fixture_c"
            )
        )
        for removeIdentifier in [
            cardEditorFixtureRemoveLinkIdentifier("ast_fixture_a"),
            cardEditorFixtureRemoveLinkIdentifier("ast_fixture_b"),
            cardEditorFixtureRemoveLinkIdentifier(
                "ast_fixture_source",
                sourceID: "ast_fixture_c"
            ),
            cardEditorFixtureRemoveLinkIdentifier("ast_fixture_d"),
            cardEditorFixtureRemoveLinkIdentifier("ast_fixture_e"),
        ] {
            XCTAssertTrue(
                app.descendants(matching: .any)[removeIdentifier].exists,
                "Every related note must expose unlink: \(removeIdentifier)"
            )
        }
        assertReadingOrder(outgoing, before: incoming)
        captureVisual("card-editor-related-links-removable")

        removeOutgoing.tap()
        let confirmation = app.alerts["Unlink this note?"]
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5))
        XCTAssertTrue(confirmation.staticTexts["Neither note will be deleted."].exists)
        captureVisual("card-editor-related-links-unlink-confirmation")
        confirmation.buttons["Cancel"].tap()
        XCTAssertTrue(outgoing.exists)
        XCTAssertTrue(removeOutgoing.exists)

        removeIncoming.tap()
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5))
        confirmation.buttons["Unlink"].tap()
        waitForMissing(
            cardEditorFixtureLinkIdentifier(
                "ast_fixture_source",
                sourceID: "ast_fixture_c"
            )
        )
        waitForMissing(
            cardEditorFixtureRemoveLinkIdentifier(
                "ast_fixture_source",
                sourceID: "ast_fixture_c"
            )
        )
        XCTAssertTrue(outgoing.exists)
        XCTAssertTrue(removeOutgoing.exists)
        for obsoleteIdentifier in [
            "cardEditorAddLink",
            "cardEditorLinkOverflow",
            "cardEditorLinksSheet",
        ] {
            XCTAssertFalse(
                app.descendants(matching: .any)[obsoleteIdentifier].exists
            )
        }
        captureVisual("card-editor-related-links-after-confirmed-unlink")
    }

    func testCardEditorTopActionsAreDirectAndOrdered() {
        launchCardEditorFixture(mode: "empty")
        let privacy = waitForButton("cardEditorPrivacyButton")
        let more = waitForButton("cardEditorMoreButton")
        assertReadingOrder(privacy, before: more)
        privacy.tap()
        XCTAssertEqual(privacy.label, "Make Private")
        XCTAssertEqual(privacy.value as? String, "Public")
        more.tap()
        let actions = editorActionButtons()
        assertEditorActionsInsideWindow(actions)
        XCTAssertFalse(app.buttons["cardEditorActionsClose"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["cardEditorActionGrid"].exists)
        captureVisual("card-editor-native-menu")
        dismissEditorCardActions()
        XCTAssertTrue(more.isHittable)
        more.tap()
        XCTAssertTrue(waitForButton("cardEditorActionSpark").isHittable)
        dismissEditorCardActions()
    }

    func testCardEditorNativeMenuDismissesWithoutChangingTheDocument() {
        launchCardEditorFixture(mode: "empty")
        waitForButton("cardEditorMoreButton").tap()
        _ = editorActionButtons()
        XCTAssertFalse(app.buttons["cardEditorActionsClose"].exists)
        dismissEditorCardActions()
        XCTAssertTrue(waitForButton("cardEditorMoreButton").isHittable)
        XCTAssertEqual(waitForButton("cardEditorLeadingAction").label, "Close note")
    }

    func testCardEditorNativeMenuFitsAdaptivePortraitViewport() {
        launchCardEditorFixture(mode: "empty")
        waitForButton("cardEditorMoreButton").tap()
        assertEditorActionsInsideWindow(editorActionButtons())
        captureVisual("card-editor-native-menu-portrait")
        dismissEditorCardActions()
    }

    func testCardEditorNativeMenuFitsShortSafeAreaViewport() {
        app.launchEnvironment["CHORAI_CARD_EDITOR_FIXTURE_VIEWPORT_HEIGHT"] = "350"
        launchCardEditorFixture(mode: "empty")
        waitForButton("cardEditorMoreButton").tap()
        assertEditorActionsInsideWindow(editorActionButtons())
        captureVisual("card-editor-native-menu-short-viewport")
        dismissEditorCardActions()
    }

    func testSharedTwoRowActionBoxPreservesCenteredGrid() {
        app.launchEnvironment[
            "CHORAI_CARD_EDITOR_FIXTURE_ACTION_BOX_LAYOUT"
        ] = "grid2x2"
        launchCardEditorFixture(mode: "empty")

        waitForButton("cardEditorMoreButton").tap()
        let surface = waitFor("popup-menu.overlay.surface")
        let identifiers = [
            "popup-menu.item.spark",
            "popup-menu.item.share",
            "popup-menu.item.link",
            "popup-menu.item.edit",
            "popup-menu.item.merge",
        ]
        let actions = identifiers.map { waitForButton($0) }
        let actualActions = app.buttons.matching(
            NSPredicate(format: "identifier BEGINSWITH %@", "popup-menu.item.")
        ).allElementsBoundByIndex

        XCTAssertEqual(Set(actualActions.map(\.identifier)), Set(identifiers))
        XCTAssertEqual(actions[0].frame.midY, actions[1].frame.midY, accuracy: 3)
        XCTAssertEqual(actions[2].frame.midY, actions[3].frame.midY, accuracy: 3)
        XCTAssertEqual(actions[0].frame.midX, actions[2].frame.midX, accuracy: 3)
        XCTAssertEqual(actions[1].frame.midX, actions[3].frame.midX, accuracy: 3)
        XCTAssertLessThan(actions[0].frame.midY, actions[2].frame.midY)
        XCTAssertLessThan(actions[0].frame.midX, actions[1].frame.midX)

        let actionBounds = actions.dropFirst().reduce(actions[0].frame) {
            $0.union($1.frame)
        }
        XCTAssertEqual(actionBounds.midY, surface.frame.midY, accuracy: 3)
        XCTAssertFalse(app.buttons["popup-menu.close"].exists)
        XCTAssertTrue(
            surface.frame.insetBy(dx: -1, dy: -1).contains(actionBounds)
        )
        XCTAssertEqual(actions[0].frame.width, 90, accuracy: 1)
        XCTAssertEqual(actions[2].label, "Link notes")
        XCTAssertEqual(actions[4].frame.midX, surface.frame.midX, accuracy: 1)
        XCTAssertGreaterThan(actions[4].frame.minY, actions[2].frame.maxY)
        captureVisual("shared-action-box-grid2x2-centered")
        dismissActionBoxFromBackdrop(
            surfaceIdentifier: "popup-menu.overlay.surface",
            overlayIdentifier: "popup-menu.overlay"
        )
    }

    func testCardEditorLongTagStaysInsideReadableWidth() {
        app.launchArguments += [
            "--ui-test-card-editor-shell",
            "-UIPreferredContentSizeCategoryName",
            "UICTContentSizeCategoryAccessibilityXXXL",
        ]
        app.launchEnvironment["CHORAI_CARD_EDITOR_FIXTURE_MODE"] = "long-tag"
        app.launch()

        waitFor("screen.card-editor-shell")
        let tag = waitFor("cardEditorTag.this-is-an-intentionally-long-tag-that-must-compress")
        let row = waitFor("cardEditorTagsRow")
        XCTAssertGreaterThanOrEqual(tag.frame.minX, row.frame.minX - 1)
        XCTAssertLessThanOrEqual(tag.frame.maxX, row.frame.maxX + 1)
        XCTAssertGreaterThanOrEqual(tag.frame.height, 44)
        assertReadingOrder(tag, before: waitForButton("cardEditorTools"))
    }

    func testCardEditorBootstrapReachesReadyForMinimalDocument() {
        app.launchEnvironment["CHORAI_API_BASE_URL"] = "http://127.0.0.1:1"
        launchCardEditorFixture(mode: "empty")

        let body = waitFor("cardEditorBodyWebView")
        XCTAssertTrue(waitForButton("cardEditorLeadingAction").isEnabled)
        body.coordinate(
            withNormalizedOffset: CGVector(dx: 0.25, dy: 0.04)
        ).tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10))
        app.typeText("x")
    }

    func testCardEditorShellSupportsAccessibilityTextSize() {
        let bodyText =
            "A lightweight note begins with its body, without a title row."
        launchCardEditorFixture(mode: "populated")
        let normalBody = app.staticTexts[bodyText]
        XCTAssertTrue(normalBody.waitForExistence(timeout: 10))
        let normalBodyHeight = normalBody.frame.height
        let normalTagWidth = waitFor("cardEditorTag.idea").frame.width
        waitForButton("cardEditorLinksDisclosure").tap()
        let normalLinkHeight = waitFor(
            cardEditorFixtureLinkIdentifier("ast_fixture_a")
        ).frame.height

        app.terminate()
        app = XCUIApplication()
        app.launchArguments += [
            "--ui-test-card-editor-shell",
            "-UIPreferredContentSizeCategoryName",
            "UICTContentSizeCategoryAccessibilityXXXL",
        ]
        app.launchEnvironment["CHORAI_CARD_EDITOR_FIXTURE_MODE"] = "populated"
        app.launch()

        waitFor("screen.card-editor-shell")
        let accessibilityBody = app.staticTexts[bodyText]
        XCTAssertTrue(accessibilityBody.waitForExistence(timeout: 10))
        XCTAssertGreaterThan(
            accessibilityBody.frame.height,
            normalBodyHeight * 1.2,
            "The Web-backed body must visibly scale with Dynamic Type"
        )
        XCTAssertGreaterThan(
            waitFor("cardEditorTag.idea").frame.width,
            normalTagWidth * 1.05,
            "Tag metadata must visibly scale with Dynamic Type"
        )

        let back = waitForButton("cardEditorLeadingAction")
        let privacy = waitForButton("cardEditorPrivacyButton")
        let more = waitForButton("cardEditorMoreButton")
        for (identifier, control) in [
            ("cardEditorLeadingAction", back),
            ("cardEditorPrivacyButton", privacy),
            ("cardEditorMoreButton", more),
        ] {
            XCTAssertEqual(
                control.frame.width,
                44,
                accuracy: 1.5,
                "\(identifier) must remain 44 points wide"
            )
            XCTAssertEqual(
                control.frame.height,
                44,
                accuracy: 1.5,
                "\(identifier) must remain 44 points tall"
            )
        }
        assertReadingOrder(back, before: privacy)
        assertReadingOrder(privacy, before: more)
        XCTAssertEqual(back.frame.midY, privacy.frame.midY, accuracy: 1.5)
        XCTAssertEqual(privacy.frame.midY, more.frame.midY, accuracy: 1.5)

        let tools = waitForButton("cardEditorTools")
        let disclosure = waitFor("cardEditorLinksDisclosure")
        for (identifier, control) in [
            ("cardEditorTools", tools),
            ("cardEditorLinksDisclosure", disclosure),
        ] {
            XCTAssertGreaterThanOrEqual(
                control.frame.width,
                44,
                "\(identifier) must remain at least 44 points wide"
            )
            XCTAssertGreaterThanOrEqual(
                control.frame.height,
                44,
                "\(identifier) must remain at least 44 points tall"
            )
        }
        disclosure.tap()
        XCTAssertGreaterThan(
            waitFor(
                cardEditorFixtureLinkIdentifier("ast_fixture_a")
            ).frame.height,
            normalLinkHeight * 1.15,
            "Related-note metadata must visibly scale with Dynamic Type"
        )
        XCTAssertFalse(app.descendants(matching: .any)["cardEditorAddLink"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["cardEditorHeader"].exists)
        XCTAssertFalse(
            app.descendants(matching: .any)["cardEditorTitleField"].exists
        )
        captureVisual("card-editor-accessibility-text")
    }

    func testSignInOnlyShowsSupportedAuthenticationActions() {
        app.launchArguments.append("--ui-test-sign-in")
        app.launch()

        waitFor("screen.sign-in")
        waitFor("signin.email")
        waitFor("signin.password")
        waitFor("signin.submit")
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10))
        let status = waitForButton("signin.deletion-status")
        XCTAssertTrue(status.isHittable)
        XCTAssertGreaterThanOrEqual(status.frame.height, 44)
        captureVisual("signin-recovery-keyboard")
        XCTAssertFalse(
            app.descendants(matching: .any)["signin.forgot-password"].exists
        )
    }

    func testSignInKeepsTopChromeStableAndSubmitReachableWithKeyboard() {
        app.launchArguments.append("--ui-test-sign-in")
        app.launch()

        waitFor("screen.sign-in")
        let title = app.staticTexts["Sign In"]
        XCTAssertTrue(title.waitForExistence(timeout: 10))
        let initialTitleFrame = title.frame
        let password = waitFor("signin.password")

        password.tap()

        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 10))
        XCTAssertEqual(
            title.frame.minY,
            initialTitleFrame.minY,
            accuracy: 2,
            "Opening the keyboard must not move Sign In chrome through the top safe area"
        )
        XCTAssertGreaterThanOrEqual(title.frame.minY, app.frame.minY)
        XCTAssertTrue(password.isHittable)

        let submit = waitFor("signin.submit")
        if !submit.isHittable {
            app.swipeUp()
        }
        XCTAssertTrue(
            submit.isHittable,
            "The Sign In action must remain reachable while editing"
        )
        XCTAssertLessThanOrEqual(submit.frame.maxY, keyboard.frame.minY + 1)
        captureVisual("sign-in-keyboard-safe")
    }

    func testNotificationContractFixtureRoute() throws {
        app.launchArguments.append("--ui-test-notification-contract")
        app.launch()

        XCTAssertEqual(
            waitFor("notification.contract.actor").label,
            "act_source"
        )
        XCTAssertEqual(
            waitFor("notification.contract.asset").label,
            "ast_1"
        )
        XCTAssertEqual(
            waitFor("notification.contract.legacy").label,
            "legacy"
        )
        XCTAssertEqual(
            waitFor("notification.contract.unread-count").label,
            "2"
        )
        XCTAssertFalse(
            app.descendants(matching: .any)["notification.contract.error"]
                .exists
        )
    }

    func testChoraProfileContractFixtureRoute() throws {
        app.launchArguments.append("--ui-test-chora-contract")
        app.launch()

        let fixtureError = app.descendants(matching: .any)[
            "chora.contract.error"
        ]
        if fixtureError.waitForExistence(timeout: 2) {
            XCTFail("Chora contract fixture failed: \(fixtureError.label)")
        }

        let expectedValues = [
            "chora.contract.human-actor-id": "act_human_contract",
            "chora.contract.agent-actor-id": "act_agent_contract",
            "chora.contract.preferred-address": "Avery",
            "chora.contract.avatar-url": "https://cdn.chorai.test/agent.png",
            "chora.contract.growth-stage": "4",
            "chora.contract.growth.curiosity": "1.25",
            "chora.contract.growth.insight": "2.5",
            "chora.contract.growth.creativity": "3.75",
            "chora.contract.growth.empathy": "5.0",
            "chora.contract.growth.judgment": "6.25",
            "chora.contract.growth.resonance": "7.5",
            "chora.contract.import.client-request-id": "req_import_contract",
            "chora.contract.import.job-id": "job_import_contract",
            "chora.contract.import.total-files": "2",
            "chora.contract.import.imported-count": "1",
            "chora.contract.import.asset-id": "ast_import_contract",
            "chora.contract.import.nullable-fields": "nil,nil,nil,nil,nil,nil",
            "chora.contract.import.unknown-status": "future_import_state",
            "chora.contract.notion.workspace-id": "workspace_contract",
            "chora.contract.notion.page-id": "page_contract",
            "chora.contract.notion.enqueue-job-id": "job_notion_contract",
            "chora.contract.notion.job-id": "job_notion_detail_contract",
            "chora.contract.notion.nullable-fields": "nil,nil",
            "chora.contract.notion.unknown-job-status": "future_notion_state",
            "chora.contract.notion.unknown-page-status": "future_page_state",
            "chora.contract.notion.page-sync-fields": "page_contract,nil,future_page_state,nil,nil,0",
            "chora.contract.notion.connect-auth-url": "https://api.notion.test/oauth?state=opaque_contract",
            "chora.contract.notion.connect-state": "state_contract",
            "chora.contract.notion.disconnect": "disconnected",
            "chora.contract.request.identity": "GET /api/agent/profile|GET /api/agent/users|GET /api/v1/profile/me|presentsError:false",
            "chora.contract.request.profile-writes": "PATCH /api/agent/users/:agent_actor_id display_name|PUT /api/v1/profile/me preferred_address|PUT /api/v1/profile/agent/avatar agent_actor_id,avatar|presentsError:false",
            "chora.contract.request.growth": "GET /api/v1/growth/view actor_id|presentsError:false",
            "chora.contract.request.note-import": "POST /api/v1/imports/notes files,source_keys,labels,client_request_id threshold=0|GET /api/v1/imports/notes limit|GET /api/v1/imports/notes/:job_id|POST /api/v1/imports/notes/:job_id/cancel|presentsError:false",
            "chora.contract.request.notion": "GET /api/v1/integrations/notion/connect client=ios|GET /api/v1/integrations/notion/status|GET /api/v1/integrations/notion/pages q|POST /api/v1/integrations/notion/import page_ids|GET /api/v1/integrations/notion/import/:job_id|DELETE /api/v1/integrations/notion/connect|presentsError:false",
            "chora.contract.scope.atomic-failure": "acquire:a,acquire:b,release:a,no-upload",
            "chora.contract.scope.cancel-order": "acquire:a,upload,cancel,terminated,release:a",
            "chora.contract.scope.cancel-result": "CancellationError",
            "chora.contract.scope.duplicate-count": "acquire:1,release:1",
            "chora.contract.scope.empty-preflight": "acquire:a,coordinate:a,release:a,no-upload|empty:a.md",
            "chora.contract.scope.metadata-failure": "acquire:a,coordinate:a,release:a,no-upload|metadata-unavailable",
            "chora.contract.transport.cancel-immediate": "true",
            "chora.contract.transport.pending-before-terminal": "true",
            "chora.contract.transport.terminal-order": "cancel,pending,terminal,release:a,completion",
            "chora.contract.picker.content-types": "net.daringfireball.markdown,public.html",
            "chora.contract.picker.multiple-selection": "true",
            "chora.contract.picker.descriptors": "notes.md:markdown:4,page.htm:html:5,empty.md:markdown:0,unsupported.txt:unsupported:3",
            "chora.contract.picker.source-key": "same:true,different:true,opaque:true",
            "chora.contract.oauth.success": "success",
            "chora.contract.oauth.cancelled": "cancelled",
            "chora.contract.oauth.failed": "failed",
            "chora.contract.oauth.duplicate-result": "failed",
            "chora.contract.oauth.lifecycle-owner": "retained",
            "chora.contract.oauth.request-id-replay": "ignored"
        ]

        for (identifier, expectedValue) in expectedValues {
            XCTAssertEqual(waitFor(identifier).label, expectedValue)
        }
        XCTAssertFalse(app.descendants(matching: .any)["chora.contract.error"].exists)
    }

    func testInvitationCreditContractFixtureRoute() throws {
        app.launchArguments.append("--ui-test-invitation-credit-contract")
        app.launch()

        let fixtureError = app.descendants(matching: .any)[
            "invitation.contract.error"
        ]
        if fixtureError.waitForExistence(timeout: 2) {
            XCTFail("Invitation contract fixture failed: \(fixtureError.label)")
        }

        let expectedValues = [
            "invitation.contract.referral":
                "MixedCase09,https://chorai.test/r/MixedCase09,3,nil",
            "invitation.contract.balance": "230,1710000000",
            "invitation.contract.record": "inv_1,registered,1710000000",
            "invitation.contract.reward":
                "rew_1,inviter,5,10,issued,1710000000",
            "invitation.contract.ledger":
                "log_1,tx_1,actor:act_contract,future_direction,5,7,future_status,rule_1,FUTURE_ACTION,growth,ref_1,invitation,activity_1,1710000000,1710000060,1710000120",
            "invitation.contract.logging": "request-and-response-redacted",
            "invitation.contract.empty-pages": "invitations:0,rewards:0",
            "invitation.contract.auth":
                "validate:public|referral,redeem,records,rewards,balance,ledger:authenticated",
            "invitation.contract.routes":
                "GET /api/invitations/referral|POST /api/invitations/validate|POST /api/invitations/redeem|GET /api/invitations/records page,limit|GET /api/invitations/rewards page,limit|GET /api/v1/credits/balance|GET /api/v1/credits/ledger cursor,limit|presentsError:false"
        ]

        for (identifier, expectedValue) in expectedValues {
            XCTAssertEqual(waitFor(identifier).label, expectedValue)
        }
        XCTAssertFalse(fixtureError.exists)
    }

    func testDiscoveryPathContractFixtureRoute() throws {
        app.launchArguments.append("--ui-test-discovery-path-contract")
        app.launch()

        XCTAssertEqual(
            waitFor("discovery.contract.summary").label,
            "ast_collected,actv_root,3"
        )
        XCTAssertEqual(
            waitFor("discovery.contract.nodes").label,
            "ast_origin:ver_origin:actv_root:0,ast_direct:ver_direct:actv_child:1,ast_collected:ver_collected:actv_child:2"
        )
        XCTAssertFalse(
            app.descendants(matching: .any)["discovery.contract.error"]
                .exists
        )
    }

    func testDiscoveryPathFixtureShowsCollectedToOriginOrder() throws {
        launchDiscoveryPathFixture(mode: "loaded")

        waitFor("screen.discovery-path")
        waitFor("discovery-path.collected")
        waitFor("discovery-path.ancestor.ast_direct")
        waitFor("discovery-path.ancestor.ast_origin")
        XCTAssertEqual(
            waitFor("discovery-path.order").label,
            "ast_direct,ast_origin"
        )
        XCTAssertFalse(app.staticTexts["Credits"].exists)
        XCTAssertFalse(app.staticTexts["Results"].exists)
    }

    func testDiscoveryPathFixtureUsesTitlelessCardsWithFooterPathRoles() throws {
        launchDiscoveryPathFixture(mode: "loaded")

        let collectedMenu = waitForButton(
            "discovery-path.menu.ast_collected"
        )
        let collectedRole = waitFor("discovery-path.role.ast_collected")

        XCTAssertFalse(
            app.staticTexts["A saved insight"].exists,
            "Discovery-path cards must not render a separate title field"
        )
        XCTAssertLessThan(
            collectedMenu.frame.minY,
            collectedRole.frame.minY,
            "The overflow menu belongs in the card header above its path role"
        )

        collectedMenu.tap()
        XCTAssertFalse(exists("popup-menu.overlay", timeout: 1))
        waitFor("popup-menu.item.view")
        captureVisual("discovery-path-home-card-alignment")
    }

    func testDiscoveryPathFixtureShowsNoProvenanceState() throws {
        launchDiscoveryPathFixture(mode: "empty")

        waitFor("screen.discovery-path")
        waitFor("discovery-path.collected")
        waitFor("discovery-path.empty")
        XCTAssertFalse(
            app.descendants(matching: .any)["discovery-path.retry"].exists
        )
    }

    func testDiscoveryPathFixtureRetriesTransportFailure() throws {
        launchDiscoveryPathFixture(mode: "failure")

        waitFor("screen.discovery-path")
        waitFor("discovery-path.error")
        tap("discovery-path.retry")
        waitFor("discovery-path.ancestor.ast_direct")
        XCTAssertFalse(
            app.descendants(matching: .any)["discovery-path.error"].exists
        )
    }

    func testInvitationCreditsLoadedFixture() throws {
        launchInvitationCreditFixture(mode: "success")

        waitFor("screen.invitation-credits")
        XCTAssertEqual(
            waitFor("invitation-credits.balance.credit").value as? String,
            "230"
        )
        XCTAssertFalse(
            app.descendants(matching: .any)[
                "invitation-credits.balance.premium-credit"
            ].exists
        )
        waitFor("invitation-credits.referral.share")
        tap("invitation-credits.referral.copy")
        XCTAssertEqual(
            waitFor("invitation-credits.referral.copy-status").label,
            "Copied"
        )
        waitFor("invitation-credits.redeem.disclosure")
        waitFor("invitation-credits.history.link")
        waitFor("invitation-credits.rewards.link")
        waitFor("invitation-credits.ledger.link")
    }

    func testInvitationCreditsPartialFailureFixture() throws {
        launchInvitationCreditFixture(mode: "referral-error")
        XCTAssertEqual(
            waitFor("invitation-credits.balance.credit").value as? String,
            "230"
        )
        XCTAssertFalse(
            app.descendants(matching: .any)[
                "invitation-credits.balance.premium-credit"
            ].exists
        )
        waitFor("invitation-credits.referral.error")
        waitFor("invitation-credits.referral.retry")

        launchInvitationCreditFixture(mode: "balance-error")
        waitFor("invitation-credits.referral.code")
        waitFor("invitation-credits.referral.share")
        waitFor("invitation-credits.balance.error")
        waitFor("invitation-credits.balance.retry")
    }

    func testInvitationCreditTransportFixtureFlowsJSONThroughServiceStoresAndRows() throws {
        launchInvitationCreditFixture(mode: "transport-success")

        XCTAssertEqual(
            waitFor("invitation-credits.balance.credit").value as? String,
            "230"
        )
        XCTAssertFalse(
            app.descendants(matching: .any)[
                "invitation-credits.balance.premium-credit"
            ].exists
        )

        tap("invitation-credits.rewards.link")
        let reward = waitFor("invitation-rewards.row.rew_transport_1")
        XCTAssertTrue(reward.label.contains("+11"))
        XCTAssertTrue(reward.label.contains("Credits"))
        XCTAssertTrue(reward.label.contains("Milestone bonus"))

        app.navigationBars.buttons.firstMatch.tap()
        waitFor("screen.invitation-credits")
        let ledgerLink = waitFor("invitation-credits.ledger.link")
        for _ in 0..<3 where !ledgerLink.isHittable {
            app.swipeUp()
        }
        XCTAssertTrue(ledgerLink.isHittable)
        ledgerLink.tap()
        let ledger = waitFor("credit-ledger.row.log_transport_1")
        XCTAssertEqual(
            ledger.value as? String,
            "log_transport_1|tx_transport_1|actor:act_transport|earn|11|230|settled|rule_transport|INVITATION_REWARD|growth|ref_transport|invitation|activity_transport|1710000000|1710000060|1710000120"
        )
    }

    func testInvitationCreditTransportFixtureRejectsUnsuccessfulAndMissingBalanceData() throws {
        launchInvitationCreditFixture(mode: "transport-balance-success-false")
        waitFor("invitation-credits.balance.error")
        XCTAssertFalse(
            app.descendants(matching: .any)[
                "invitation-credits.balance.credit"
            ].exists
        )

        launchInvitationCreditFixture(mode: "transport-balance-nil-data")
        waitFor("invitation-credits.balance.error")
        XCTAssertFalse(
            app.descendants(matching: .any)[
                "invitation-credits.balance.credit"
            ].exists
        )
    }

    func testInvitationCreditDetailPaginationFixtures() throws {
        launchInvitationCreditFixture(mode: "history-pagination")
        waitFor("screen.invitation-history")
        waitFor("invitation-history.row.inv_1")
        tap("invitation-history.load-more")
        waitFor("invitation-history.row.inv_2")

        launchInvitationCreditFixture(mode: "reward-pagination")
        waitFor("screen.invitation-rewards")
        let firstReward = waitFor("invitation-rewards.row.rew_1")
        XCTAssertTrue(
            firstReward.label.contains("Milestone bonus")
        )
        XCTAssertTrue(firstReward.label.contains("Credits"))
        tap("invitation-rewards.load-more")
        waitFor("invitation-rewards.pagination-error")
        XCTAssertTrue(firstReward.exists)
        XCTAssertFalse(
            app.descendants(matching: .any)[
                "invitation-rewards.row.rew_2"
            ].exists
        )
        tap("invitation-rewards.pagination-error.retry")
        let secondReward = waitFor("invitation-rewards.row.rew_2")
        XCTAssertTrue(secondReward.label.contains("Credits"))
        XCTAssertFalse(secondReward.label.contains("Premium"))
        let rewardRows = app.otherElements.matching(
            NSPredicate(
                format: "identifier BEGINSWITH %@",
                "invitation-rewards.row."
            )
        ).allElementsBoundByIndex
        XCTAssertEqual(
            rewardRows.map(\.identifier),
            [
                "invitation-rewards.row.rew_1",
                "invitation-rewards.row.rew_2"
            ]
        )

        launchInvitationCreditFixture(mode: "ledger-pagination")
        waitFor("screen.credit-ledger")
        XCTAssertTrue(
            waitFor("credit-ledger.row.log_1").label.contains("Future action")
        )
        tap("credit-ledger.load-more")
        waitFor("credit-ledger.pagination-error")
        XCTAssertTrue(
            app.descendants(matching: .any)["credit-ledger.row.log_1"].exists
        )
        XCTAssertFalse(
            app.descendants(matching: .any)["credit-ledger.row.log_2"].exists
        )
        tap("credit-ledger.pagination-error.retry")
        waitFor("credit-ledger.row.log_2")
        let ledgerRows = app.otherElements.matching(
            NSPredicate(
                format: "identifier BEGINSWITH %@",
                "credit-ledger.row."
            )
        ).allElementsBoundByIndex
        XCTAssertEqual(
            ledgerRows.map(\.identifier),
            ["credit-ledger.row.log_1", "credit-ledger.row.log_2"]
        )
    }

    func testInvitationCreditsRecoveryFixtures() throws {
        launchInvitationCreditFixture(mode: "pending-redemption")
        waitFor("invitation-credits.redeem.pending")
        if !app.descendants(matching: .any)[
            "invitation-credits.redeem.code"
        ].exists {
            tap("invitation-credits.redeem.disclosure")
        }
        XCTAssertEqual(
            waitFor("invitation-credits.redeem.code").value as? String,
            "MixedCase09"
        )

        launchInvitationCreditFixture(mode: "redeem-failure")
        submitInvitationFixtureCode("MixedCase09")
        waitFor("invitation-credits.redeem.error")
        waitFor("invitation-credits.redeem.pending")
        waitFor("invitation-credits.redeem.retry")
        waitFor("invitation-credits.redeem.discard")
        XCTAssertEqual(
            waitFor("invitation-credits.redeem.code").value as? String,
            "MixedCase09"
        )
        tap("invitation-credits.redeem.retry")
        waitFor("invitation-credits.redeem.success")
        assertInvitationFixtureHasNoPendingRedemption()

        launchInvitationCreditFixture(mode: "redeem-failure")
        submitInvitationFixtureCode("MixedCase09")
        waitFor("invitation-credits.redeem.error")
        tap("invitation-credits.redeem.discard")
        assertInvitationFixtureHasNoPendingRedemption()
        XCTAssertFalse(app.descendants(matching: .any)["invitation-credits.redeem.success"].exists)

        launchInvitationCreditFixture(mode: "redeem-success")
        submitInvitationFixtureCode("MixedCase09")
        waitFor("invitation-credits.redeem.success")
    }

    func testInvitationCreditsLoadingAndEmptyFixtures() throws {
        launchInvitationCreditFixture(mode: "loading")
        waitFor("invitation-credits.balance.loading")
        waitFor("invitation-credits.referral.loading")

        launchInvitationCreditFixture(mode: "history-empty")
        waitFor("invitation-history.empty")
        launchInvitationCreditFixture(mode: "reward-empty")
        waitFor("invitation-rewards.empty")
        launchInvitationCreditFixture(mode: "ledger-empty")
        waitFor("credit-ledger.empty")
    }

    func testSettingsShowsChoraProfileEntry() throws {
        app.launchArguments.append("--ui-test-settings")
        app.launch()

        waitFor("screen.settings.loaded")
        waitFor("settings.choraProfile")
    }

    func testSettingsOnlyShowsConnectedModules() throws {
        app.launchArguments.append("--ui-test-settings")
        app.launch()

        waitFor("screen.settings.loaded")
        XCTAssertTrue(app.staticTexts["Settings"].exists)
        XCTAssertTrue(app.buttons["settings.personal-data"].exists)
        XCTAssertTrue(app.buttons["settings.choraProfile"].exists)
        XCTAssertTrue(app.buttons["settings.invitation-credits"].exists)
        XCTAssertTrue(app.buttons["settings.account-privacy"].exists)

        XCTAssertFalse(app.buttons["search"].exists)
        XCTAssertFalse(app.buttons["settings.row.About Us"].exists)
        XCTAssertFalse(app.buttons["settings.row.Check for Updates"].exists)

        XCTAssertEqual(
            waitFor("settings.footer").label,
            "Your notes stay yours. We never sell your data or run ads."
        )
    }

    private struct AccountChatFixture: Decodable {
        let url: String
        let actor_id: String
        let token: String
        let agent_conversation_id: String
        let human_conversation_id: String
        let human_message_id: String
    }

    private func accountChatFixture() throws -> AccountChatFixture {
        guard let path = ProcessInfo.processInfo.environment["CHORAI_UI_TEST_ACCOUNT_CHAT"] else {
            throw XCTSkip("Requires an isolated synthetic account with human and agent conversations")
        }
        continueAfterFailure = false
        let fixture = try JSONDecoder().decode(AccountChatFixture.self,
            from: Data(contentsOf: URL(fileURLWithPath: path)))
        guard let url = APIEnvironment.normalizedBaseURL(from: fixture.url), url.host == "127.0.0.1",
              url.port != nil else { throw XCTSkip("Only a loopback fixture is allowed") }
        return fixture
    }

    private func launchAccountChat() throws -> AccountChatFixture {
        let fixture = try accountChatFixture()
        app.launchEnvironment = [APIEnvironment.overrideEnvironmentKey: fixture.url,
            "CHORAI_UI_TEST": "1", "CHORAI_UI_TEST_AUTH_TOKEN": fixture.token, "CHORAI_UI_TEST_ACTOR_ID": fixture.actor_id]
        app.launch()
        waitFor("tab.chat", timeout: 30)
        tap("tab.chat")
        return fixture
    }

    private func openAgentAndEnable(_ fixture: AccountChatFixture) {
        tap("chat.conversation." + fixture.agent_conversation_id)
        waitFor("chat.detail.loaded")
        let input = waitFor("chat.message.input")
        input.tap()
        input.typeText("iOS phase two")
        tap("chat.message.send")
        waitFor("ai.enable")
        XCTAssertEqual(waitFor("ai.status").label, "AI processing is off")
        captureVisual("ai-first-disclosure")
        app.navigationBars.buttons["Cancel"].firstMatch.tap()
        XCTAssertEqual(input.value as? String, "iOS phase two")
        tap("chat.message.send")
        tap("ai.enable")
        for _ in 0..<8 where !app.buttons["ai.continue"].exists {
            if app.buttons["ai.refresh"].waitForExistence(timeout: 1) { tap("ai.refresh") }
        }
        waitFor("ai.continue")
        XCTAssertEqual(waitFor("ai.status").label, "AI processing is on")
        captureVisual("ai-enabled")
        app.navigationBars.buttons["Cancel"].firstMatch.tap()
        XCTAssertEqual(input.value as? String, "iOS phase two")
    }

    private func confirmAccountClear() {
        waitForEnabledButton("chat.clear").tap()
        let alert = app.alerts["Clear this chat for me?"]
        XCTAssertTrue(alert.waitForExistence(timeout: 10))
        alert.buttons["Cancel"].tap()
        waitForEnabledButton("chat.clear").tap()
        XCTAssertTrue(alert.waitForExistence(timeout: 10))
        captureVisual("chat-clear-review")
        alert.buttons["Clear for me"].tap()
        XCTAssertTrue(app.staticTexts["No messages yet"].firstMatch.waitForExistence(timeout: 15))
        XCTAssertFalse(app.buttons["chat.clear.retry"].exists)
        captureVisual("chat-cleared")
    }

    func testAccountDecisionAndClearWithIsolatedGo() throws {
        let fixture = try launchAccountChat()
        defer { app.terminate() }
        tap("chat.conversation." + fixture.human_conversation_id)
        waitFor("chat.detail.loaded")
        let before = "Human history " + UUID().uuidString.prefix(6)
        let composer = waitFor("chat.message.input")
        composer.tap()
        composer.typeText(String(before))
        tap("chat.message.send")
        XCTAssertTrue(app.staticTexts[String(before)].firstMatch.waitForExistence(timeout: 10))
        confirmAccountClear()
        XCTAssertFalse(app.staticTexts[String(before)].firstMatch.exists)
        let input = waitFor("chat.message.input")
        input.tap()
        input.typeText("Fresh human message")
        tap("chat.message.send")
        XCTAssertTrue(app.staticTexts["Fresh human message"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertFalse(app.buttons["ai.enable"].exists)
        app.buttons["Back"].tap()
        openAgentAndEnable(fixture)
        tap("chat.message.send")
        XCTAssertTrue(app.staticTexts["iOS phase two"].firstMatch.waitForExistence(timeout: 15))
        confirmAccountClear()
        XCTAssertFalse(app.staticTexts["iOS phase two"].firstMatch.exists)
        app.terminate()
        app.launch()
        openOrdinaryLibrary()
        tapFirstHittableButton(label: "Open menu")
        tap("side-menu.settings")
        tap("settings.ai-processing")
        tap("ai.disable")
        for _ in 0..<8 where app.staticTexts["ai.status"].label != "AI processing is off" {
            tap("ai.refresh")
        }
        XCTAssertEqual(waitFor("ai.status").label, "AI processing is off")
        captureVisual("ai-revoked")
    }

    func testSparkAndTextMergePreserveSelectionWhenAIIsOff() throws {
        let fixture = try accountChatFixture()
        guard fixture.url == UITestAPIConfiguration.baseURL else { throw XCTSkip("Expected the fixture origin") }
        let first = try createSmokeCard(token: fixture.token, searchToken: "source-" + UUID().uuidString.prefix(6), isPublic: false)
        defer { deleteSmokeCard(id: first, token: fixture.token) }
        let second = try createSmokeCard(token: fixture.token, searchToken: "target-" + UUID().uuidString.prefix(6), isPublic: false)
        defer { deleteSmokeCard(id: second, token: fixture.token) }
        app.launchArguments.append("--ui-test-open-recommended-detail")
        app.launchEnvironment = [APIEnvironment.overrideEnvironmentKey: fixture.url,
            "CHORAI_UI_TEST": "1", "CHORAI_UI_TEST_AUTH_TOKEN": fixture.token,
            "CHORAI_UI_TEST_ACTOR_ID": fixture.actor_id, "CHORAI_UI_TEST_DETAIL_CARD_ID": first,
            "CHORAI_UI_TEST_SPARK_SESSION_SCOPE": sparkSessionScope, "CHORAI_UI_TEST_MERGE_SESSION_SCOPE": sparkSessionScope]
        defer { app.terminate() }
        for action in ["spark", "merge"] {
            launchAuthenticatedApp()
            waitFor("screen.detail.loaded", timeout: 30)
            let menu = app.navigationBars["Note"].buttons.matching(identifier: "detail.menu.open").firstMatch
            XCTAssertTrue(menu.waitForExistence(timeout: 10))
            menu.tap()
            waitForButton("popup-menu.item." + action).tap()
            if action == "merge" {
                let card = waitFor("merge.card." + second, timeout: 30)
                card.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
                waitForAccessibilityValue("merge.card." + second, expected: "selected")
                tap("merge.action")
            }
            waitFor("ai.enable", timeout: 20)
            XCTAssertEqual(waitFor("ai.status").label, "AI processing is off")
            captureVisual("ai-off-" + action)
            app.navigationBars.buttons["Cancel"].firstMatch.tap()
            if action == "merge" {
                waitForAccessibilityValue("merge.card." + second, expected: "selected")
                XCTAssertTrue(waitForButton("merge.action").isEnabled)
            } else {
                XCTAssertTrue(app.staticTexts["Review AI processing to continue Spark."].firstMatch.waitForExistence(timeout: 10))
            }
            app.terminate()
        }
    }

    func testClearOfflineAndLostReceiptReuseOriginalAfterRelaunch() throws {
        let fixture = try accountChatFixture()
        let proxy = try OrdinaryGoProxy(upstreamOrigin: fixture.url)
        let origin = try proxy.start()
        defer { app.terminate(); proxy.stop() }
        let conversation = fixture.agent_conversation_id
        let path = APIEnvironment.clearChatPath(conversation)
        func attempts() -> [OrdinaryGoProxy.Mutation] { proxy.mutations.filter { $0.path == path } }
        app.launchEnvironment = [APIEnvironment.overrideEnvironmentKey: origin,
            "CHORAI_UI_TEST": "1", "CHORAI_UI_TEST_AUTH_TOKEN": fixture.token, "CHORAI_UI_TEST_ACTOR_ID": fixture.actor_id]
        app.launch()
        tap("tab.chat")
        openAgentAndEnable(fixture)
        tap("chat.message.send")
        XCTAssertTrue(app.staticTexts["iOS phase two"].firstMatch.waitForExistence(timeout: 10))
        proxy.setOffline(true)
        waitForEnabledButton("chat.clear").tap()
        app.alerts.buttons["Clear for me"].tap()
        waitFor("chat.clear.retry")
        XCTAssertTrue(app.staticTexts["iOS phase two"].firstMatch.exists)
        XCTAssertTrue(try XCTUnwrap(attempts().first).transportFailed)
        captureVisual("clear-offline")
        proxy.dropFirstChatClearReceipt(conversation)
        proxy.setOffline(false)
        tap("chat.clear.retry")
        let received = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            proxy.mutations.filter { $0.path == path }.last?.receipt != nil
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [received], timeout: 15), .completed)
        waitFor("chat.clear.retry")
        captureVisual("clear-lost-receipt")
        app.terminate()
        app.launch()
        tap("tab.chat")
        tap("chat.conversation." + conversation)
        waitFor("chat.clear.retry")
        let input = waitFor("chat.message.input")
        input.tap()
        input.typeText("Later round")
        tap("chat.message.send")
        XCTAssertTrue(app.staticTexts["Later round"].firstMatch.waitForExistence(timeout: 15))
        tap("chat.clear.retry")
        waitForMissing("chat.clear.retry")
        XCTAssertTrue(app.staticTexts["Later round"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["iOS phase two"].firstMatch.exists)
        let recorded = attempts()
        XCTAssertTrue(OrdinaryGoProxy.sameFrozenRequest(recorded))
        XCTAssertEqual(recorded.map(\.status), [nil, 200, 200])
        XCTAssertEqual(recorded.compactMap(\.receipt), [recorded[0].key, recorded[0].key].compactMap { $0 })
        print("CLEAR_RECOVERY request=\(recorded[0].key ?? "") attempts=\(recorded.count)")
        captureVisual("clear-retry-new-round")
    }

    func testCrossDeviceDecisionsAndChat() async throws {
        guard let address = ProcessInfo.processInfo.environment["CHORAI_UI_TEST_CHAT_PHASE_URL"],
              let phaseURL = URL(string: address), phaseURL.host == "127.0.0.1",
              phaseURL.port != nil else { throw XCTSkip("Requires a local browser counterpart") }

        func advance(_ marker: String, waitingFor expected: String) async throws {
            var request = URLRequest(url: phaseURL)
            request.httpMethod = "POST"
            request.setValue("text/plain", forHTTPHeaderField: "Content-Type")
            request.httpBody = Data(marker.utf8)
            _ = try await URLSession.shared.data(for: request)
            print("ACCOUNT_CHAT_STAGE \(marker)")
            if expected.isEmpty { return }
            for _ in 0..<360 {
                let (data, _) = try await URLSession.shared.data(for: URLRequest(url: phaseURL, cachePolicy: .reloadIgnoringLocalCacheData))
                if String(decoding: data, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines) == expected { return }
                try await Task.sleep(for: .milliseconds(500))
            }
            throw URLError(.timedOut)
        }

        let fixture = try launchAccountChat()
        defer { app.terminate() }
        let agent = "chat.conversation." + fixture.agent_conversation_id
        let human = "chat.conversation." + fixture.human_conversation_id
        openAgentAndEnable(fixture)
        try await advance("iosGranted", waitingFor: "webRevoked")
        tap("chat.message.send")
        waitFor("ai.enable")
        XCTAssertEqual(waitFor("ai.status").label, "AI processing is off")
        app.navigationBars.buttons["Cancel"].firstMatch.tap()
        XCTAssertEqual(waitFor("chat.message.input").value as? String, "iOS phase two")
        captureVisual("web-revoked-draft-kept")
        try await advance("iosBlocked", waitingFor: "webEnabled")
        tap("chat.message.send")
        XCTAssertTrue(app.staticTexts["iOS phase two"].firstMatch.waitForExistence(timeout: 15))
        XCTAssertFalse(app.buttons["ai.enable"].exists)
        confirmAccountClear()
        app.buttons["Back"].tap()
        try await advance("iosCleared", waitingFor: "webSent")
        app.terminate()
        app.launch()
        tap("tab.chat")
        XCTAssertTrue(waitFor(agent).label.contains("Web phase two"))
        tap(agent)
        XCTAssertTrue(app.staticTexts["Web phase two"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertFalse(app.staticTexts["iOS phase two"].firstMatch.exists)
        XCTAssertFalse(app.staticTexts["Web phase one"].firstMatch.exists)
        captureVisual("web-new-round")
        try await advance("iosSaw", waitingFor: "webCleared")
        app.buttons["Back"].tap()
        let clearedPreview = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS %@", "No messages yet"), object: waitFor(agent))
        let clearedResult = await XCTWaiter.fulfillment(of: [clearedPreview], timeout: 10)
        XCTAssertEqual(clearedResult, .completed)
        tap(agent)
        XCTAssertTrue(app.staticTexts["No messages yet"].firstMatch.waitForExistence(timeout: 10))
        let input = waitFor("chat.message.input")
        input.tap()
        input.typeText("iOS phase three")
        tap("chat.message.send")
        XCTAssertTrue(app.staticTexts["iOS phase three"].firstMatch.waitForExistence(timeout: 15))
        XCTAssertFalse(app.staticTexts["Web phase two"].firstMatch.exists)
        captureVisual("ios-new-round")
        app.buttons["Back"].tap()
        tap(human)
        waitFor("chat.message." + fixture.human_message_id)
        try await advance("iosSent", waitingFor: "webHumanCleared")
        app.buttons["Back"].tap()
        app.terminate()
        app.launch()
        tap("tab.chat")
        XCTAssertTrue(waitFor(human).label.contains("No messages yet"))
        tap(human)
        XCTAssertTrue(app.staticTexts["No messages yet"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertFalse(app.descendants(matching: .any)["chat.message." + fixture.human_message_id].exists)
        captureVisual("web-cleared-human")
        try await advance("iosDone", waitingFor: "")
    }

    func testAnonymousHelpRetriesInitialFailureInPlace() throws {
        let server = try RecentNotesServer(libraryFixture: .activeNote)
        defer { app.terminate(); server.stop() }
        app.launchArguments.append("--ui-test-report")
        try openPrivacyFixture(server)
        tapFirstHittableButton(label: "Open menu")
        tap("side-menu.help")
        tap("web.retry")
        XCTAssertTrue(app.webViews.staticTexts["Report a Bug"].firstMatch.waitForExistence(timeout: 15))
        XCTAssertFalse(app.buttons["web.retry"].exists)
        XCTAssertEqual(server.helpLoads, 2)
    }

    func testAccountDeletionFromSettingsAndFreshRecoveryAfterRelaunch() throws {
        let server = try RecentNotesServer(libraryFixture: .accountDeletion)
        defer { app.terminate(); server.stop() }
        let origin = try server.start()
        try openPrivacyFixture(server, origin: origin)
        tapFirstHittableButton(label: "Open menu")
        tap("side-menu.settings")
        tap("settings.account-privacy")
        let entry = app.buttons["account-privacy.delete-account"]
        for _ in 0..<4 where !entry.isHittable { app.swipeUp() }
        XCTAssertTrue(entry.isHittable)
        entry.tap()

        func verify() {
            let identifier = waitFor("deletion.identifier")
            identifier.tap()
            identifier.typeText("15500001111")
            let password = waitFor("deletion.password")
            password.tap()
            password.typeText("test")
            tap("deletion.verify")
        }
        verify()
        tap("deletion.request")
        app.alerts.buttons["Cancel"].tap()
        XCTAssertEqual(server.deletionRequests, 0)
        captureVisual("deletion-review")
        tap("deletion.request")
        app.alerts.buttons["Request deletion"].tap()
        XCTAssertEqual(waitFor("deletion.deadline").label, "2026-12-31 01:23:45 UTC")
        waitForSessionPhase("signed-out", timeout: 10)
        XCTAssertEqual(server.deletionRequests, 1)
        XCTAssertFalse(app.buttons["deletion.restore"].exists)
        captureVisual("deletion-receipt")
        app.terminate()

        app.launchArguments = ["-chorai_introduction_seen", "YES"]
        app.launchEnvironment = [APIEnvironment.overrideEnvironmentKey: origin]
        app.launch()
        let phone = waitFor("signin.email")
        phone.tap()
        phone.typeText("15500001111")
        let password = waitFor("signin.password")
        password.tap()
        password.typeText("test")
        tap("signin.submit")
        XCTAssertTrue(waitFor("signin.error").label.contains("Check deletion status"))
        _ = waitFor("signin.help")
        captureVisual("deletion-login-blocked")
        XCTAssertEqual(server.restorations, 0)
        let check = waitForButton("signin.deletion-status")
        if !check.isHittable { app.swipeUp() }
        check.tap()
        verify()
        XCTAssertEqual(waitFor("deletion.deadline").label, "2026-12-31 01:23:45 UTC")
        XCTAssertEqual(server.restorations, 0)
        captureVisual("deletion-recovery")
        tap("deletion.restore")
        app.alerts.buttons["Cancel"].tap()
        XCTAssertEqual(server.restorations, 0)
        tap("deletion.restore")
        app.alerts.buttons["Restore account"].tap()
        waitFor("deletion.restored")
        XCTAssertEqual(server.restorations, 1)
        captureVisual("deletion-restored")
        tap("deletion.done")
        waitFor("signin.email")
        waitForSessionPhase("signed-out", timeout: 10)
        XCTAssertFalse(app.tabBars.buttons["Library"].exists)
    }

    func testAccountPrivacyOpensBothLegalDocuments() throws {
        verifyAccountPrivacyLegalDocuments(requirePublishedContent: false)
    }

    func testAccountPrivacyLoadsPublishedLegalDocuments() throws {
        guard ProcessInfo.processInfo.environment["CHORAI_UI_TEST_PUBLISHED_LEGAL"] == "1" else {
            throw XCTSkip("Requires explicit opt-in to the public policy website")
        }
        verifyAccountPrivacyLegalDocuments(requirePublishedContent: true)
    }

    private func verifyAccountPrivacyLegalDocuments(requirePublishedContent: Bool) {
        app.launchArguments.append("--ui-test-settings")
        app.launch()

        waitFor("screen.settings.loaded")
        tap("settings.account-privacy")
        waitFor("screen.account-privacy")

        for (identifier, title, heading) in [
            ("account-privacy.privacy-policy", "Privacy Policy", "Privacy Policy"),
            ("account-privacy.user-agreement", "User Agreement", "Terms of Service")
        ] {
            let entry = waitForButton(identifier)
            for _ in 0..<4 where !entry.isHittable { app.swipeUp() }
            XCTAssertTrue(entry.isHittable)
            XCTAssertGreaterThanOrEqual(entry.frame.height, 44)
            XCTAssertGreaterThanOrEqual(entry.frame.width, 44)
            captureVisual("\(identifier)-entry")
            entry.tap()

            let navigation = app.navigationBars[title]
            XCTAssertTrue(navigation.waitForExistence(timeout: 10))
            let webView = app.webViews.firstMatch
            XCTAssertTrue(webView.waitForExistence(timeout: 10))
            if requirePublishedContent {
                let contentHeading = webView.staticTexts[heading].firstMatch
                XCTAssertTrue(contentHeading.waitForExistence(timeout: 30),
                              "The published document must load inside the WebView")
                XCTAssertTrue(contentHeading.isHittable)
            }
            captureVisual(identifier)
            navigation.buttons.firstMatch.tap()
            waitFor("screen.account-privacy")
        }
    }

    func testSettingsEditProfileBackReturnsToSettings() throws {
        app.launchArguments.append("--ui-test-settings")
        app.launch()

        waitFor("screen.settings.loaded")
        tap("settings.personal-data")
        waitFor("screen.edit-profile.loaded")

        let backButton = waitForButton("edit-profile.back")
        XCTAssertGreaterThanOrEqual(backButton.frame.width, 44)
        XCTAssertGreaterThanOrEqual(backButton.frame.height, 44)
        backButton.tap()

        waitForMissing("screen.edit-profile.loaded")
        waitFor("screen.settings.loaded")
    }

    func testSettingsEditProfileOffersAccessibleBackgroundUpload() throws {
        app.launchArguments.append("--ui-test-settings")
        app.launch()

        waitFor("screen.settings.loaded")
        tap("settings.personal-data")
        waitFor("screen.edit-profile.loaded")

        let backgroundButton = waitForButton("edit-profile.background")
        XCTAssertEqual(backgroundButton.label, "Add background photo")
        XCTAssertGreaterThanOrEqual(backgroundButton.frame.width, 44)
        XCTAssertGreaterThanOrEqual(backgroundButton.frame.height, 44)
        captureVisual("edit-profile-empty-background")
    }

    func testSettingsShowsSingleInvitationCreditsEntry() throws {
        app.launchArguments.append("--ui-test-settings")
        app.launch()

        waitFor("screen.settings.loaded")
        let rows = app.buttons.matching(
            identifier: "settings.invitation-credits"
        )
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows.firstMatch.value as? String, "230 Credits")
        XCTAssertFalse(app.staticTexts["Upgrade"].exists)

        for _ in 0..<3 where !rows.firstMatch.isHittable {
            app.swipeUp()
        }
        XCTAssertTrue(rows.firstMatch.isHittable)
        rows.firstMatch.tap()
        waitFor("screen.invitation-credits")
    }

    func testSidebarShowsCreditWhileMyProfileOmitsIt() throws {
        app.launchArguments.append("--ui-test-profile-credit-surfaces")
        app.launch()

        waitFor("adaptive-layout.drawer")
        XCTAssertEqual(
            waitFor("side-menu.credit-balance").label,
            "230 Credits"
        )
        XCTAssertFalse(app.staticTexts["SYN"].exists)
        XCTAssertEqual(
            app.staticTexts.matching(
                NSPredicate(format: "label CONTAINS[c] %@", "Premium Credit")
            ).count,
            0
        )

        tap("side-menu.profile")
        waitFor("profile.primary-surface")
        XCTAssertFalse(exists("my-profile.credit-balance", timeout: 2))
        XCTAssertEqual(
            app.staticTexts.matching(
                NSPredicate(format: "label == %@", "Credits")
            ).count,
            0
        )
        XCTAssertFalse(app.staticTexts["SYN"].exists)
        XCTAssertEqual(
            app.staticTexts.matching(
                NSPredicate(format: "label CONTAINS[c] %@", "Premium Credit")
            ).count,
            0
        )
    }

    func testMyProfileHeaderExposesChatShortcutWhileCardsKeepHomeActions() {
        let cardID = "my-profile-actions-fixture"
        app.launchArguments.append("--ui-test-my-profile-actions")
        app.launch()

        waitFor("profile.primary-surface")

        let chat = waitForButton("my-profile.chat")
        XCTAssertGreaterThanOrEqual(chat.frame.width, 44)
        XCTAssertGreaterThanOrEqual(chat.frame.height, 44)
        XCTAssertFalse(exists("profile.chat.\(cardID)", timeout: 2))

        let menu = waitForButton("profile.card.menu.\(cardID)")
        XCTAssertGreaterThanOrEqual(menu.frame.width, 44)
        XCTAssertGreaterThanOrEqual(menu.frame.height, 44)
        menu.tap()

        XCTAssertFalse(exists("popup-menu.overlay", timeout: 1))
        for action in [
            "edit", "spark", "merge", "private", "share", "link", "root",
            "remove", "pin",
        ] {
            let actionButton = app.buttons["popup-menu.item.\(action)"]
            XCTAssertTrue(
                actionButton.exists,
                "My Profile action is missing: \(action)"
            )
            XCTAssertTrue(
                actionButton.isHittable,
                "My Profile action is not reachable: \(action)"
            )
        }
        // A system Menu hides the navigation bar from hit-testing. Dismiss at
        // the visible empty left margin, instead of asking XCTest for its hit point.
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.04, dy: 0.14)).tap()
        XCTAssertFalse(app.buttons["popup-menu.item.edit"].exists)
        captureVisual("remediation-my-profile")

        chat.tap()
        XCTAssertEqual(
            waitFor("chat.detail.conversation-id", timeout: 10).label,
            "conversation_with_act_agent_fixture"
        )
    }

    func testInvitationCreditsDecodeLiveGoResponses() throws {
        let liveGoBaseURL = "http://127.0.0.1:8081"
        guard let session = fetchSmokeSession(
            email: "ios-smoke-a-20260619@example.com",
            password: "Password123",
            baseURL: liveGoBaseURL
        ) else {
            XCTFail("Unable to authenticate against Go on port 8081")
            return
        }
        seedAppSession(session)
        app.launchEnvironment["CHORAI_API_BASE_URL"] = liveGoBaseURL
        launchAuthenticatedApp()

        waitFor("tab.flow", timeout: 30)
        tap("side-menu.open")
        tap("side-menu.settings")
        waitFor("screen.settings.loaded", timeout: 20)

        let settingsRow = waitFor("settings.invitation-credits")
        for _ in 0..<4 where !settingsRow.isHittable {
            app.swipeUp()
        }
        XCTAssertTrue(settingsRow.isHittable)
        settingsRow.tap()

        waitFor("screen.invitation-credits", timeout: 20)
        let credit = waitFor(
            "invitation-credits.balance.credit",
            timeout: 20
        )
        let creditValue = try XCTUnwrap(credit.value as? String)
        XCTAssertNotNil(Int(creditValue))
        XCTAssertFalse(app.descendants(matching: .any)[
            "invitation-credits.balance.premium-credit"
        ].exists)
        waitFor("invitation-credits.referral.code", timeout: 20)
        XCTAssertFalse(app.descendants(matching: .any)[
            "invitation-credits.balance.error"
        ].exists)
        XCTAssertFalse(app.descendants(matching: .any)[
            "invitation-credits.referral.error"
        ].exists)

        openInvitationCreditDetail(
            link: "invitation-credits.history.link",
            screen: "screen.invitation-history",
            empty: "invitation-history.empty",
            rowPrefix: "invitation-history.row.",
            error: "invitation-history.error"
        )
        openInvitationCreditDetail(
            link: "invitation-credits.rewards.link",
            screen: "screen.invitation-rewards",
            empty: "invitation-rewards.empty",
            rowPrefix: "invitation-rewards.row.",
            error: "invitation-rewards.error"
        )
        openInvitationCreditDetail(
            link: "invitation-credits.ledger.link",
            screen: "screen.credit-ledger",
            empty: "credit-ledger.empty",
            rowPrefix: "credit-ledger.row.",
            error: "credit-ledger.error"
        )
    }

    func testChoraProfileFixtureStates() throws {
        app.launchArguments.append("--ui-test-settings")
        app.launch()

        waitFor("screen.settings.loaded")
        XCTAssertEqual(
            waitFor("settings.profile.autoload").label,
            "disabled"
        )
        XCTAssertFalse(app.alerts.firstMatch.waitForExistence(timeout: 2))
        let choraRows = app.buttons.matching(
            identifier: "settings.choraProfile"
        )
        XCTAssertEqual(choraRows.count, 1)
        XCTAssertEqual(choraRows.firstMatch.label, "Chora Profile")
        for _ in 0..<3 where !choraRows.firstMatch.isHittable {
            app.swipeUp()
        }
        XCTAssertTrue(choraRows.firstMatch.isHittable)
        choraRows.firstMatch.tap()
        waitFor("screen.choraProfile")

        launchChoraProfileFixture(mode: "loaded")
        waitFor("chora.identity.section")
        waitFor("chora.growth.section")
        XCTAssertEqual(waitFor("chora.growth.stage").label, "Co-Think")
        XCTAssertEqual(
            waitFor("chora.growth.curiosity").value as? String,
            "2 out of 12"
        )
        app.swipeUp(); app.swipeUp()
        waitFor("chora.sources.section")
        let localNotes = waitFor("chora.sources.localNotes")
        XCTAssertTrue(
            (localNotes.value as? String)?.contains("Collapsed") == true
        )
        waitFor("chora.chat.section")
        XCTAssertEqual(
            waitFor("chora.profile.section-order").value as? String,
            "Identity, Growth, Soul Sources, Chat History"
        )
        let clearChat = waitFor("chora.chat.clear")
        for _ in 0..<4 where !clearChat.isHittable { app.swipeUp() }
        XCTAssertTrue(clearChat.isHittable)
        clearChat.tap()
        let clearChatAlert = app.alerts["Hide on This Device?"]
        XCTAssertTrue(clearChatAlert.waitForExistence(timeout: 5))
        XCTAssertTrue(clearChatAlert.buttons["Hide Previous Messages"].exists)
        clearChatAlert.buttons["Cancel"].tap()

        launchChoraProfileFixture(mode: "partial-save")
        replaceShortFixtureText("chora.identity.displayName", with: "Nova")
        replaceShortFixtureText(
            "chora.identity.preferredAddress",
            with: "Captain"
        )
        tap("chora.identity.save")
        waitFor("chora.identity.error.preferredAddress")
        XCTAssertFalse(
            app.descendants(matching: .any)[
                "chora.identity.error.displayName"
            ].exists
        )
        XCTAssertEqual(
            waitFor("chora.identity.displayName").value as? String,
            "Nova"
        )
        XCTAssertEqual(
            waitFor("chora.identity.preferredAddress").value as? String,
            "Captain"
        )
        replaceShortFixtureText(
            "chora.identity.preferredAddress",
            with: "Avery"
        )
        XCTAssertFalse(waitFor("chora.identity.save").isEnabled)

        launchChoraProfileFixture(mode: "saving")
        replaceShortFixtureText("chora.identity.displayName", with: "Nova")
        tap("chora.identity.save")
        let saving = waitFor("chora.identity.save")
        XCTAssertEqual(saving.label, "Saving…")
        XCTAssertFalse(saving.isEnabled)

        launchChoraProfileFixture(mode: "local-import-active")
        app.swipeUp(); app.swipeUp()
        tap("chora.sources.localNotes")
        waitFor("chora.sources.localNotes.active")
        XCTAssertEqual(
            app.buttons.matching(
                identifier: "chora.sources.localNotes.cancel"
            ).count,
            1
        )
        XCTAssertFalse(
            app.buttons["chora.sources.localNotes.start"].exists
        )
        tap("chora.sources.localNotes.cancel")
        XCTAssertTrue(app.alerts["Cancel Import?"].waitForExistence(timeout: 5))
        app.alerts["Cancel Import?"].buttons["Keep Importing"].tap()

        launchChoraProfileFixture(mode: "local-import-done")
        app.swipeUp(); app.swipeUp()
        tap("chora.sources.localNotes")
        waitFor("chora.sources.localNotes.done")
        XCTAssertFalse(app.buttons["chora.sources.localNotes.cancel"].exists)
        let importedFile = waitFor(
            "chora.sources.localNotes.file.source_fixture"
        )
        XCTAssertEqual(importedFile.value as? String, "Imported")
        importedFile.tap()
        XCTAssertEqual(
            waitFor("screen.detail.card-id", timeout: 10).label,
            "ast_fixture"
        )

        launchChoraProfileFixture(mode: "local-import-cancelled")
        app.swipeUp(); app.swipeUp()
        let cancelledSummary = waitFor("chora.sources.localNotes")
        waitFor("chora.sources.localNotes.cancelled")
        XCTAssertTrue(
            (cancelledSummary.value as? String)?.contains("Cancelled") == true
        )
        tap("chora.sources.localNotes")
        XCTAssertFalse(app.buttons["chora.sources.localNotes.cancel"].exists)

        launchChoraProfileFixture(mode: "inline-errors")
        app.swipeUp(); app.swipeUp()
        tap("chora.sources.localNotes")
        waitFor("chora.sources.localNotes.error")
        waitFor("chora.sources.localNotes.inlineError")
        tap("chora.sources.notion")
        waitFor("chora.sources.notion.unavailable")
        waitFor("chora.sources.notion.error")

        launchChoraProfileFixture(mode: "notion-disconnected")
        app.swipeUp(); app.swipeUp()
        tap("chora.sources.notion")
        waitFor("chora.sources.notion.disconnected")
        waitFor("chora.sources.notion.connect")

        launchChoraProfileFixture(mode: "notion-connected")
        app.swipeUp(); app.swipeUp()
        tap("chora.sources.notion")
        waitFor("chora.sources.notion.connected")
        let page = waitFor("chora.sources.notion.page.page_fixture")
        page.tap()
        XCTAssertTrue(page.isSelected)
        waitFor("chora.sources.notion.import")
        tap("chora.sources.notion.disconnect")
        XCTAssertTrue(
            app.alerts["Disconnect Notion?"].waitForExistence(timeout: 5)
        )
        app.alerts["Disconnect Notion?"].buttons["Keep Connected"].tap()

        launchChoraProfileFixture(mode: "notion-import-active")
        app.swipeUp(); app.swipeUp()
        tap("chora.sources.notion")
        tap("chora.sources.notion.page.page_fixture")
        tap("chora.sources.notion.import")
        waitFor("chora.sources.notion.import.running")
        XCTAssertFalse(waitFor("chora.sources.notion.import").isEnabled)

        app.terminate()
        app = XCUIApplication()
        app.launchArguments.append("--ui-test-library")
        app.launch()
        XCTAssertEqual(waitFor("library.fixture.session").label, "isolated")
        XCTAssertFalse(app.alerts.firstMatch.waitForExistence(timeout: 2))
        let libraryPlus = waitFor("note.create")
        XCTAssertEqual(
            app.descendants(matching: .any).matching(
                identifier: "note.create"
            ).count,
            1
        )
        XCTAssertTrue(libraryPlus.isHittable)
        libraryPlus.tap()
        waitFor("cardEditorContent")
    }

    func testLibrarySearchRetriesOnlyTheFailedPageAndClearsAnInvalidOwner() throws {
        continueAfterFailure = false
        let server = try RecentNotesServer(libraryFixture: .activeNote)
        defer { app.terminate(); server.stop() }
        app.launchEnvironment = [APIEnvironment.overrideEnvironmentKey: try server.start(), "CHORAI_UI_TEST": "1",
            "CHORAI_UI_TEST_AUTH_TOKEN": server.token, "CHORAI_UI_TEST_ACTOR_ID": server.actorID]
        app.launch()
        openOrdinaryLibrary()
        tapButton("home.search")
        let input = app.textFields["home.search.input"]
        XCTAssertTrue(input.waitForExistence(timeout: 8))
        input.tap()
        input.typeText("field\n")
        let retry = waitForButton("home.search.retry")
        XCTAssertEqual(server.searchPages, [1, 2])
        XCTAssertTrue(exists("card.home.ast_22", timeout: 2))
        XCTAssertTrue(retry.isHittable)
        captureVisual("library-page-retry")
        retry.tap()
        waitFor("card.home.ast_21")
        XCTAssertTrue(exists("card.home.ast_22", timeout: 2))
        XCTAssertEqual(server.searchPages, [1, 2, 2])
        XCTAssertFalse(retry.exists)

        tapButton("home.search.clear")
        input.tap()
        input.typeText("invalid\n")
        waitForButton("home.search.retry")
        XCTAssertEqual(server.searchPages, [1, 2, 2, 1, 2])
        XCTAssertFalse(exists("card.home.ast_22", timeout: 1))
        XCTAssertFalse(exists("card.home.ast_21", timeout: 1))
    }

    func testLibrarySearchTransformsHeaderAndWaitsForKeyboardSubmit() {
        app.launchArguments.append("--ui-test-library")
        app.launch()

        waitFor("library.fixture.session")
        let normalFilter = waitForButton("home.filter")
        let searchButton = waitForButton("home.search")
        let normalHeaderTop = waitForButton("home.segment.notes").frame.minY
        XCTAssertTrue(normalFilter.isHittable)
        XCTAssertTrue(searchButton.isHittable)
        XCTAssertFalse(app.textFields["home.search.input"].exists)

        searchButton.tap()

        let input = app.textFields["home.search.input"]
        XCTAssertTrue(input.waitForExistence(timeout: 8))
        let close = waitForButton("home.search.close")
        let inlineFilter = waitForButton("home.search.filter")
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(keyboard.waitForExistence(timeout: 10))
        let keyboardLayoutDescription = [
            "input=\(input.frame)",
            "close=\(close.frame)",
            "filter=\(inlineFilter.frame)",
            "keyboard=\(keyboard.frame)",
            "app=\(app.frame)",
        ].joined(separator: " ")
        XCTAssertTrue(input.isHittable, keyboardLayoutDescription)
        XCTAssertTrue(close.isHittable, keyboardLayoutDescription)
        XCTAssertTrue(inlineFilter.isHittable, keyboardLayoutDescription)
        XCTAssertEqual(
            close.frame.minY,
            normalHeaderTop,
            accuracy: 2,
            "The inline Library header must not move when its keyboard opens"
        )
        XCTAssertGreaterThanOrEqual(close.frame.minY, app.frame.minY)
        XCTAssertLessThanOrEqual(
            inlineFilter.frame.maxY,
            keyboard.frame.minY + 1,
            "Every Library search control must stay above the keyboard"
        )
        XCTAssertGreaterThanOrEqual(close.frame.height, 44)
        XCTAssertGreaterThanOrEqual(inlineFilter.frame.height, 44)
        XCTAssertGreaterThan(inlineFilter.frame.minX, input.frame.minX)
        captureVisual("library-inline-search-keyboard-safe")
        XCTAssertFalse(app.buttons["home.filter"].exists)
        XCTAssertFalse(app.buttons["home.search"].exists)
        XCTAssertFalse(app.staticTexts["My Collection"].exists)
        XCTAssertFalse(app.staticTexts["Label"].exists)
        XCTAssertFalse(app.staticTexts["Time"].exists)

        input.typeText("design")
        waitForButton("home.search.clear")
        XCTAssertFalse(
            app.descendants(matching: .any)["home.search.results"].exists,
            "Typing must keep the current Library list until keyboard Search"
        )

        input.typeText("\n")
        waitFor("home.search.results")
        waitFor("card.home.library-search-note-design")
        XCTAssertTrue(
            app.staticTexts.matching(
                NSPredicate(format: "label CONTAINS %@", "1 result")
            ).firstMatch.waitForExistence(timeout: 2)
        )
        captureVisual("library-inline-search-submitted")

        waitForButton("home.search.clear").tap()
        XCTAssertFalse(
            app.descendants(matching: .any)["home.search.results"]
                .waitForExistence(timeout: 1)
        )
        XCTAssertTrue(input.isHittable)

        waitForButton("home.search.close").tap()
        XCTAssertTrue(waitForButton("home.filter").isHittable)
        XCTAssertTrue(waitForButton("home.search").isHittable)
        XCTAssertFalse(app.textFields["home.search.input"].exists)

        waitForButton("home.segment.collect").tap()
        waitForButton("home.search").tap()
        let collectInput = app.textFields["home.search.input"]
        XCTAssertTrue(collectInput.waitForExistence(timeout: 8))
        collectInput.typeText("design\n")
        waitFor("home.search.results")
        waitFor("card.home.library-search-collect-design")
        captureVisual("library-inline-search-collect-result")
    }

    func testChoraProfileLoadedFixtureRendersOrderedProductionSections() throws {
        app.launchArguments.append("--ui-test-chora-profile")
        app.launchEnvironment["CHORAI_CHORA_PROFILE_FIXTURE_MODE"] = "loaded"
        app.launch()

        waitFor("screen.choraProfile")
        XCTAssertTrue(app.staticTexts["Chora Profile"].exists)
        XCTAssertTrue(app.buttons["Back"].isHittable)
        let identity = waitFor("chora.identity.section")
        waitFor("chora.identity.avatar")
        waitFor("chora.identity.displayName")
        waitFor("chora.identity.preferredAddress")
        let save = waitFor("chora.identity.save")
        XCTAssertGreaterThanOrEqual(save.frame.height, 44)
        XCTAssertLessThanOrEqual(save.frame.height, 60)

        let growth = waitFor("chora.growth.section")
        XCTAssertEqual(waitFor("chora.growth.stage").label, "Co-Think")
        for dimension in [
            "curiosity", "insight", "creativity", "empathy", "judgment",
            "resonance"
        ] {
            waitFor("chora.growth.\(dimension)")
        }

        app.swipeUp()
        let sources = waitFor("chora.sources.section")
        waitFor("chora.sources.localNotes")
        waitFor("chora.sources.notion")

        app.swipeUp()
        let chat = waitFor("chora.chat.section")
        waitFor("chora.chat.clear")
        XCTAssertTrue(
            app.staticTexts["Previous messages are hidden on this device."]
                .exists
        )
        XCTAssertLessThan(identity.frame.minY, growth.frame.minY)
        XCTAssertLessThan(growth.frame.minY, sources.frame.minY)
        XCTAssertLessThan(sources.frame.minY, chat.frame.minY)

        let notion = waitFor("chora.sources.notion")
        XCTAssertTrue((notion.value as? String)?.contains("Collapsed") == true)
        notion.tap()
        XCTAssertTrue((notion.value as? String)?.contains("Expanded") == true)
    }

    func testChoraProfileUsesBrandFallbackForMissingAgentAvatar() throws {
        launchChoraProfileFixture(mode: "loaded")

        let avatar = waitFor("chora.identity.avatar")
        XCTAssertEqual(avatar.value as? String, "Brand default avatar")
    }

    func testChoraLocalNotesPickerAndExactAssetDestination() throws {
        launchChoraProfileFixture(mode: "local-import-done")
        app.swipeUp(); app.swipeUp()
        tap("chora.sources.localNotes")

        waitFor("chora.sources.localNotes.chooseFiles")
        tap("chora.sources.localNotes.file.source_fixture")

        XCTAssertEqual(
            waitFor("screen.detail.card-id", timeout: 10).label,
            "ast_fixture"
        )
    }

    func testChoraDestructiveActionsAndOAuthUseProductionConfirmations() throws {
        launchChoraProfileFixture(mode: "local-import-active")
        app.swipeUp(); app.swipeUp()
        tap("chora.sources.localNotes")
        tap("chora.sources.localNotes.cancel")
        XCTAssertTrue(app.alerts["Cancel Import?"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.alerts["Cancel Import?"].buttons["Keep Importing"].exists)
        app.alerts["Cancel Import?"].buttons["Keep Importing"].tap()

        launchChoraProfileFixture(mode: "notion-connected")
        app.swipeUp(); app.swipeUp()
        tap("chora.sources.notion")
        tap("chora.sources.notion.disconnect")
        XCTAssertTrue(app.alerts["Disconnect Notion?"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.alerts["Disconnect Notion?"].buttons["Keep Connected"].exists)
        app.alerts["Disconnect Notion?"].buttons["Keep Connected"].tap()

        launchChoraProfileFixture(mode: "notion-disconnected")
        app.swipeUp(); app.swipeUp()
        tap("chora.sources.notion")
        tap("chora.sources.notion.connect")
        waitFor("chora.sources.notion.oauth.cancelled")
        XCTAssertFalse(app.alerts.firstMatch.exists)
    }

    func testActorScopedChatClearFiltersListAndDetailThenPostCutoffReappears() throws {
        app.launchArguments.append("--ui-test-chat-visibility")
        app.launch()

        tap("chat.fixture.open-list")
        waitFor("chat.conversation.conversation_before")
        tap("chat.conversation.conversation_before")
        waitFor("chat.message.message_before")
        app.buttons["Back"].tap()
        app.buttons["Back"].tap()

        tap("chat.fixture.open-clear")
        tap("chora.chat.clear")
        let alert = app.alerts["Hide on This Device?"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        alert.buttons["Hide Previous Messages"].tap()
        app.buttons["Back"].tap()

        tap("chat.fixture.open-list")
        XCTAssertEqual(
            waitFor("chat.visibility.contract").label,
            "human_a|1|false|0"
        )
        XCTAssertFalse(
            app.descendants(matching: .any)[
                "chat.conversation.conversation_before"
            ].exists
        )
        app.buttons["Back"].tap()

        tap("chat.fixture.open-other-list")
        waitFor("chat.conversation.conversation_other_actor")
        app.buttons["Back"].tap()

        tap("chat.fixture.publish-post-cutoff")
        tap("chat.fixture.open-list")
        tap("chat.conversation.conversation_before")
        waitFor("chat.message.message_after")
        XCTAssertFalse(app.descendants(matching: .any)["chat.message.message_before"].exists)
    }

    func testChatUsesBrandFallbackAvatarForBackendDefaultAvatar() throws {
        app.launchArguments.append("--ui-test-chat-visibility")
        app.launch()

        tap("chat.fixture.open-list")
        let avatar = waitFor("chat.conversation.avatar.conversation_before")
        XCTAssertEqual(avatar.label, "Chora default avatar")
    }

    func testChatShowsAccessibleTypingStateInHeaderOnly() throws {
        app.launchArguments.append("--ui-test-chat-visibility")
        app.launch()

        tap("chat.fixture.open-typing-list")
        tap("chat.conversation.conversation_typing")

        let headerIdentity = waitFor("chat.header.identity")
        let firstMessage = app.staticTexts
            .matching(identifier: "chat.message.message_before")
            .firstMatch
        XCTAssertTrue(firstMessage.waitForExistence(timeout: 10))
        XCTAssertEqual(headerIdentity.label, "Chora is typing")
        XCTAssertLessThan(headerIdentity.frame.maxY, firstMessage.frame.minY)
        XCTAssertFalse(
            app.descendants(matching: .any)["chat.agent.thinking"].exists
        )
        XCTAssertFalse(app.staticTexts["Chora is thinking…"].exists)
        captureVisual("chat-header-typing-state")
    }

    func testChatRecoveryActionReturnsHeaderToTypingWithoutFailureTreatment() throws {
        app.launchArguments.append("--ui-test-chat-visibility")
        app.launch()

        tap("chat.fixture.open-recovery-list")
        tap("chat.conversation.conversation_recovery")

        let retry = waitForButton("chat.agent.retry")
        XCTAssertFalse(app.descendants(matching: .any)["chat.agent.failed"].exists)
        XCTAssertFalse(app.images["exclamationmark.circle"].exists)
        captureVisual("chat-agent-recovery-available")
        retry.tap()

        let headerIdentity = waitFor("chat.header.identity")
        let typing = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label == %@", "Chora is typing"),
            object: headerIdentity
        )
        XCTAssertEqual(XCTWaiter.wait(for: [typing], timeout: 10), .completed)
        XCTAssertEqual(waitFor("chat.fixture.retry-count").label, "1")
        let retryAttemptCount = waitFor("chat.fixture.retry-attempt-count")
        let retriedTwice = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label == %@", "3"),
            object: retryAttemptCount
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [retriedTwice], timeout: 10),
            .completed
        )
        XCTAssertFalse(app.descendants(matching: .any)["chat.agent.failed"].exists)
        captureVisual("chat-agent-recovery-state")
    }

    func testChatWithoutSendAcknowledgementRetainsComposer() throws {
        app.launchArguments.append("--ui-test-chat-visibility")
        app.launchEnvironment["CHORAI_API_BASE_URL"] = UITestAPIConfiguration.baseURL
        app.launchEnvironment["CHORAI_UI_TEST_CHAT_SEND_SCOPE"] = UUID().uuidString
        app.launch()

        tap("chat.fixture.open-list")
        tap("chat.conversation.conversation_before")
        waitFor("chat.message.message_before")
        let input = waitFor("chat.message.input")
        input.tap()
        input.typeText("Keep this unacknowledged draft")
        tap("chat.message.send")

        // This existing fixture completes without a successful send receipt.
        // The production composer must not treat invocation as acceptance.
        XCTAssertEqual(input.value as? String, "Keep this unacknowledged draft")
        captureVisual("chat-unacknowledged-draft")
    }

    func testChatConfirmedMessageVisibleAfterReopening() throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["CHORAI_UI_TEST_CHAT_CONFIRMED_READ"] == "1",
              let conversationID = environment["CHORAI_UI_TEST_CHAT_CONVERSATION"], !conversationID.isEmpty,
              let content = environment["CHORAI_UI_TEST_CHAT_CONTENT"], !content.isEmpty,
              let scope = environment["CHORAI_UI_TEST_CHAT_SEND_SCOPE"], !scope.isEmpty,
              let token = environment["CHORAI_UI_TEST_AUTH_TOKEN"], !token.isEmpty,
              let actorID = environment["CHORAI_UI_TEST_ACTOR_ID"], !actorID.isEmpty,
              let baseURL = environment["CHORAI_API_BASE_URL"], !baseURL.isEmpty else {
            throw XCTSkip("Requires the original acknowledged ordinary Chat message; this case never sends")
        }
        seedAppSession(SmokeSession(token: token, actorId: actorID,
            email: environment["CHORAI_UI_TEST_EMAIL"] ?? "rc-chat@example.invalid",
            username: environment["CHORAI_UI_TEST_USERNAME"] ?? "rc-chat"))
        app.launchEnvironment["CHORAI_UI_TEST"] = "1"
        app.launchEnvironment["CHORAI_API_BASE_URL"] = baseURL
        app.launchEnvironment["CHORAI_UI_TEST_CHAT_SEND_SCOPE"] = scope
        for index in 0..<2 {
            app.launch()
            waitFor("tab.chat", timeout: 30)
            tap("tab.chat")
            tap("chat.conversation.\(conversationID)")
            let input = waitFor("chat.message.input")
            XCTAssertTrue(input.isEnabled)
            XCTAssertNotEqual(input.value as? String, content)
            XCTAssertFalse(app.descendants(matching: .any)["chat.message.send-error"].exists)
            let message = app.staticTexts[content].firstMatch
            XCTAssertTrue(message.waitForExistence(timeout: 15))
            let header = waitFor("chat.header.identity")
            func fullyVisible() -> Bool {
                message.isHittable && message.frame.minY >= header.frame.maxY
                    && message.frame.maxY <= input.frame.minY
            }
            for _ in 0..<5 where !fullyVisible() {
                app.scrollViews.firstMatch.swipeUp()
            }
            XCTAssertTrue(fullyVisible(), "The original message must be readable inside the viewport after scrolling")
            captureVisual("chat-confirmed-visible-\(index)")
            app.terminate()
        }
    }

    func testChatUnknownSendRecoversOriginalMessageAfterRelaunch() throws {
        let environment = ProcessInfo.processInfo.environment
        guard environment["CHORAI_UI_TEST_CHAT_UNKNOWN_RECOVERY"] == "1",
              let conversationID = environment["CHORAI_UI_TEST_CHAT_CONVERSATION"], !conversationID.isEmpty,
              let content = environment["CHORAI_UI_TEST_CHAT_CONTENT"], !content.isEmpty,
              let scope = environment["CHORAI_UI_TEST_CHAT_SEND_SCOPE"], !scope.isEmpty,
              let token = environment["CHORAI_UI_TEST_AUTH_TOKEN"], !token.isEmpty,
              let actorID = environment["CHORAI_UI_TEST_ACTOR_ID"], !actorID.isEmpty,
              let baseURL = environment["CHORAI_API_BASE_URL"], !baseURL.isEmpty else {
            throw XCTSkip("Requires an isolated ordinary-account Chat conversation and journaled lost/malformed receipts")
        }
        seedAppSession(SmokeSession(token: token, actorId: actorID,
            email: environment["CHORAI_UI_TEST_EMAIL"] ?? "rc-chat@example.invalid",
            username: environment["CHORAI_UI_TEST_USERNAME"] ?? "rc-chat"))
        app.launchEnvironment["CHORAI_UI_TEST"] = "1"
        app.launchEnvironment["CHORAI_API_BASE_URL"] = baseURL
        app.launchEnvironment["CHORAI_UI_TEST_CHAT_SEND_SCOPE"] = scope
        func openConversation() {
            waitFor("tab.chat", timeout: 30)
            tap("tab.chat")
            tap("chat.conversation.\(conversationID)")
            XCTAssertEqual(waitFor("chat.detail.conversation-id").label, conversationID)
            waitFor("chat.message.input")
        }
        app.launch()
        openConversation()
        let input = waitFor("chat.message.input")
        if environment["CHORAI_UI_TEST_CHAT_RESUME_EXISTING"] != "1" {
            input.tap()
            input.typeText(content)
            tap("chat.message.send")
            waitFor("chat.message.send-error", timeout: 45)
        }
        XCTAssertEqual(input.value as? String, content)
        XCTAssertFalse(input.isEnabled)
        captureVisual("chat-lost-receipt-retains-draft")

        for index in 0..<2 {
            app.terminate()
            app.launch()
            openConversation()
            let recovered = waitFor("chat.message.input")
            XCTAssertEqual(recovered.value as? String, content)
            XCTAssertFalse(recovered.isEnabled)
            XCTAssertEqual(waitForButton("chat.message.send").label, "Retry message")
            tap("chat.message.send")
            if index == 0 {
                waitFor("chat.message.send-error", timeout: 45)
                XCTAssertEqual(recovered.value as? String, content)
                captureVisual("chat-malformed-receipt-retains-draft")
            } else {
                let confirmed = XCTNSPredicateExpectation(
                    predicate: NSPredicate { _, _ in recovered.isEnabled && (recovered.value as? String) != content },
                    object: recovered)
                XCTAssertEqual(XCTWaiter.wait(for: [confirmed], timeout: 45), .completed)
                XCTAssertFalse(app.descendants(matching: .any)["chat.message.send-error"].exists)
                XCTAssertTrue(app.staticTexts[content].firstMatch.waitForExistence(timeout: 15))
                captureVisual("chat-original-message-recovered")
            }
        }
        app.terminate()
        app.launch()
        openConversation()
        XCTAssertTrue(waitFor("chat.message.input").isEnabled)
        XCTAssertNotEqual(waitFor("chat.message.input").value as? String, content)
        XCTAssertTrue(app.staticTexts[content].firstMatch.waitForExistence(timeout: 15))
        XCTAssertFalse(app.descendants(matching: .any)["chat.message.send-error"].exists)
        captureVisual("chat-confirmed-message-reopened")
    }

    func testChatRestoresLatestSentMessageAndHydratesCompactAttachment() throws {
        app.launchArguments.append("--ui-test-chat-visibility")
        app.launchEnvironment["CHORAI_API_BASE_URL"] = UITestAPIConfiguration.baseURL
        app.launchEnvironment["CHORAI_UI_TEST_CHAT_SEND_SCOPE"] = UUID().uuidString
        app.launch()

        tap("chat.fixture.open-attachment-list")
        XCTAssertEqual(
            waitFor("chat.conversation.avatar.conversation_attachment").value as? String,
            "/fixture-partner-avatar.png"
        )
        tap("chat.conversation.conversation_attachment")
        let message = waitFor("chat.message.message_with_attachment")
        let timestamp = message.staticTexts["2020-01-01"]
        XCTAssertTrue(timestamp.waitForExistence(timeout: 10))
        XCTAssertEqual(timestamp.label, "2020-01-01")
        XCTAssertEqual(message.value as? String, "/fixture-partner-avatar.png")
        XCTAssertEqual(
            waitFor("chat.attachment.avatar.ast_fixture_note").value as? String,
            "/fixture-avatar.png"
        )
        XCTAssertEqual(
            waitFor("chat.attachment.preview.ast_fixture_note").label,
            "Fixture note preview that must remain on one line"
        )

        let input = waitFor("chat.message.input")
        input.tap()
        input.typeText("Persisted fixture message")
        tap("chat.message.send")
        waitFor("chat.message.message_sent_persisted")

        app.buttons["Back"].tap()
        tap("chat.conversation.conversation_attachment")
        waitFor("chat.message.message_sent_persisted")
        waitFor("chat.attachment.preview.ast_fixture_note")
    }

    func testChoraProfileFixtureStatesStaySectionLocal() throws {
        launchChoraProfileFixture(mode: "loading")
        waitFor("chora.identity.loading")

        launchChoraProfileFixture(mode: "growth-error")
        waitFor("chora.growth.unavailable")
        XCTAssertFalse(app.alerts.firstMatch.exists)
        tap("chora.growth.unavailable.retry")
        XCTAssertEqual(waitFor("chora.growth.stage").label, "Co-Think")

        for (mode, identifier) in [
            ("local-import-active", "chora.sources.localNotes.active"),
            ("local-import-done", "chora.sources.localNotes.done"),
            ("local-import-failure", "chora.sources.localNotes.failure"),
            ("notion-disconnected", "chora.sources.notion.disconnected"),
            ("notion-connected", "chora.sources.notion.connected"),
            ("inline-errors", "chora.sources.localNotes.error")
        ] {
            launchChoraProfileFixture(mode: mode)
            app.swipeUp()
            app.swipeUp()
            waitFor(identifier)
            XCTAssertFalse(app.alerts.firstMatch.exists)
        }
    }

    func testChoraProfileLoadedFixtureSupportsAccessibilityText() throws {
        app.launchArguments += [
            "--ui-test-chora-profile",
            "-UIPreferredContentSizeCategoryName",
            "UICTContentSizeCategoryAccessibilityXXXL"
        ]
        app.launchEnvironment["CHORAI_CHORA_PROFILE_FIXTURE_MODE"] = "loaded"
        app.launch()

        waitFor("chora.identity.section")
        let displayName = waitFor("chora.identity.displayName")
        XCTAssertEqual(displayName.label, "Display name")
        XCTAssertTrue(displayName.frame.intersects(app.frame))
        app.swipeUp()
        waitFor("chora.growth.section")
        XCTAssertFalse(waitFor("chora.growth.curiosity").value as? String == "")
        app.swipeUp()
        let local = waitFor("chora.sources.localNotes")
        XCTAssertTrue((local.value as? String)?.contains("Collapsed") == true)
        XCTAssertTrue(local.frame.intersects(app.frame))
        let notion = waitFor("chora.sources.notion")
        XCTAssertTrue((notion.value as? String)?.contains("Collapsed") == true)
        app.swipeUp()
        let clear = waitFor("chora.chat.clear")
        for _ in 0..<4 where !clear.isHittable { app.swipeUp() }
        XCTAssertTrue(clear.isHittable)
        clear.tap()
        let alert = app.alerts["Hide on This Device?"]
        XCTAssertTrue(alert.waitForExistence(timeout: 5))
        XCTAssertTrue(alert.staticTexts["Previous messages will be hidden on this device. They are not deleted from Chorai."].exists)
        XCTAssertTrue(alert.buttons["Hide Previous Messages"].exists)
        XCTAssertTrue(alert.buttons["Cancel"].exists)
    }

    func testChoraProfilePartialSaveKeepsOnlyFailedDraft() throws {
        launchChoraProfileFixture(mode: "partial-save")
        replaceShortFixtureText("chora.identity.displayName", with: "Nova")
        replaceShortFixtureText(
            "chora.identity.preferredAddress",
            with: "Captain"
        )

        tap("chora.identity.save")

        waitFor("chora.identity.error.preferredAddress")
        XCTAssertFalse(
            app.descendants(matching: .any)[
                "chora.identity.error.displayName"
            ].exists
        )
        XCTAssertEqual(
            waitFor("chora.identity.displayName").value as? String,
            "Nova"
        )
        XCTAssertEqual(
            waitFor("chora.identity.preferredAddress").value as? String,
            "Captain"
        )
    }

    func testChoraProfileRecoveryAndCanonicalNotionImportFixtures() throws {
        for (mode, identifiers) in [
            ("notion-connected", ["chora.sources.notion.page.page_fixture"]),
            ("notion-connected-error", ["chora.sources.notion.connected", "chora.sources.notion.error"]),
            ("notion-status-failed", ["chora.sources.notion.unavailable", "chora.sources.notion.retryStatus"]),
            ("local-initial-load-failure", ["chora.sources.localNotes.reload"]),
            ("local-relaunch-ambiguity", ["chora.sources.localNotes.reselect"]),
            ("local-pre-receipt", ["chora.sources.localNotes.submitting"]),
            ("notion-import-active", ["chora.sources.notion.import.receipt", "chora.sources.notion.import.running"]),
            ("notion-import-done", ["chora.sources.notion.import.done", "chora.sources.notion.import.imported", "chora.sources.notion.sync.page_fixture"]),
            ("notion-import-failure", ["chora.sources.notion.import.failed", "chora.sources.notion.import.failure.page_fixture", "chora.sources.notion.sync.page_fixture"])
        ] {
            launchChoraProfileFixture(mode: mode)
            app.swipeUp()
            app.swipeUp()
            let notionOrLocal = mode.hasPrefix("local-")
                ? "chora.sources.localNotes"
                : "chora.sources.notion"
            tap(notionOrLocal)
            if mode.hasPrefix("notion-import-") {
                let page = waitFor("chora.sources.notion.page.page_fixture")
                page.tap()
                XCTAssertTrue(page.isSelected)
                tap("chora.sources.notion.import")
            }
            for identifier in identifiers { waitFor(identifier) }
            if mode == "local-pre-receipt" {
                XCTAssertFalse(app.buttons["chora.sources.localNotes.cancel"].exists)
            }
        }
    }

    func testChoraProfileCanonicalUnknownAndCancellingStates() throws {
        launchChoraProfileFixture(mode: "local-cancelling")
        app.swipeUp(); app.swipeUp()
        tap("chora.sources.localNotes")
        tap("chora.sources.localNotes.cancel")
        app.alerts["Cancel Import?"].buttons["Cancel Import"].tap()
        waitFor("chora.sources.localNotes.cancelling")
        XCTAssertFalse(app.buttons["chora.sources.localNotes.cancel"].exists)

        launchChoraProfileFixture(mode: "notion-connecting")
        app.swipeUp(); app.swipeUp()
        tap("chora.sources.notion")
        waitFor("chora.sources.notion.connecting")
        XCTAssertFalse(app.buttons["chora.sources.notion.connect"].exists)

        launchChoraProfileFixture(mode: "notion-unknown")
        app.swipeUp(); app.swipeUp()
        let notion = waitFor("chora.sources.notion")
        XCTAssertTrue((notion.value as? String)?.contains("Unavailable") == true)
        XCTAssertFalse((notion.value as? String)?.contains("future_connection") == true)
        notion.tap()
        waitFor("chora.sources.notion.retryStatus")
        XCTAssertFalse(app.buttons["chora.sources.notion.connect"].exists)

        launchChoraProfileFixture(mode: "notion-unknown-import")
        app.swipeUp(); app.swipeUp()
        tap("chora.sources.notion")
        let page = waitFor("chora.sources.notion.page.page_fixture")
        page.tap()
        tap("chora.sources.notion.import")
        XCTAssertEqual(waitFor("chora.sources.notion.import.unknown").label, "Unknown")
        XCTAssertEqual(waitFor("chora.sources.notion.sync.page_fixture").value as? String, "Unknown")
    }

    func testLocalNotesUnknownStatesRenderNormalizedLabels() throws {
        launchChoraProfileFixture(mode: "local-unknown")
        app.swipeUp(); app.swipeUp()
        let local = waitFor("chora.sources.localNotes")
        XCTAssertTrue((local.value as? String)?.contains("Unavailable") == true)
        XCTAssertFalse((local.value as? String)?.contains("Importing") == true)
        XCTAssertFalse((local.value as? String)?.contains("future_import_state") == true)
        local.tap()
        waitFor("chora.sources.localNotes.unknown")
        let file = waitFor("chora.sources.localNotes.file.source_fixture")
        XCTAssertEqual(file.value as? String, "Unknown")
        XCTAssertFalse(file.label.contains("future_item_state"))
        XCTAssertFalse(file.value as? String == "future_item_state")
    }

    func testDeviceAlertsOptInAndOptOutPreserveInboxAccess() {
        app.launchArguments.append("--ui-test-device-alerts")
        app.launch()
        let toggle = app.switches["settings.device-alerts"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 10))
        XCTAssertEqual(toggle.value as? String, "0")
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
        waitFor("alerts.fixture.registered")
        let capture = XCTAttachment(screenshot: app.screenshot())
        capture.name = "device-alerts-registered"
        capture.lifetime = .keepAlways
        add(capture)
        XCTAssertEqual(toggle.value as? String, "1")
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
        waitFor("alerts.fixture.removed")
        XCTAssertEqual(toggle.value as? String, "0")
        tap("alerts.fixture.open-inbox")
        waitFor("notification.row.ntf_follow")
    }

    func testDeviceAlertsDeniedKeepsInAppInboxAvailable() {
        app.launchArguments.append("--ui-test-device-alerts")
        app.launchEnvironment["CHORAI_DEVICE_ALERT_TEST"] = "denied"
        app.launch()
        let toggle = app.switches["settings.device-alerts"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 10))
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.93, dy: 0.5)).tap()
        waitFor("settings.device-alerts.system")
        XCTAssertFalse(app.staticTexts["alerts.fixture.registered"].exists)
        tap("alerts.fixture.open-inbox")
        waitFor("notification.row.ntf_follow")
    }

    func testDeviceAlertsSimulatorDeliveryAndTap() throws {
        try XCTSkipUnless(ProcessInfo.processInfo.environment["CHORAI_UI_TEST_SIMCTL_PUSH"] == "1",
                          "Requires a dedicated simulator and a companion simctl push")
        app.launchArguments.append("--ui-test-device-alerts")
        app.launchEnvironment["CHORAI_DEVICE_ALERT_TEST"] = "simctl"
        app.launch()
        let toggle = app.switches["settings.device-alerts"]
        XCTAssertTrue(toggle.waitForExistence(timeout: 10))
        toggle.coordinate(withNormalizedOffset: CGVector(dx: 0.865, dy: 0.5)).tap()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let grant = NSPredicate(format: "label IN %@", ["Allow", "允许", "允許"])
        let allow = springboard.buttons.matching(grant).firstMatch
        if allow.waitForExistence(timeout: 4) { allow.tap() }
        else if app.alerts.buttons.matching(grant).firstMatch.exists {
            app.alerts.buttons.matching(grant).firstMatch.tap()
        }
        captureVisual("device-alerts-local-permission")
        waitFor("alerts.fixture.registered")
        waitFor("alerts.fixture.received", timeout: 25)
        let notice = springboard.descendants(matching: .any)
            .matching(NSPredicate(format: "label CONTAINS %@", "Chorai simulator reminder")).firstMatch
        XCTAssertTrue(notice.waitForExistence(timeout: 4))
        notice.tap()
        waitFor("notification.row.ntf_follow")
        XCTAssertFalse(app.staticTexts["Ignored destination"].exists)
        captureVisual("device-alerts-inbox")
    }

    func testUnreadFilterFindsOlderPagesAndOpensTheConfirmedRow() {
        app.launchArguments.append("--ui-test-notification-inbox")
        app.launchEnvironment["CHORAI_NOTIFICATION_FIXTURE_MODE"] = "older-unread"
        app.launch()
        waitFor("notification.row.seen_0")
        app.buttons["Notification filters"].tap()
        tap("notification.filter.unread")
        XCTAssertFalse(app.buttons["notification.row.seen_0"].exists)
        tap("notification.row.ntf_follow")
        XCTAssertEqual(waitFor("notification.fixture.actor-destination").label, "act_source")
        app.navigationBars.buttons.firstMatch.tap()
        waitFor("notification.row.ntf_system")
        XCTAssertFalse(app.buttons["notification.row.ntf_follow"].exists)
    }

    func testCollapsedUnreadFilterExplainsEmptyResultsAndRestoresReadHistory() {
        app.launchArguments.append("--ui-test-notification-inbox")
        app.launchEnvironment["CHORAI_NOTIFICATION_FIXTURE_MODE"] = "loaded"
        app.launch()
        waitFor("notification.row.ntf_follow")
        let toggle = app.buttons["Notification filters"]
        toggle.tap()
        tap("notification.filter.unread")
        app.buttons["Read All"].tap()
        waitFor("notification.list.empty")
        toggle.tap()
        XCTAssertEqual(toggle.value as? String, "Unread, collapsed")
        XCTAssertEqual(waitFor("notification.list.empty").label, "No unread notifications")
        captureVisual("unread-collapsed")
        tapButton("notification.show-all")
        waitFor("notification.row.ntf_system")
        XCTAssertEqual(waitForButton("notification.row.ntf_follow").value as? String, "Read")
        XCTAssertEqual(toggle.value as? String, "All, collapsed")
        XCTAssertFalse(app.buttons["notification.show-all"].exists)
        captureVisual("read-history")
    }

    func testNotificationInboxUIContract() throws {
        app.launchArguments.append("--ui-test-notification-inbox")
        app.launchEnvironment["CHORAI_NOTIFICATION_FIXTURE_MODE"] = "loaded"
        app.launch()

        waitFor("screen.notification-inbox")
        // A real notification row establishes loading completion. The old
        // transparent 1pt overlay is not exposed by the native List's AX tree.
        waitFor("notification.row.ntf_follow")
        waitFor("notification.row.ntf_like")
        waitFor("notification.row.ntf_system")
        XCTAssertEqual(waitForButton("notification.row.ntf_follow").value as? String, "Unread")

        app.buttons["Notification filters"].tap()
        tap("notification.filter.unread")
        XCTAssertTrue(app.descendants(matching: .any)["notification.row.ntf_follow"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["notification.row.ntf_like"].exists)

        tap("notification.filter.activity")
        XCTAssertTrue(app.descendants(matching: .any)["notification.row.ntf_follow"].exists)
        XCTAssertTrue(app.descendants(matching: .any)["notification.row.ntf_like"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["notification.row.ntf_system"].exists)

        app.coordinate(withNormalizedOffset: CGVector(dx: 0.62, dy: 0.16))
            .press(
                forDuration: 0.1,
                thenDragTo: app.coordinate(
                    withNormalizedOffset: CGVector(dx: 0.22, dy: 0.16)
                )
            )
        tap("notification.filter.system")
        waitFor("notification.row.ntf_system")
        XCTAssertFalse(app.descendants(matching: .any)["notification.row.ntf_follow"].exists)

        app.terminate()
        app.launch()
        waitFor("notification.row.ntf_follow")
        app.buttons["Notification filters"].tap()
        app.buttons["Read All"].tap()
        let readState = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value == %@", "Read"),
            object: app.buttons["notification.row.ntf_follow"]
        )
        XCTAssertEqual(XCTWaiter.wait(for: [readState], timeout: 5), .completed)

        tap("notification.row.ntf_follow")
        XCTAssertEqual(
            waitFor("notification.fixture.actor-destination").label,
            "act_source"
        )
        app.navigationBars.buttons.firstMatch.tap()

        tap("notification.row.ntf_like")
        XCTAssertEqual(
            waitFor("notification.fixture.asset-destination").label,
            "ast_card"
        )

        app.terminate()
        app.launchEnvironment["CHORAI_NOTIFICATION_FIXTURE_MODE"] = "empty"
        app.launch()
        XCTAssertTrue(app.staticTexts["No notifications"].waitForExistence(timeout: 10))

        app.terminate()
        app.launchEnvironment["CHORAI_NOTIFICATION_FIXTURE_MODE"] = "mark-read-failure"
        app.launch()
        waitFor("notification.row.ntf_follow")
        app.buttons["Notification filters"].tap()
        app.buttons["Read All"].tap()
        XCTAssertTrue(
            app.staticTexts["Couldn’t update notification. Try again."]
                .waitForExistence(timeout: 10)
        )
        XCTAssertFalse(app.alerts.firstMatch.exists)
    }

    func testMainTabsRenderAgainstSeededGoSession() throws {
        launchAuthenticatedApp()

        let flowTab = waitFor("tab.flow")
        let libraryTab = waitFor("tab.library")
        let chatTab = waitFor("tab.chat")

        XCTAssertEqual(flowTab.label, "Curator")
        XCTAssertEqual(libraryTab.label, "Library")
        XCTAssertEqual(chatTab.label, "Chat")
        assertEqualTabBarHitRegions([flowTab, libraryTab, chatTab])
        XCTAssertTrue(flowTab.isSelected)
        XCTAssertFalse(libraryTab.isSelected)
        XCTAssertFalse(chatTab.isSelected)
        captureVisual("tab-bar-explore-selected")

        tap("tab.library")
        waitFor("screen.home.content", timeout: 20)
        XCTAssertFalse(flowTab.isSelected)
        XCTAssertTrue(libraryTab.isSelected)
        XCTAssertFalse(chatTab.isSelected)
        captureVisual("tab-bar-home-selected")

        tap("tab.chat")
        waitFor("screen.chat.content", timeout: 20)
        XCTAssertFalse(flowTab.isSelected)
        XCTAssertFalse(libraryTab.isSelected)
        XCTAssertTrue(chatTab.isSelected)
        captureVisual("tab-bar-chat-selected")

        tap("tab.flow")
        waitFor("screen.flow.content", timeout: 20)
        XCTAssertTrue(flowTab.isSelected)
        XCTAssertFalse(libraryTab.isSelected)
        XCTAssertFalse(chatTab.isSelected)
    }

    func testExploreSearchSubmitsAgainstGoSearchRoute() throws {
        launchAuthenticatedApp()

        waitFor("tab.flow")
        waitFor("screen.flow.content", timeout: 20)

        tap("explore.search")
        waitFor("explore.search.invoked", timeout: 10)
        waitFor("explore.search.completed", timeout: 30)
    }

    func testExploreTypedSearchResultTapOpensGoDetailRoute() throws {
        let session = try requireSmokeSession()
        seedAppSession(session)

        let searchToken = "typed-search-\(Int(Date().timeIntervalSince1970))"
        let cardId = try createPublicSmokeCard(token: session.token, searchToken: searchToken)
        defer {
            deleteSmokeCard(id: cardId, token: session.token)
        }

        launchAuthenticatedApp()

        waitFor("tab.flow")
        waitFor("screen.flow.content", timeout: 20)
        openExploreSearchMode()

        let input = waitFor("explore.search.input")
        input.tap()
        input.typeText(searchToken)
        input.typeText("\n")

        waitFor("explore.search.results", timeout: 30)
        let resultCardId = waitFor("explore.search.result.card-id", timeout: 10)
            .label
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(resultCardId, cardId)

        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.52)).tap()

        waitFor("screen.detail.loaded", timeout: 30)
        let detailCardId = waitFor("screen.detail.card-id", timeout: 10)
            .label
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(detailCardId, cardId)
    }

    func testExploreSearchResultFavoriteLikeMutateGoState() throws {
        let session = try requireSmokeSession()
        seedAppSession(session)

        let searchToken = "favorite-like-\(Int(Date().timeIntervalSince1970))"
        let cardId = try createPublicSmokeCard(token: session.token, searchToken: searchToken)
        defer {
            clearFavoriteLikeState(id: cardId, token: session.token)
            deleteSmokeCard(id: cardId, token: session.token)
        }

        XCTAssertFalse(try fetchAssetStatus(kind: "favorites", id: cardId, token: session.token))
        XCTAssertFalse(try fetchAssetStatus(kind: "likes", id: cardId, token: session.token))

        launchAuthenticatedApp()
        showExploreSearchResult(searchToken: searchToken, expectedCardId: cardId)

        tap("card.favorite.\(cardId)")
        waitForAssetStatus(kind: "favorites", id: cardId, token: session.token, expected: true)

        tap("card.like.\(cardId)")
        waitForAssetStatus(kind: "likes", id: cardId, token: session.token, expected: true)
    }

    func testChatConversationSendMessageAppearsInGoList() throws {
        let session = try requireSmokeSession()
        seedAppSession(session)

        let targetActorId = ProcessInfo.processInfo.environment["CHORAI_UI_TEST_CHAT_TARGET"] ?? "act_ag_sci"
        let conversationId = try createSmokeConversation(targetActorId: targetActorId, token: session.token)
        let messageText = "iOS UI chat \(Int(Date().timeIntervalSince1970))"

        launchAuthenticatedApp()

        tap("tab.chat")
        waitFor("screen.chat.content", timeout: 20)
        tap("chat.conversation.\(conversationId)")

        waitFor("chat.detail.loaded", timeout: 30)
        let visibleConversationId = waitFor("chat.detail.conversation-id", timeout: 10)
            .label
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(visibleConversationId, conversationId)

        let input = waitFor("chat.message.input", timeout: 10)
        input.tap()
        input.typeText(messageText)
        tap("chat.message.send")

        waitForStaticText(messageText, timeout: 30)
        waitForChatMessage(conversationId: conversationId, content: messageText, token: session.token)
    }

    func testDetailMergeMenuCreatesArtifactAndCancelsGoJob() throws {
        let session = try requireSmokeSession()
        seedAppSession(session)

        let uniqueSuffix = Int(Date().timeIntervalSince1970)
        let sourceToken = "merge-source-\(uniqueSuffix)"
        let targetToken = "merge-target-\(uniqueSuffix)"
        let sourceCardId = try createPublicSmokeCard(token: session.token, searchToken: sourceToken)
        try updateSmokeCardToMultiBlock(
            id: sourceCardId,
            token: session.token,
            searchToken: sourceToken
        )
        let targetCardId = try createPublicSmokeCard(token: session.token, searchToken: targetToken)
        defer {
            deleteSmokeCard(id: sourceCardId, token: session.token)
            deleteSmokeCard(id: targetCardId, token: session.token)
        }

        app.launchArguments.append("--ui-test-open-recommended-detail")
        app.launchEnvironment["CHORAI_UI_TEST_DETAIL_CARD_ID"] = sourceCardId
        app.launchEnvironment[
            "CHORAI_UI_TEST_MERGE_SESSION_SCOPE"
        ] = sparkSessionScope
        launchAuthenticatedApp()

        waitFor("screen.detail.loaded", timeout: 30)
        let visibleSourceId = waitFor("screen.detail.card-id", timeout: 10)
            .label
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(visibleSourceId, sourceCardId)

        tap("detail.menu.open")
        tap("popup-menu.item.merge")

        waitFor("screen.merge.loaded", timeout: 30)
        let mergeSourceId = waitFor("merge.source.card-id", timeout: 20)
            .label
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(mergeSourceId, sourceCardId)

        waitForMergeCardsLoaded()
        let searchInput = waitFor("merge.search.input", timeout: 20)
        searchInput.tap()
        searchInput.typeText(targetToken)

        let targetCard = waitFor("merge.card.\(targetCardId)", timeout: 30)
        dismissKeyboard()
        if (targetCard.value as? String) != "selected" {
            targetCard.coordinate(
                withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)
            ).tap()
        }
        waitForAccessibilityValue(
            "merge.card.\(targetCardId)",
            expected: "selected"
        )
        captureMergeVisual("selection")

        tap("merge.action")
        let rail = waitForExactlyOneMergeTaskRail(timeout: 30)
        XCTAssertEqual(rail.value as? String, "1, working")
        waitForMissing("screen.merge.loaded", timeout: 5)
        captureMergeVisual("processing")
        rail.tap()
        waitForButton("merge.back").tap()
        waitForExactlyOneMergeTaskRail().tap()

        waitForMergeArtifactReady(timeout: 360, maxRetries: 0)

        let jobID = mergeAnchorValue("merge.job.id")
        XCTAssertFalse(jobID.isEmpty)
        XCTAssertEqual(mergeAnchorValue("merge.job.status"), "ARTIFACT_READY")
        XCTAssertEqual(
            try fetchSmokeMergeJob(jobID: jobID, token: session.token).status,
            "ARTIFACT_READY"
        )

        XCTAssertFalse(
            app.descendants(matching: .any)["merge.artifact.title"]
                .waitForExistence(timeout: 1),
            "Merge vNext artifacts are titleless"
        )
        let body = waitFor("merge.artifact.body")
        XCTAssertNotEqual(body.elementType, .textField)
        XCTAssertNotEqual(body.elementType, .textView)
        RunLoop.current.run(until: Date().addingTimeInterval(0.35))
        captureMergeVisual("artifact-ready")

        tap("merge.discard")
        tapFirstHittableButton(label: "Discard")
        waitForMissing("merge.task-rail", timeout: 30)
        captureMergeVisual("discarded-detail")
        XCTAssertEqual(
            try fetchSmokeMergeJob(jobID: jobID, token: session.token).status,
            "CANCELLED"
        )
    }

    func testTask12LiveSiblingDiscardRemovesOnlyTargetJob() throws {
        let sourceCardIDs = ProcessInfo.processInfo.environment[
            "CHORAI_UI_TEST_TASK12_SIBLING_SOURCE_IDS"
        ]?.split(separator: ",").map(String.init) ?? []
        guard sourceCardIDs.count == 3 else {
            throw XCTSkip("Task 12 live sibling source IDs are not configured")
        }

        let session = try requireSmokeSession()
        seedAppSession(session)
        let sourceCardID = sourceCardIDs[0]
        let targetCardIDs = Array(sourceCardIDs.dropFirst())
        let configuredExistingJobID = ProcessInfo.processInfo.environment[
            "CHORAI_UI_TEST_TASK12_SIBLING_EXISTING_JOB_ID"
        ].flatMap { $0.isEmpty ? nil : $0 }
        let configuredExistingSessionScope = ProcessInfo.processInfo.environment[
            "CHORAI_UI_TEST_TASK12_SIBLING_EXISTING_SESSION_SCOPE"
        ].flatMap { $0.isEmpty ? nil : $0 }

        func startMerge() {
            waitFor("screen.detail.loaded", timeout: 30)
            tap("detail.menu.open")
            tap("popup-menu.item.merge")
            waitFor("screen.merge.loaded", timeout: 30)
            waitForMergeCardsLoaded()
            for cardID in targetCardIDs {
                let target = waitFor("merge.card.\(cardID)", timeout: 30)
                if (target.value as? String) != "selected" {
                    target.coordinate(
                        withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)
                    ).tap()
                }
                waitForAccessibilityValue(
                    "merge.card.\(cardID)",
                    expected: "selected"
                )
            }
            tap("merge.action")
            waitForMissing("screen.merge.loaded", timeout: 10)
        }

        app.launchArguments.append("--ui-test-open-recommended-detail")
        app.launchEnvironment["CHORAI_UI_TEST_DETAIL_CARD_ID"] = sourceCardID
        app.launchEnvironment[
            "CHORAI_UI_TEST_MERGE_SESSION_SCOPE"
        ] = configuredExistingSessionScope ?? sparkSessionScope
        launchAuthenticatedApp()

        if configuredExistingJobID == nil {
            startMerge()
        }
        let firstRail = waitForExactlyOneMergeTaskRail(timeout: 30)
        XCTAssertTrue(
            (firstRail.value as? String)?.hasPrefix("1,") == true,
            "The initial rail must expose exactly one task"
        )
        firstRail.tap()
        waitFor("merge.job.id", timeout: 30)
        let firstJobID = mergeAnchorValue("merge.job.id")
        XCTAssertFalse(firstJobID.isEmpty)
        if let configuredExistingJobID {
            XCTAssertEqual(firstJobID, configuredExistingJobID)
        }
        let readyBack = app.buttons["merge.artifact.back"]
        if readyBack.waitForExistence(timeout: 2) {
            readyBack.tap()
        } else {
            waitForButton("merge.back").tap()
        }
        _ = waitForExactlyOneMergeTaskRail(timeout: 10)

        startMerge()
        let twoTaskRail = waitForExactlyOneMergeTaskRail(timeout: 30)
        let twoTasks = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value BEGINSWITH %@", "2,"),
            object: twoTaskRail
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [twoTasks], timeout: 30),
            .completed,
            "Both accepted sibling jobs must appear in the sole global rail"
        )

        twoTaskRail.tap()
        waitForButton("merge.task.1").tap()
        waitFor("merge.job.id", timeout: 30)
        let discardedJobID = mergeAnchorValue("merge.job.id")
        XCTAssertFalse(discardedJobID.isEmpty)
        waitForMergeArtifactReady(timeout: 180, maxRetries: 0)

        waitForButton("merge.artifact.discard").tap()
        let discardDialog = app.sheets["Discard Merge?"]
        XCTAssertTrue(discardDialog.waitForExistence(timeout: 3))
        let confirmDiscard = discardDialog.buttons["Discard"]
        XCTAssertTrue(confirmDiscard.waitForExistence(timeout: 3))
        confirmDiscard.tap()

        let remainingRail = waitForExactlyOneMergeTaskRail(timeout: 30)
        let oneTask = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "value BEGINSWITH %@", "1,"),
            object: remainingRail
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [oneTask], timeout: 30),
            .completed,
            "Discard must remove only its target from the global rail"
        )
        XCTAssertEqual(
            try fetchSmokeMergeJob(
                jobID: discardedJobID,
                token: session.token
            ).status,
            "CANCELLED"
        )

        remainingRail.tap()
        waitFor("merge.job.id", timeout: 30)
        let siblingJobID = mergeAnchorValue("merge.job.id")
        XCTAssertFalse(siblingJobID.isEmpty)
        XCTAssertNotEqual(siblingJobID, discardedJobID)
        XCTAssertTrue(
            firstJobID == discardedJobID || firstJobID == siblingJobID,
            "The original accepted job must remain one of the two siblings"
        )
        waitForMergeArtifactReady(timeout: 180, maxRetries: 0)
        XCTAssertEqual(
            try fetchSmokeMergeJob(
                jobID: siblingJobID,
                token: session.token
            ).status,
            "ARTIFACT_READY"
        )
        XCTAssertEqual(
            try fetchSmokeMergeJob(
                jobID: discardedJobID,
                token: session.token
            ).status,
            "CANCELLED",
            "The sibling reaching Preview must not revive the discarded job"
        )

        let evidence = XCTAttachment(
            string: "discarded=\(discardedJobID) sibling=\(siblingJobID)"
        )
        evidence.name = "task12-live-sibling-discard-isolation"
        evidence.lifetime = .keepAlways
        add(evidence)
    }

    private struct MergeJourneyFixture: Decodable {
        let url: String
        let token: String
        let actor_id: String
        let sources: [String]
        let four: [String]
        let reuse_id: String
    }

    private func imageMergeFixture() throws -> MergeJourneyFixture {
        guard let path = ProcessInfo.processInfo.environment["CHORAI_UI_TEST_MERGE_IMAGES"] else {
            throw XCTSkip("Requires synthetic image sources and an isolated API")
        }
        let fixture = try JSONDecoder().decode(MergeJourneyFixture.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        guard let url = APIEnvironment.normalizedBaseURL(from: fixture.url), url.host == "127.0.0.1",
              url.port != nil, fixture.url == UITestAPIConfiguration.baseURL,
              fixture.sources.count == 2, fixture.four.count == 4 else { throw URLError(.unsupportedURL) }
        return fixture
    }

    private func verifyMergeAccountSwitch(fixture: MergeJourneyFixture, job: String, card: String) throws {
        guard let path = ProcessInfo.processInfo.environment["CHORAI_UI_TEST_MERGE_OTHER"] else { return }
        struct Other: Decodable { let url: String; let actor_id: String; let token: String }
        let other = try JSONDecoder().decode(Other.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        guard other.url == fixture.url, other.actor_id != fixture.actor_id else { throw URLError(.unsupportedURL) }
        app.launchEnvironment["CHORAI_UI_TEST_AUTH_TOKEN"] = other.token
        app.launchEnvironment["CHORAI_UI_TEST_ACTOR_ID"] = other.actor_id
        app.launch()
        openOrdinaryLibrary()
        XCTAssertFalse(app.buttons["merge.task-rail"].waitForExistence(timeout: 2))
        XCTAssertFalse(app.descendants(matching: .any)["merge.committed-card-id"].exists)
        let peerCards = try fetchSmokeCards(search: "", token: other.token)
        XCTAssertTrue(Set(peerCards.map(\.id)).isDisjoint(with: Set(fixture.sources + fixture.four + [card])))
        let visible = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "card.home.local-note:"))
        XCTAssertLessThanOrEqual(visible.count, peerCards.count)
        for row in visible.allElementsBoundByIndex {
            let texts = row.staticTexts.allElementsBoundByIndex.map(\.label)
            XCTAssertTrue(peerCards.contains { card in
                texts.contains { !$0.isEmpty && card.content.contains($0) }
            })
        }
        for endpoint in ["/api/cards/" + card, "/api/merge/jobs/" + job + "/artifact"] {
            var request = URLRequest(url: try XCTUnwrap(URL(string: other.url + endpoint)))
            request.setValue("Bearer " + other.token, forHTTPHeaderField: "Authorization")
            do { _ = try sendRawRequest(request); XCTFail("Synthetic peer read a private resource") }
            catch { XCTAssertTrue([403, 404].contains((error as NSError).code)) }
        }
        captureMergeVisual("account-isolation")
        app.terminate()
        app.launchEnvironment["CHORAI_UI_TEST_AUTH_TOKEN"] = fixture.token
        app.launchEnvironment["CHORAI_UI_TEST_ACTOR_ID"] = fixture.actor_id
    }

    private func startJourneyMerge(_ fixture: MergeJourneyFixture, through proxy: OrdinaryGoProxy, sources: [String],
                                 subject: String? = nil, disconnect: Bool = false, textOnly: Bool = false,
                                 loseCreateReceipt: Bool = false) throws -> String {
        app.launchArguments.append("--ui-test-open-recommended-detail")
        app.launchEnvironment = [APIEnvironment.overrideEnvironmentKey: proxy.origin,
            "CHORAI_UI_TEST": "1", "CHORAI_UI_TEST_AUTH_TOKEN": fixture.token,
            "CHORAI_UI_TEST_ACTOR_ID": fixture.actor_id, "CHORAI_UI_TEST_DETAIL_CARD_ID": sources[0],
            "CHORAI_UI_TEST_MERGE_SESSION_SCOPE": sparkSessionScope]
        app.launch()
        waitFor("screen.detail.loaded", timeout: 30)
        let menu = app.navigationBars["Note"].buttons.matching(identifier: "detail.menu.open").firstMatch
        XCTAssertTrue(menu.waitForExistence(timeout: 15))
        menu.tap()
        tap("popup-menu.item.merge")
        waitForMergeCardsLoaded()
        let list = app.scrollViews.firstMatch
        for id in sources.dropFirst() {
            let card = app.buttons["merge.card." + id]
            // XCUI can consider the row hittable behind the bottom action bar.
            let viewport = app.frame.inset(by: UIEdgeInsets(top: 130, left: 30, bottom: textOnly ? 146 : 250, right: 30))
            var visible = CGRect.zero
            for attempt in 0..<16 {
                if card.exists {
                    visible = card.frame.intersection(viewport)
                    if visible.height > 60 { break }
                }
                if (card.exists && card.frame.maxY < 190) || (!card.exists && attempt >= 9) {
                    list.swipeDown()
                } else { list.swipeUp() }
            }
            XCTAssertGreaterThan(visible.height, 60)
            app.coordinate(withNormalizedOffset: .zero)
                .withOffset(CGVector(dx: visible.midX, dy: visible.midY)).tap()
            captureMergeVisual("selected-\(id)")
            waitForAccessibilityValue("merge.card." + id, expected: "selected", timeout: 4)
        }
        var order = sources
        if let subject {
            let action = waitForButton("merge.subject." + subject)
            if subject != sources.first { action.tap() }
            order = [subject] + sources.filter { $0 != subject }
            XCTAssertTrue(action.label.hasPrefix("1 · Subject"))
            for (index, id) in order.enumerated() {
                XCTAssertTrue(waitForButton("merge.subject." + id).label.hasPrefix("\(index + 1) ·"))
            }
            captureMergeVisual("source-order-\(subject)")
        }
        if disconnect { proxy.interruptReadyMerge() }
        if loseCreateReceipt { proxy.dropNextMergeReceipt() }
        tap("merge.action")
        if loseCreateReceipt {
            // Adoption into the task rail waits for an acknowledged job identity.
            waitForEnabled(waitForButton("merge.retry", timeout: 30)).tap()
        }
        _ = waitForExactlyOneMergeTaskRail(timeout: 30)
        XCTAssertEqual(proxy.mergeSourceIDs, order)
        XCTAssertEqual(proxy.mutations.filter { $0.path == "/api/merge/jobs" }.count, loseCreateReceipt ? 2 : 1)
        if disconnect {
            let deadline = Date().addingTimeInterval(60)
            while proxy.interruptedMergeID == nil, Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.25))
            }
            XCTAssertNotNil(proxy.interruptedMergeID)
            app.terminate()
            proxy.setOffline(false)
            app.launchArguments.removeAll { $0 == "--ui-test-open-recommended-detail" }
            try verifyMergeAccountSwitch(fixture: fixture, job: try XCTUnwrap(proxy.interruptedMergeID), card: sources[0])
            app.launch()
            openOrdinaryLibrary()
        }
        waitForExactlyOneMergeTaskRail(timeout: 30).tap()
        waitForMergeArtifactReady(timeout: 70, maxRetries: 0)
        let jobID = mergeAnchorValue("merge.job.id")
        if disconnect {
            XCTAssertEqual(jobID, proxy.interruptedMergeID)
            XCTAssertTrue(waitFor("merge.image.recovered").exists)
        }
        if textOnly { return jobID }
        let path = "/api/merge/jobs/" + jobID + "/artifact/media/"
        let deadline = Date().addingTimeInterval(25)
        while !proxy.mediaReads.contains(where: { $0.path.hasPrefix(path + "med_mgv1_") && $0.authorized && $0.status == 200 }),
              Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.25)) }
        XCTAssertTrue(proxy.mediaReads.contains { $0.path.hasPrefix(path + "med_mgv1_") && $0.authorized && $0.status == 200 })
        XCTAssertTrue(waitForEnabled(waitForButton("merge.artifact.accept")).isEnabled)
        captureMergeVisual("opened-\(jobID)")
        return jobID
    }

    private func commitImageMerge(_ fixture: MergeJourneyFixture, through proxy: OrdinaryGoProxy,
                                  jobID: String, marker: String? = nil) throws {
        let artifact = try fetchSmokeMergeArtifact(jobID: jobID, token: fixture.token)
        let images = artifact.document.blocks.compactMap { $0.props?.mediaRef }
        let main = try XCTUnwrap(images.first)
        XCTAssertTrue(main.hasPrefix("med_mgv1_"))
        let path = "/api/merge/jobs/" + jobID
        let preview = try XCTUnwrap(proxy.mediaReads.last(where: { $0.path == path + "/artifact/media/" + main && $0.status == 200 })?.digest)
        waitForEnabled(waitForButton("merge.artifact.accept")).tap()
        let deadline = Date().addingTimeInterval(60)
        while proxy.committedMergeID == nil,
              !proxy.mutations.contains(where: { $0.path == path + "/commit" && ($0.status ?? 0) >= 400 }),
              Date() < deadline {
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        }
        let asset = try XCTUnwrap(proxy.committedMergeID, "Commit status \((proxy.mutations.last { $0.path == path + "/commit" })?.status ?? 0)")
        print("Image Merge committed job=\(jobID) asset=\(asset)")
        _ = waitFor("merge.committed-card-id", timeout: 45)
        XCTAssertTrue(waitFor("screen.home.content", timeout: 20).exists)
        XCTAssertEqual(mergeAnchorValue("merge.committed-card-id"), asset)
        XCTAssertEqual(try fetchSmokeMergeJob(jobID: jobID, token: fixture.token).status, "COMMITTED")
        let card = try fetchSmokeCard(id: asset, token: fixture.token, sync: true)
        let raw = try XCTUnwrap(card.contentJSON)
        let body = try JSONDecoder().decode(SmokeBlockNoteDocument.self, from: Data(raw.utf8))
        XCTAssertEqual(body.blocks.compactMap { $0.props?.mediaRef }, images)
        XCTAssertEqual(card.tags, artifact.presentation.tags)
        if let marker { XCTAssertTrue(raw.contains(marker)) }
        let media = try XCTUnwrap(URL(string: fixture.url + APIEnvironment.mediaContentPath(main) + "?asset_id=" + asset))
        var request = URLRequest(url: media)
        request.setValue("Bearer " + fixture.token, forHTTPHeaderField: "Authorization")
        let digest = Data(SHA256.hash(data: try sendRawRequest(request)))
        XCTAssertEqual(digest, preview)
        XCTAssertEqual(proxy.mutations.filter { $0.path == "/api/merge/jobs" }.count, 1)
        XCTAssertEqual(proxy.mutations.filter { $0.path == path + "/commit" && (200..<300).contains($0.status ?? 0) }.count, 1)
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        let receipt = "job=\(jobID) asset=\(asset) v=\(artifact.latestRevision) image=\(hex) inlineOriginals=\(images.count - 1)"
        print("Image Merge receipt \(receipt)")
        let attachment = XCTAttachment(string: receipt)
        attachment.name = "Image Merge receipt"
        attachment.lifetime = .keepAlways
        add(attachment)
        captureMergeVisual("library-\(asset)")
        if ProcessInfo.processInfo.environment["CHORAI_UI_TEST_MERGE_OTHER"] != nil {
            app.terminate()
            try verifyMergeAccountSwitch(fixture: fixture, job: jobID, card: asset)
        }
    }


    private func communityFixture() throws -> MergeJourneyFixture {
        guard let path = ProcessInfo.processInfo.environment["CHORAI_UI_TEST_COMMUNITY_MERGE"] else {
            throw XCTSkip("Requires the isolated community Merge fixture")
        }
        let fixture = try JSONDecoder().decode(MergeJourneyFixture.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        guard let url = APIEnvironment.normalizedBaseURL(from: fixture.url),
              url.host == "127.0.0.1", url.port != nil, fixture.url == UITestAPIConfiguration.baseURL,
              fixture.sources.count == 2, Set(fixture.sources).count == 2 else { throw URLError(.unsupportedURL) }
        return fixture
    }

    func testCommunityMergeCanReturnToUncollectedNoteWithoutWriting() throws {
        let fixture = try communityFixture()
        let source = fixture.sources[0]
        let proxy = try OrdinaryGoProxy()
        _ = try proxy.start()
        defer { app.terminate(); proxy.stop() }
        app.launchArguments.append("--ui-test-open-recommended-detail")
        app.launchEnvironment = [APIEnvironment.overrideEnvironmentKey: proxy.origin, "CHORAI_UI_TEST": "1",
            "CHORAI_UI_TEST_AUTH_TOKEN": fixture.token, "CHORAI_UI_TEST_ACTOR_ID": fixture.actor_id,
            "CHORAI_UI_TEST_DETAIL_CARD_ID": source, "CHORAI_UI_TEST_MERGE_SESSION_SCOPE": sparkSessionScope]
        app.launch()
        waitFor("screen.detail.loaded", timeout: 30)
        waitForAccessibilityValue("detail.favorite." + source, expected: "false")
        waitForAccessibilityValue("detail.like." + source, expected: "false")
        app.navigationBars["Note"].buttons.matching(identifier: "detail.menu.open").firstMatch.tap()
        tap("popup-menu.item.merge")
        waitForMergeCardsLoaded()
        let action = waitForButton("merge.action")
        XCTAssertEqual(action.label, "Merge 1 card")
        XCTAssertFalse(action.isEnabled)
        tap("merge.back")
        XCTAssertEqual(waitFor("screen.detail.loaded-card-id").label, source)
        waitForAccessibilityValue("detail.favorite." + source, expected: "false")
        waitForAccessibilityValue("detail.like." + source, expected: "false")
        XCTAssertFalse(proxy.mutations.contains { $0.path.contains("/merge/") || $0.path.hasSuffix("/favorites") ||
            $0.path.hasSuffix("/likes") || $0.path.hasSuffix("/links") })
    }

    func testCommunityMergeFromUncollectedNote() throws {
        let fixture = try communityFixture()
        let proxy = try OrdinaryGoProxy()
        _ = try proxy.start()
        defer { app.terminate(); proxy.stop() }
        let job = try startJourneyMerge(fixture, through: proxy, sources: fixture.sources, textOnly: true)
        XCTAssertEqual(proxy.mergeSourceIDs, fixture.sources)
        waitForEnabled(waitForButton("merge.artifact.accept")).tap()
        _ = waitFor("merge.committed-card-id", timeout: 60)
        let asset = try XCTUnwrap(proxy.committedMergeID)
        XCTAssertEqual(mergeAnchorValue("merge.committed-card-id"), asset)
        XCTAssertEqual(try fetchSmokeMergeJob(jobID: job, token: fixture.token).status, "COMMITTED")
        XCTAssertEqual(proxy.mutations.filter { $0.path == "/api/merge/jobs/" + job + "/commit" }.count, 1)
        XCTAssertFalse(proxy.mutations.contains { $0.path.hasSuffix("/favorites") || $0.path.hasSuffix("/likes") || $0.path.hasSuffix("/links") })
        print("Community Merge job=\(job) asset=\(asset)")
        captureMergeVisual("community-saved")
    }

    func testCommunityMergeReusesLostCreateAndCommitAcrossAccountSwitch() throws {
        let fixture = try communityFixture()
        guard ProcessInfo.processInfo.environment["CHORAI_UI_TEST_MERGE_OTHER"] != nil else {
            throw XCTSkip("Requires a second isolated account")
        }
        let proxy = try OrdinaryGoProxy()
        _ = try proxy.start()
        defer { app.terminate(); proxy.stop() }
        let job = try startJourneyMerge(fixture, through: proxy, sources: fixture.sources,
                                        textOnly: true, loseCreateReceipt: true)
        let path = "/api/merge/jobs"
        let creates = proxy.mutations.filter { $0.path == path }
        XCTAssertEqual(creates.map(\.receipt), [job, job])
        XCTAssertEqual(Set(creates.map(\.digest)).count, 1)
        XCTAssertEqual(proxy.mergeSourceIDs, fixture.sources)

        // The community source is public. The companion and the draft belong to this account only.
        app.terminate()
        app.launchArguments.removeAll { $0 == "--ui-test-open-recommended-detail" }
        try verifyMergeAccountSwitch(fixture: fixture, job: job, card: fixture.sources[1])
        app.launch()
        openOrdinaryLibrary()
        waitForExactlyOneMergeTaskRail(timeout: 30).tap()
        waitForMergeArtifactReady(timeout: 40, maxRetries: 0)
        XCTAssertEqual(mergeAnchorValue("merge.job.id"), job)
        proxy.dropNextMergeReceipt(jobID: job)
        waitForEnabled(waitForButton("merge.artifact.accept")).tap()
        let deadline = Date().addingTimeInterval(45)
        while proxy.committedMergeID == nil, Date() < deadline { RunLoop.current.run(until: Date().addingTimeInterval(0.2)) }
        let saved = try XCTUnwrap(proxy.committedMergeID)
        waitForEnabled(waitForButton("merge.artifact.accept")).tap()
        _ = waitFor("merge.committed-card-id", timeout: 60)
        XCTAssertEqual(mergeAnchorValue("merge.committed-card-id"), saved)
        let commits = proxy.mutations.filter { $0.path == path + "/" + job + "/commit" }
        XCTAssertEqual(commits.map(\.receipt), [job, job])
        XCTAssertEqual(commits.map(\.status), [201, 200])
        XCTAssertEqual(Set(commits.map(\.digest)).count, 1)
        XCTAssertFalse(proxy.mutations.contains { $0.path.hasSuffix("/favorites") || $0.path.hasSuffix("/likes") || $0.path.hasSuffix("/links") })
        print("Community recovery \(job) asset=\(saved)")
    }

    func testCommunityMergeLibraryOpensSource() throws {
        let fixture = try communityFixture()
        guard let asset = ProcessInfo.processInfo.environment["CHORAI_UI_TEST_WEB_MERGE_ID"],
              let source = ProcessInfo.processInfo.environment["CHORAI_UI_TEST_MERGE_ORIGIN"] else {
            throw XCTSkip("Requires the saved Web asset and permitted source")
        }
        let proxy = try OrdinaryGoProxy()
        _ = try proxy.start()
        defer { app.terminate(); proxy.stop() }
        let card = try fetchSmokeCard(id: asset, token: fixture.token, sync: true)
        let raw = try XCTUnwrap(card.contentJSON)
        let body = try JSONDecoder().decode(SmokeBlockNoteDocument.self, from: Data(raw.utf8))
        let text = try XCTUnwrap(body.blocks.first(where: { $0.type == "paragraph" })?.content?.first?.text)
        app.launchEnvironment = [APIEnvironment.overrideEnvironmentKey: proxy.origin, "CHORAI_UI_TEST": "1",
            "CHORAI_UI_TEST_AUTH_TOKEN": fixture.token, "CHORAI_UI_TEST_ACTOR_ID": fixture.actor_id,
            "CHORAI_UI_TEST_MERGE_SESSION_SCOPE": sparkSessionScope]
        app.launch()
        openOrdinaryLibrary()
        let preview = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", String(text.prefix(36)))).firstMatch
        XCTAssertTrue(preview.waitForExistence(timeout: 40))
        preview.tap()
        for line in text.components(separatedBy: .newlines) where !line.isEmpty {
            assertRenderedEditorParagraph(line)
        }
        let disclosure = waitForButton("cardEditorLinksDisclosure", timeout: 30)
        for _ in 0..<6 where !disclosure.isHittable { app.swipeUp() }
        disclosure.tap()
        let origin = waitForButton("cardEditorSource." + source)
        for _ in 0..<6 where !origin.isHittable { app.swipeUp() }
        if let hidden = ProcessInfo.processInfo.environment["CHORAI_UI_TEST_HIDDEN_ORIGIN"] {
            XCTAssertFalse(app.buttons["cardEditorSource." + hidden].exists)
            let stale = NSPredicate(format: "identifier CONTAINS %@", hidden)
            XCTAssertFalse(app.descendants(matching: .any).matching(stale).firstMatch.exists)
        }
        XCTAssertFalse(app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH %@",
                                                          "cardEditorRemoveLink." + source)).firstMatch.exists)
        captureMergeVisual("community-sources")
        origin.tap()
        let expected = app.staticTexts.matching(identifier: "screen.detail.loaded-card-id")
            .matching(NSPredicate(format: "label == %@", source)).firstMatch
        XCTAssertTrue(expected.waitForExistence(timeout: 20))
        captureMergeVisual("community-origin")
    }

    func testImageMergeReopensInterruptedJobAndCommitsOnce() throws {
        let fixture = try imageMergeFixture()
        let proxy = try OrdinaryGoProxy()
        _ = try proxy.start()
        defer { app.terminate(); proxy.stop() }
        if let job = ProcessInfo.processInfo.environment["CHORAI_UI_TEST_REOPEN_JOB"],
           let scope = ProcessInfo.processInfo.environment["CHORAI_UI_TEST_REOPEN_SCOPE"] {
            app.launchEnvironment = [APIEnvironment.overrideEnvironmentKey: proxy.origin, "CHORAI_UI_TEST": "1",
                "CHORAI_UI_TEST_AUTH_TOKEN": fixture.token, "CHORAI_UI_TEST_ACTOR_ID": fixture.actor_id,
                "CHORAI_UI_TEST_MERGE_SESSION_SCOPE": "\(name).\(scope)"]
            app.launch()
            openOrdinaryLibrary()
            // A requested commit replays automatically on this original session.
            _ = waitFor("merge.committed-card-id", timeout: 60)
            XCTAssertEqual(mergeAnchorValue("merge.committed-card-id"), proxy.committedMergeID)
            XCTAssertEqual(try fetchSmokeMergeJob(jobID: job, token: fixture.token).status, "COMMITTED")
            XCTAssertFalse(proxy.mutations.contains { $0.path == "/api/merge/jobs" })
            return
        }
        let job = try startJourneyMerge(fixture, through: proxy, sources: fixture.sources, disconnect: true)
        try commitImageMerge(fixture, through: proxy, jobID: job)
    }

    func testFourImagesKeepChosenSubjectThroughCommit() throws {
        let fixture = try imageMergeFixture()
        let index = ProcessInfo.processInfo.environment["CHORAI_UI_TEST_MERGE_WING"] == "1" ? 1 : 0
        let proxy = try OrdinaryGoProxy()
        _ = try proxy.start()
        defer { app.terminate(); proxy.stop() }
        let job = try startJourneyMerge(fixture, through: proxy, sources: fixture.four,
                                     subject: fixture.four[index], disconnect: true)
        XCTAssertTrue(waitForButton("merge.subject." + fixture.four[index]).label.hasPrefix("1 · Subject"))
        try commitImageMerge(fixture, through: proxy, jobID: job)
    }

    func testImageMergeEditDiscardThenAdoptPreservesBodyAndTags() throws {
        let fixture = try imageMergeFixture()
        let proxy = try OrdinaryGoProxy()
        _ = try proxy.start()
        defer { app.terminate(); proxy.stop() }
        let job = try startJourneyMerge(fixture, through: proxy, sources: fixture.sources)
        let original = try fetchSmokeMergeArtifact(jobID: job, token: fixture.token)
        let paragraph = try XCTUnwrap(original.document.blocks.first(where: { $0.type == "paragraph" })?.content?.first?.text)
        let tag = "ios-leaf"
        let marker = "iOS" + UUID().uuidString.prefix(5)
        let editor = waitFor("merge.artifact.editor")
        let body = editor.descendants(matching: .any).matching(NSPredicate(format: "label == %@ OR value == %@", paragraph, paragraph)).firstMatch
        XCTAssertTrue(body.waitForExistence(timeout: 10))
        if !body.isHittable { editor.swipeUp() }
        body.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 8))
        app.typeText(" " + marker + " ")
        editor.swipeDown()
        waitForButton("merge.artifact.add-tag").tap()
        waitFor("merge.artifact.tag-input").typeText(tag + "\n")
        XCTAssertTrue(waitForButton("merge.artifact.tag." + tag).exists)
        let revise = waitForButton("merge.image.revise")
        if !revise.isHittable { app.scrollViews.firstMatch.swipeDown() }
        waitForEnabled(revise).tap()
        waitFor("merge.image.instruction")
        let edited = try fetchSmokeMergeArtifact(jobID: job, token: fixture.token)
        let authored = edited.document.blocks.flatMap { ($0.content ?? []).compactMap(\.text) }.joined()
        XCTAssertTrue(authored.contains(marker))
        XCTAssertTrue(edited.presentation.tags.contains(tag))
        let initial = edited.document.blocks.compactMap { $0.props?.mediaRef }
        for adopt in [false, true] {
            if adopt { waitForEnabled(waitForButton("merge.image.revise")).tap() }
            let instruction = waitFor("merge.image.instruction")
            instruction.tap()
            instruction.typeText("突出叶片")
            waitForEnabled(waitForButton("merge.image.preview")).tap()
            XCTAssertTrue(waitFor("merge.image.proposed", timeout: 45).exists)
            XCTAssertTrue(waitFor("merge.image.original").exists)
            captureMergeVisual(adopt ? "adopt" : "discard")
            waitForButton(adopt ? "merge.image.accept" : "merge.image.discard").tap()
            waitForMissing("merge.image.instruction", timeout: 15)
            waitForMissing("merge.image.proposed", timeout: 30)
            let current = try fetchSmokeMergeArtifact(jobID: job, token: fixture.token)
            let refs = current.document.blocks.compactMap { $0.props?.mediaRef }
            XCTAssertEqual(current.latestRevision, edited.latestRevision + (adopt ? 1 : 0))
            XCTAssertEqual(refs.first == initial.first, !adopt)
            XCTAssertEqual(refs.dropFirst(), initial.dropFirst())
            XCTAssertEqual(authored, current.document.blocks.flatMap { ($0.content ?? []).compactMap(\.text) }.joined())
            XCTAssertEqual(current.presentation.tags, edited.presentation.tags)
            let ref = try XCTUnwrap(refs.first)
            let mediaPath = "/api/merge/jobs/" + job + "/artifact/media/" + ref
            let deadline = Date().addingTimeInterval(12)
            while !proxy.mediaReads.contains(where: { $0.path == mediaPath && $0.status == 200 }), Date() < deadline {
                RunLoop.current.run(until: Date().addingTimeInterval(0.25))
            }
            let image = try XCTUnwrap(proxy.mediaReads.last { $0.path == mediaPath && $0.status == 200 }?.digest)
            func hex<S: Sequence>(_ bytes: S) -> String where S.Element == UInt8 {
                bytes.map { String(format: "%02x", $0) }.joined()
            }
            let bodySHA = hex(SHA256.hash(data: Data(authored.utf8)))
            let tagsSHA = hex(SHA256.hash(data: try JSONEncoder().encode(current.presentation.tags)))
            print("Image decision adopt=\(adopt) v=\(current.latestRevision) image=\(hex(image)) body=\(bodySHA) tags=\(tagsSHA)")
        }
        XCTAssertFalse(app.buttons["merge.image.revise"].exists)
        XCTAssertEqual(proxy.mutations.filter { $0.path.hasSuffix("/main-image") }.count, 3)
        try commitImageMerge(fixture, through: proxy, jobID: job, marker: marker)
    }

    func testWebImageMergeCanBeEditedAndReusedInLibrary() throws {
        let fixture = try imageMergeFixture()
        guard let webAsset = ProcessInfo.processInfo.environment["CHORAI_UI_TEST_WEB_MERGE_ID"] else {
            throw XCTSkip("Requires an existing Web Merge result")
        }
        let proxy = try OrdinaryGoProxy()
        _ = try proxy.start()
        defer { app.terminate(); proxy.stop() }
        let card = try fetchSmokeCard(id: webAsset, token: fixture.token, sync: true)
        let raw = try XCTUnwrap(card.contentJSON)
        let body = try JSONDecoder().decode(SmokeBlockNoteDocument.self, from: Data(raw.utf8))
        let images = body.blocks.compactMap { $0.props?.mediaRef }
        XCTAssertTrue(images.first?.hasPrefix("med_mgv1_") == true)
        let text = try XCTUnwrap(body.blocks.first(where: { $0.type == "paragraph" })?.content?.first?.text)
        app.launchEnvironment = [APIEnvironment.overrideEnvironmentKey: proxy.origin, "CHORAI_UI_TEST": "1",
            "CHORAI_UI_TEST_AUTH_TOKEN": fixture.token, "CHORAI_UI_TEST_ACTOR_ID": fixture.actor_id,
            "CHORAI_UI_TEST_MERGE_SESSION_SCOPE": sparkSessionScope]
        app.launch()
        openOrdinaryLibrary()
        let preview = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", String(text.prefix(36)))).firstMatch
        XCTAssertTrue(preview.waitForExistence(timeout: 40))
        preview.tap()
        assertRenderedEditorParagraph(text)
        captureMergeVisual("web-reopen")
        if let version = ProcessInfo.processInfo.environment["CHORAI_UI_TEST_REUSE_EDITED_VERSION"] {
            XCTAssertEqual(card.documentVersionID, version)
            closeNewNoteEditor()
            app.terminate()
            let job = try startJourneyMerge(fixture, through: proxy, sources: [webAsset, fixture.reuse_id])
            try commitImageMerge(fixture, through: proxy, jobID: job)
            return
        }
        let marker = "iOS" + UUID().uuidString.prefix(5)
        appendToCardEditorParagraph(" " + marker, after: text)
        dismissCardEditorKeyboardWithVerticalDrag()
        waitForSmokeCardState(id: webAsset, token: fixture.token, timeout: 40) { $0.content.contains(marker) }
        let edited = try fetchSmokeCard(id: webAsset, token: fixture.token, sync: true)
        let editedRaw = try XCTUnwrap(edited.contentJSON)
        let editedBody = try JSONDecoder().decode(SmokeBlockNoteDocument.self, from: Data(editedRaw.utf8))
        XCTAssertTrue(editedRaw.contains(marker))
        XCTAssertEqual(editedBody.blocks.compactMap { $0.props?.mediaRef }, images)
        XCTAssertNotEqual(edited.syncToken, card.syncToken)
        captureMergeVisual("web-edit")
        closeNewNoteEditor()
        app.terminate()
        let job = try startJourneyMerge(fixture, through: proxy, sources: [webAsset, fixture.reuse_id])
        try commitImageMerge(fixture, through: proxy, jobID: job)
    }

    func testMergeRelaunchResumesCommitsAndReturnsCanonicalCardToLibrary() throws {
        let session = try requireSmokeSession()
        seedAppSession(session)

        let uniqueSuffix = Int(Date().timeIntervalSince1970)
        let configuredSourceIDs = ProcessInfo.processInfo.environment[
            "CHORAI_UI_TEST_TASK12_SOURCE_IDS"
        ]?.split(separator: ",").map(String.init) ?? []
        let configuredQueries = ProcessInfo.processInfo.environment[
            "CHORAI_UI_TEST_TASK12_SOURCE_QUERIES"
        ]?.split(separator: ",").map(String.init) ?? []
        let ownsSourceCards = configuredSourceIDs.count != 3
        let sourceQueries: [String]
        let sourceCardIDs: [String]
        if ownsSourceCards {
            sourceQueries = (1...3).map {
                "merge-resume-source-\($0)-\(uniqueSuffix)"
            }
            sourceCardIDs = try sourceQueries.map {
                try createPublicSmokeCard(
                    token: session.token,
                    searchToken: $0
                )
            }
        } else {
            sourceCardIDs = configuredSourceIDs
            sourceQueries = configuredQueries.count == 3
                ? configuredQueries
                : ["one", "two", "three"]
        }
        let sourceCardID = sourceCardIDs[0]
        let targetCardIDs = Array(sourceCardIDs.dropFirst())
        var committedCardID: String?
        defer {
            if let committedCardID {
                deleteSmokeCard(id: committedCardID, token: session.token)
            }
            if ownsSourceCards {
                for cardID in sourceCardIDs {
                    deleteSmokeCard(id: cardID, token: session.token)
                }
            }
        }

        let configuredExistingJobID = ProcessInfo.processInfo.environment[
            "CHORAI_UI_TEST_TASK12_EXISTING_JOB_ID"
        ].flatMap { $0.isEmpty ? nil : $0 }
        let configuredExistingSessionScope = ProcessInfo.processInfo.environment[
            "CHORAI_UI_TEST_TASK12_EXISTING_SESSION_SCOPE"
        ].flatMap { $0.isEmpty ? nil : $0 }
        if configuredExistingJobID == nil {
            app.launchArguments.append("--ui-test-open-recommended-detail")
            app.launchEnvironment["CHORAI_UI_TEST_DETAIL_CARD_ID"] = sourceCardID
            app.launchEnvironment[
                "CHORAI_UI_TEST_MERGE_SESSION_SCOPE"
            ] = sparkSessionScope
            launchAuthenticatedApp()

            waitFor("screen.detail.loaded", timeout: 30)
            let detailMenu = app.navigationBars["Note"].buttons.matching(identifier: "detail.menu.open").firstMatch
            XCTAssertTrue(detailMenu.waitForExistence(timeout: 10))
            XCTAssertTrue(detailMenu.isHittable, "The real Merge entry menu must be directly tappable")
            detailMenu.tap()
            tap("popup-menu.item.merge")
            waitFor("screen.merge.loaded", timeout: 30)
            waitForMergeCardsLoaded()

            for (cardID, query) in zip(
                targetCardIDs,
                sourceQueries.dropFirst()
            ) {
                if ownsSourceCards {
                    replaceText("merge.search.input", with: query)
                }
                let targetCard = waitFor(
                    "merge.card.\(cardID)",
                    timeout: 30
                )
                dismissKeyboard()
                if (targetCard.value as? String) != "selected" {
                    let sourceList = app.scrollViews.firstMatch
                    XCTAssertTrue(sourceList.waitForExistence(timeout: 10))
                    func isFullyVisible() -> Bool {
                        let visible = sourceList.frame.intersection(app.frame)
                        return !visible.isEmpty
                            && visible.contains(targetCard.frame)
                            && targetCard.isHittable
                    }
                    for _ in 0..<8 where !isFullyVisible() {
                        sourceList.swipeUp()
                    }
                    XCTAssertTrue(
                        isFullyVisible(),
                        "Scroll the candidate inside the source list before tapping"
                    )
                    targetCard.tap()
                }
                waitForAccessibilityValue(
                    "merge.card.\(cardID)",
                    expected: "selected"
                )
            }
            tap("merge.action")
            let rail = waitForExactlyOneMergeTaskRail(timeout: 30)
            XCTAssertEqual(rail.value as? String, "1, working")
            waitForMissing("screen.merge.loaded", timeout: 5)
            let window = app.windows.firstMatch
            XCTAssertTrue(window.waitForExistence(timeout: 3))
            XCTAssertTrue(rail.isHittable)
            XCTAssertTrue(
                window.frame.insetBy(dx: -1, dy: -1).contains(rail.frame),
                "The cold-detail fallback rail must remain inside the visible window"
            )

            app.navigationBars["Note"].buttons.firstMatch.tap()
        } else {
            if let configuredExistingSessionScope {
                app.launchEnvironment[
                    "CHORAI_UI_TEST_MERGE_SESSION_SCOPE"
                ] = configuredExistingSessionScope
            }
            launchAuthenticatedApp()
        }

        openOrdinaryLibrary()
        let measuredRail = waitForExactlyOneMergeTaskRail(timeout: 10)
        let measuredNewNote = waitForButton("note.create")
        XCTAssertEqual(
            measuredRail.frame.midX,
            measuredNewNote.frame.midX,
            accuracy: 1.5,
            "The measured Home anchor must supersede the cold-detail fallback"
        )
        XCTAssertEqual(
            measuredNewNote.frame.minY - measuredRail.frame.maxY,
            12,
            accuracy: 2
        )
        measuredRail.tap()
        let shouldTriggerRetry = ProcessInfo.processInfo.environment[
            "CHORAI_UI_TEST_TASK12_TRIGGER_RETRY"
        ] == "1"
        let displayedJobID: String
        if shouldTriggerRetry,
           let configuredExistingJobID,
           app.descendants(matching: .any)["merge.phase.failed"]
            .waitForExistence(timeout: 30) {
            displayedJobID = configuredExistingJobID
        } else {
            waitFor("merge.job.id", timeout: 30)
            displayedJobID = mergeAnchorValue("merge.job.id")
        }
        let originalJobID = configuredExistingJobID ?? displayedJobID
        XCTAssertEqual(displayedJobID, originalJobID)
        if shouldTriggerRetry {
            XCTAssertEqual(
                try fetchSmokeMergeJob(
                    jobID: originalJobID,
                    token: session.token
                ).status,
                "FAILED"
            )
            let retry = waitForButton("merge.retry")
            let window = app.windows.firstMatch
            XCTAssertTrue(window.waitForExistence(timeout: 5))
            XCTAssertTrue(
                window.frame.insetBy(dx: -1, dy: -1).contains(retry.frame),
                "Canonical Retry must remain fully inside the visible window: "
                    + "retry=\(retry.frame), window=\(window.frame)"
            )
            XCTAssertTrue(
                retry.isHittable,
                "Canonical Retry must be directly hittable after recovery"
            )
            retry.tap()
            let jobIDAnchor = waitFor("merge.job.id", timeout: 30)
            let replacement = XCTNSPredicateExpectation(
                predicate: NSPredicate { _, _ in
                    let candidate = self.mergeAnchorValue("merge.job.id")
                    return !candidate.isEmpty && candidate != originalJobID
                },
                object: jobIDAnchor
            )
            XCTAssertEqual(
                XCTWaiter.wait(for: [replacement], timeout: 30),
                .completed,
                "Canonical Retry did not adopt one replacement Merge job"
            )
            let replacementJobID = mergeAnchorValue("merge.job.id")
            XCTAssertNotEqual(replacementJobID, originalJobID)
            let attachment = XCTAttachment(
                string: "\(originalJobID) -> \(replacementJobID)"
            )
            attachment.name = "task12-canonical-retry-job-transition"
            attachment.lifetime = .keepAlways
            add(attachment)
            return
        }
        if ProcessInfo.processInfo.environment[
            "CHORAI_UI_TEST_TASK12_RECOVERY_ONLY"
        ] == "1" {
            XCTAssertEqual(
                try fetchSmokeMergeJob(
                    jobID: originalJobID,
                    token: session.token
                ).status,
                "FAILED"
            )
            let window = app.windows.firstMatch
            XCTAssertTrue(window.waitForExistence(timeout: 5))
            for identifier in ["merge.remove", "merge.retry"] {
                let action = waitForButton(identifier)
                XCTAssertTrue(
                    window.frame.insetBy(dx: -1, dy: -1)
                        .contains(action.frame),
                    "\(identifier) must remain fully inside the visible window: "
                        + "action=\(action.frame), window=\(window.frame)"
                )
                XCTAssertTrue(
                    action.isHittable,
                    "\(identifier) must remain directly hittable after recovery"
                )
            }
            return
        }
        let readyBack = app.buttons["merge.artifact.back"]
        if readyBack.waitForExistence(timeout: 2) {
            readyBack.tap()
        } else {
            waitForButton("merge.back").tap()
        }
        _ = waitForExactlyOneMergeTaskRail()

        app.terminate()
        app.launchArguments.removeAll {
            $0 == "--ui-test-open-recommended-detail"
        }
        launchAuthenticatedApp()

        openOrdinaryLibrary()
        let resumedRail = waitForExactlyOneMergeTaskRail(timeout: 20)
        let newNote = waitForButton("note.create")
        XCTAssertEqual(resumedRail.frame.midX, newNote.frame.midX, accuracy: 1.5)
        XCTAssertEqual(
            newNote.frame.minY - resumedRail.frame.maxY,
            12,
            accuracy: 2,
            "The live Merge rail must remain 12 points above New Note"
        )
        resumedRail.tap()
        captureMergeVisual("resume-affordance")

        waitFor("screen.merge.loaded", timeout: 30)
        XCTAssertEqual(mergeAnchorValue("merge.job.id"), originalJobID)
        waitForMergeArtifactReady(timeout: 360, maxRetries: 0)
        XCTAssertEqual(mergeAnchorValue("merge.job.status"), "ARTIFACT_READY")
        XCTAssertTrue(waitFor("screen.merge.artifact").exists)
        XCTAssertEqual(waitFor("merge.artifact.level").label, "Notable")
        XCTAssertFalse(app.buttons["Preview"].exists)
        XCTAssertFalse(app.buttons["Edit"].exists)
        XCTAssertFalse(
            app.descendants(matching: .any)["merge.artifact.rate"].exists,
            "The artifact must not expose a separate rate control"
        )
        for forbiddenRateLabel in ["3", "Rate 3", "Rate: 3"] {
            XCTAssertFalse(
                app.staticTexts[forbiddenRateLabel].exists
                    || app.buttons[forbiddenRateLabel].exists,
                "The server-owned rate must be represented only by Notable"
            )
        }
        captureMergeVisual("preview-open-no-rail")

		let bodyMarker = "task12-body-\(uniqueSuffix)"
		let editedTag = "task12-edited"
		let editor = waitFor("merge.artifact.editor")
		XCTAssertTrue(
			waitForEnabled(waitForButton("merge.artifact.accept")).isEnabled,
			"The live artifact must be editable before exercising WYSIWYG changes"
		)
		let editableText = editor.descendants(matching: .textView).firstMatch
		XCTAssertTrue(editableText.waitForExistence(timeout: 10))
		XCTAssertTrue(editableText.isHittable)
		editableText.tap()
		XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10))
        app.typeText(" " + bodyMarker)
        editor.swipeDown()
        let bodyKeyboard = app.keyboards.firstMatch
        let bodyKeyboardDismissed = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"),
            object: bodyKeyboard
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [bodyKeyboardDismissed], timeout: 5),
            .completed,
            "Scrolling the Merge body must dismiss the keyboard before editing tags"
        )
        waitForButton("merge.artifact.add-tag").tap()
        let tagInput = waitFor("merge.artifact.tag-input")
        tagInput.typeText(editedTag + "\n")
        XCTAssertTrue(
            waitForButton("merge.artifact.tag.\(editedTag)").exists
        )
        let savedState = waitFor("merge.artifact.sync-state")
        let saved = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label == %@", "Saved"),
            object: savedState
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [saved], timeout: 30),
            .completed,
            "The edited body and tags never reached a durable revision"
        )

        waitForButton("merge.artifact.back").tap()
        captureMergeVisual("preview-closed-complete-rail")
        waitForExactlyOneMergeTaskRail().tap()
        waitForMergeArtifactReady(timeout: 30)
        XCTAssertTrue(
            app.staticTexts.matching(
                NSPredicate(format: "label CONTAINS %@", bodyMarker)
            ).firstMatch.waitForExistence(timeout: 10)
        )
        XCTAssertTrue(waitForButton("merge.artifact.tag.\(editedTag)").exists)

        app.terminate()
        launchAuthenticatedApp()
        openOrdinaryLibrary()
        waitForExactlyOneMergeTaskRail(timeout: 20).tap()
        waitForMergeArtifactReady(timeout: 30)
        XCTAssertEqual(mergeAnchorValue("merge.job.id"), originalJobID)
        XCTAssertTrue(
            app.staticTexts.matching(
                NSPredicate(format: "label CONTAINS %@", bodyMarker)
            ).firstMatch.waitForExistence(timeout: 10)
        )
        XCTAssertTrue(waitForButton("merge.artifact.tag.\(editedTag)").exists)

		let selectedArtifact = try fetchSmokeMergeArtifact(
			jobID: originalJobID,
			token: session.token
		)
		XCTAssertGreaterThanOrEqual(selectedArtifact.latestRevision, 2)
		XCTAssertEqual(selectedArtifact.presentation.rate, 3)
		XCTAssertTrue(selectedArtifact.presentation.tags.contains(editedTag))

        waitForEnabled(waitForButton("merge.artifact.accept")).tap()
        committedCardID = waitForCommittedMergeCardInLibrary(
            excluding: sourceCardID,
            containing: bodyMarker,
            timeout: 90
        )

        guard let committedCardID else {
            XCTFail("Merge commit did not expose a canonical card ID")
            return
        }
        XCTAssertEqual(
            try fetchSmokeMergeJob(
                jobID: originalJobID,
                token: session.token
            ).status,
            "COMMITTED"
        )
		let committedCard = try fetchSmokeCard(
			id: committedCardID,
			token: session.token
		)
		let committedUpdatedAt = try XCTUnwrap(
			ISO8601DateFormatter().date(from: committedCard.updatedAt)
		)
		XCTAssertLessThan(
			abs(committedUpdatedAt.timeIntervalSinceNow),
			120,
			"The committed Card timestamp must reflect the current local database wall clock"
		)
		XCTAssertTrue(committedCard.content.contains(bodyMarker))
		XCTAssertTrue(
			committedCard.contentJSON?.contains(bodyMarker) == true,
			"The committed Library card must retain the edited structured body"
		)
		let committedDocument = try XCTUnwrap(
			committedCard.contentJSON?.data(using: .utf8)
		)
		let committedStructure = try JSONDecoder().decode(
			SmokeBlockNoteDocument.self,
			from: committedDocument
		)
		XCTAssertEqual(committedStructure.schemaVersion, 1)
		XCTAssertEqual(committedStructure.editorKind, "blocknote")
		XCTAssertEqual(
			blockStructure(
				selectedArtifact.document.blocks,
				projectingArtifactTypes: true
			),
			blockStructure(
				committedStructure.blocks,
				projectingArtifactTypes: false
			),
			"Accept must preserve nested block IDs, projected types, and order"
		)
		XCTAssertTrue(committedCard.tags.contains(editedTag))
        XCTAssertEqual(committedCard.rate, 3)
        let committedLocalCard = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "card.home.local-note:"))
            .containing(NSPredicate(format: "label CONTAINS %@", bodyMarker)).firstMatch
        XCTAssertTrue(committedLocalCard.isHittable)
        XCTAssertFalse(
            app.descendants(matching: .any)["screen.detail.card-id"].exists,
            "Accept must return to Library instead of opening Community detail"
        )
        waitForMissing("merge.task-rail", timeout: 30)
        RunLoop.current.run(until: Date().addingTimeInterval(1))
        captureMergeVisual("committed-library")

        app.terminate()
        launchAuthenticatedApp()
        waitForButton("tab.flow", timeout: 30).tap()
        waitFor("screen.flow.content", timeout: 30)
        XCTAssertFalse(
            app.descendants(matching: .any)["merge.task-rail"]
                .waitForExistence(timeout: 3),
            "Completed Merge recovery should be cleared after returning to Library"
        )
        XCTAssertFalse(exists("screen.flow.error", timeout: 1))
        captureMergeVisual("post-commit-explore-relaunch")
    }

    private func createOrdinaryPhotoNote(marker: String, session: SmokeSession, proxy: OrdinaryGoProxy) throws -> (local: String, asset: String) {
        app.launchArguments.append("--ui-test-ordinary-note-binding")
        try launchOrdinary(session, through: proxy)
        waitForSessionPhase("verified", timeout: 30)
        XCTAssertTrue(proxy.verifiedFullAccess(session.actorId))
        openOrdinaryLibrary()
        let journal = try registerOrdinaryFixture(session, account: "A")
        proxy.captureCreation(journal, token: session.token)
        tap("note.create")
        typeInCardEditorBody(marker)
        let local = waitFor("note.created-card-id", timeout: 25).label
        let asset = try bindCreatedFixture(journal, local: local, session: session, proxy: proxy)
        tap("cardEditorFormatInlineImage")
        tapFirstHittableButton(label: "Photo Library")
        let photo = app.images.matching(identifier: "PXGGridLayout-Info").firstMatch
        let item = photo.waitForExistence(timeout: 5) ? photo : app.collectionViews.cells.firstMatch
        XCTAssertTrue(item.waitForExistence(timeout: 8), "Preload the dedicated simulator photo library")
        app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: item.frame.midX, dy: item.frame.midY)).tap()
        XCTAssertTrue(app.images["Inline image"].waitForExistence(timeout: 20))
        XCTAssertTrue(app.staticTexts["Synced"].waitForExistence(timeout: 40))
        try assertOrdinaryPhotoNote(asset, text: marker, session: session, proxy: proxy)
        return (local, asset)
    }

    private func assertOrdinaryPhotoNote(_ asset: String, text: String, session: SmokeSession, proxy: OrdinaryGoProxy) throws {
        let card = try fetchSmokeCard(id: asset, token: session.token)
        let document = try XCTUnwrap(card.contentJSON?.data(using: .utf8))
        let object = try XCTUnwrap(try JSONSerialization.jsonObject(with: document) as? [String: Any])
        let blocks = try XCTUnwrap(object["blocks"] as? [[String: Any]])
        let strings = blocks.flatMap { $0["content"] as? [[String: Any]] ?? [] }.compactMap { $0["text"] as? String }
        XCTAssertEqual(strings.joined(), text)
        let images = blocks.filter { ($0["type"] as? String) == "image" }
        XCTAssertEqual(images.count, 1)
        let props = try XCTUnwrap(images.first?["props"] as? [String: Any])
        let ref = try XCTUnwrap(props["mediaRef"] as? String)
        let url = try XCTUnwrap(URL(string: UITestAPIConfiguration.baseURL + "/api/v1/media/" + ref + "/content?asset_id=" + asset))
        var request = URLRequest(url: url)
        request.setValue("Bearer " + session.token, forHTTPHeaderField: "Authorization")
        let bytes = try sendRawRequest(request)
        XCTAssertFalse(bytes.isEmpty)
        XCTAssertTrue(proxy.uploadedImages.contains(bytes), "Authorized API image must equal the uploaded file bytes")
    }

    private func appendToOrdinaryPhotoNote(_ text: String) {
        let editor = waitFor("cardEditorBodyWebView")
        editor.coordinate(withNormalizedOffset: CGVector(dx: 0.94, dy: 0.035)).tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10))
        app.typeText(text)
    }

    private func recoverAppAfterTransportRestores() {
        XCUIDevice.shared.press(.home)
        app.activate()
        waitForSessionPhase("verified", timeout: 30)
    }

    func testLocalGoOrdinaryAccountOfflineReopenAndSync() throws {
        let proxy = try OrdinaryGoProxy()
        defer { proxy.stop() }
        let session = try ordinarySession()
        let marker = "Offline" + UUID().uuidString.prefix(8)
        let note = try createOrdinaryPhotoNote(marker: marker, session: session, proxy: proxy)
        proxy.setOffline(true)
        let suffix = " recovered"
        appendToOrdinaryPhotoNote(suffix)
        XCTAssertTrue(app.staticTexts["Saved on this device · Waiting to sync"].waitForExistence(timeout: 20))
        let path = "/api/cards/" + note.asset
        app.terminate()
        app.launch()
        waitForSessionPhase("degraded", timeout: 30)
        openOrdinaryLibrary()
        XCTAssertTrue(app.staticTexts[marker + suffix].waitForExistence(timeout: 15))
        tap("card.home." + note.local)
        let image = app.images["Inline image"]
        XCTAssertTrue(image.waitForExistence(timeout: 10))
        XCTAssertGreaterThan(image.frame.width, 240)
        XCTAssertGreaterThan(image.frame.height, 160)
        XCTAssertTrue(waitFor("cardEditorBodyWebView").frame.contains(CGPoint(x: image.frame.midX, y: image.frame.midY)))
        XCTAssertFalse(app.staticTexts["Inline image"].exists)
        XCTAssertTrue(app.staticTexts["Saved on this device · Waiting to sync"].exists)
        captureVisual("ordinary-offline-reopened-photo")
        let previous = proxy.mutations.count
        proxy.dropFirstUpdateReceipt(asset: note.asset)
        proxy.setOffline(false)
        recoverAppAfterTransportRestores()
        XCTAssertTrue(app.staticTexts["Synced"].waitForExistence(timeout: 40))
        let attempts = proxy.mutations.dropFirst(previous).filter { $0.method == "PUT" && $0.path == path }
        XCTAssertTrue(OrdinaryGoProxy.sameFrozenRequest(attempts))
        let replay = try XCTUnwrap(attempts.first)
        let key = try XCTUnwrap(replay.key)
        XCTAssertGreaterThanOrEqual(attempts.filter { $0.receipt == key }.count, 2)
        try assertOrdinaryPhotoNote(note.asset, text: marker + suffix, session: session, proxy: proxy)
        XCTAssertEqual(try fetchSmokeCards(search: marker, token: session.token).filter { $0.content.contains(marker) }.map(\.id), [note.asset])
        print("ORDINARY_OFFLINE asset=\(note.asset) operation=\(key) sha256=\(replay.digest.map { String(format: "%02x", $0) }.joined())")
    }

    private func bindCreatedFixture(_ journal: OrdinaryFixtureJournal, local: String,
                                    session: SmokeSession, proxy: OrdinaryGoProxy) throws -> String {
        try journal.expectLocal(local, appOrigin: proxy.origin)
        let identifier = "note.created-ack|\(session.actorId)|\(proxy.origin)|\(local)"
        let asset = waitFor(identifier, timeout: 40).label
        try proxy.bindAcknowledgement(journal, actor: session.actorId, appOrigin: proxy.origin, local: local, asset: asset)
        return asset
    }

    private func registerOrdinaryFixture(_ session: SmokeSession, account: String) throws -> OrdinaryFixtureJournal {
        let directory = try XCTUnwrap(ProcessInfo.processInfo.environment["CHORAI_UI_TEST_CLEANUP_DIRECTORY"],
                                     "Provide a private, retained directory for the recovery run")
        let origin = UITestAPIConfiguration.baseURL
        let journal = try OrdinaryFixtureJournal(directory: URL(fileURLWithPath: directory), actor: session.actorId, origin: origin)
        addTeardownBlock { @MainActor [self] in
            let entry = try journal.snapshot()
            guard let asset = entry.asset else {
                XCTFail("Missing create receipt for run " + journal.file.lastPathComponent)
                return
            }
            let auth: SmokeSession
            if (try? verifySmokeToken(token: session.token).user.id) == entry.actor {
                auth = session
            } else {
                auth = try ordinarySession(account: account)
            }
            do {
                try journal.clean(actor: auth.actorId, origin: origin, token: auth.token, baseline: { id in
                    try XCTUnwrap(fetchSmokeCard(id: id, token: auth.token, sync: true).syncToken)
                }, send: { request in
                    try sendRawRequest(request)
                })
            } catch {
                XCTFail("Unconfirmed teardown of " + asset + ", journal " + journal.file.lastPathComponent
                        + ", error " + String((error as NSError).code))
            }
        }
        return journal
    }

    private func switchOrdinaryAccount(to account: String, proxy: OrdinaryGoProxy) throws -> SmokeSession {
        openOrdinaryLibrary()
        tapFirstHittableButton(label: "Open menu")
        tap("side-menu.settings")
        tap("settings.logout")
        let confirm = app.alerts.buttons["Log Out"]
        XCTAssertTrue(confirm.waitForExistence(timeout: 10))
        confirm.tap()
        waitForSessionPhase("signed-out", timeout: 25)
        tap("welcome.login")
        let button = waitForButton("signin.test-account." + account)
        if !button.isHittable { app.swipeUp() }
        button.tap()
        waitForSessionPhase("verified", timeout: 30)
        openOrdinaryLibrary()
        return try ordinarySession(from: XCTUnwrap(proxy.lastLogin))
    }

    func testLocalGoAccountSwitchRejectsOldSync() throws {
        let proxy = try OrdinaryGoProxy()
        defer { proxy.stop() }
        let session = try ordinarySession()
        let marker = "Switch" + UUID().uuidString.prefix(8)
        app.launchArguments.append("--ui-test-ordinary-phone-signin")
        for key in ["PHONE", "PASSWORD", "TARGET_PHONE", "TARGET_PASSWORD"] {
            let name = "CHORAI_UI_TEST_" + key
            app.launchEnvironment[name] = try XCTUnwrap(ProcessInfo.processInfo.environment[name])
        }
        let note = try createOrdinaryPhotoNote(marker: marker, session: session, proxy: proxy)
        proxy.holdSuccessfulUpdate(asset: note.asset)
        let suffix = " committed"
        appendToOrdinaryPhotoNote(suffix)
        let held = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in proxy.hasHeldResponse }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [held], timeout: 20), .completed)
        let change = try XCTUnwrap(proxy.mutations.last {
            $0.method == "PUT" && $0.path == "/api/cards/" + note.asset && $0.key != nil && $0.key == $0.receipt
        })
        try assertOrdinaryPhotoNote(note.asset, text: marker + suffix, session: session, proxy: proxy)
        let committed = try XCTUnwrap(fetchSmokeCard(id: note.asset, token: session.token, sync: true).syncToken)
        closeNewNoteEditor()
        let other = try switchOrdinaryAccount(to: "B", proxy: proxy)
        XCTAssertNotEqual(session.actorId, other.actorId)
        XCTAssertTrue(proxy.verifiedFullAccess(other.actorId))
        XCTAssertTrue(proxy.hasHeldResponse)
        let bFixture = try registerOrdinaryFixture(other, account: "B")
        proxy.captureCreation(bFixture, token: other.token)
        tap("note.create")
        let bText = "BControl" + UUID().uuidString.prefix(8)
        typeInCardEditorBody(bText)
        let bLocal = waitFor("note.created-card-id", timeout: 25).label
        let bAsset = try bindCreatedFixture(bFixture, local: bLocal, session: other, proxy: proxy)
        let synced = app.staticTexts["Synced"]
        XCTAssertTrue(synced.waitForExistence(timeout: 30))
        XCTAssertEqual(try fetchSmokeCard(id: bAsset, token: other.token).content, bText)
        XCTAssertTrue(proxy.hasHeldResponse)
        proxy.release()
        XCTAssertThrowsError(try fetchSmokeCard(id: note.asset, token: other.token)) {
            XCTAssertTrue([403, 404].contains(($0 as NSError).code))
        }
        XCTAssertTrue(synced.exists)
        XCTAssertFalse(app.staticTexts["Saved on this device · Waiting to sync"].exists)
        closeNewNoteEditor()
        tap("card.home." + bLocal)
        XCTAssertTrue(synced.waitForExistence(timeout: 15))
        closeNewNoteEditor()
        XCTAssertFalse(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", marker)).firstMatch.exists)
        XCTAssertFalse(exists("card.home." + note.local, timeout: 1))
        XCTAssertFalse(exists("home.card.body." + note.local, timeout: 1))
        let returned = try switchOrdinaryAccount(to: "A", proxy: proxy)
        XCTAssertEqual(returned.actorId, session.actorId)
        tap("card.home." + note.local)
        XCTAssertTrue(app.images["Inline image"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Synced"].waitForExistence(timeout: 40))
        XCTAssertEqual(try fetchSmokeCard(id: note.asset, token: returned.token, sync: true).syncToken, committed)
        try assertOrdinaryPhotoNote(note.asset, text: marker + suffix, session: returned, proxy: proxy)
        XCTAssertEqual(try fetchSmokeCards(search: marker, token: returned.token).filter { $0.content.contains(marker) }.map(\.id), [note.asset])
        print("ORDINARY_SWITCH asset=\(note.asset) operation=\(try XCTUnwrap(change.key)) sha256=\(change.digest.map { String(format: "%02x", $0) }.joined())")
    }

    func testRevokedSessionRelaunchReturnsToWelcome() throws {
        let proxy = try OrdinaryGoProxy()
        defer { proxy.stop() }
        let session = try ordinarySession()
        try revokeSmokeSession(token: session.token)
        // This fresh origin has never admitted this actor.
        try launchOrdinary(session, through: proxy)
        waitFor("welcome.login", timeout: 30)
        waitForSessionPhase("signed-out", timeout: 10)
        XCTAssertFalse(proxy.verifiedFullAccess(session.actorId))
    }

    private func ordinarySession(account: String = "A") throws -> SmokeSession {
        let environment = ProcessInfo.processInfo.environment
        let prefix = account == "A" ? "CHORAI_UI_TEST_" : "CHORAI_UI_TEST_TARGET_"
        let phone = try XCTUnwrap(environment[prefix + "PHONE"])
        let password = try XCTUnwrap(environment[prefix + "PASSWORD"])
        var request = URLRequest(url: try XCTUnwrap(URL(string: UITestAPIConfiguration.baseURL + "/api/auth/login")))
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["credential_type": "phone", "phone": phone, "password": password])
        return try ordinarySession(from: sendRawRequest(request))
    }

    private func ordinarySession(from bytes: Data) throws -> SmokeSession {
        let data = try JSONDecoder().decode(LoginResponse.self, from: bytes).data
        let json = try XCTUnwrap(try JSONSerialization.jsonObject(with: bytes) as? [String: Any])
        let payload = try XCTUnwrap(json["data"] as? [String: Any])
        let access = try XCTUnwrap(payload["product_access"] as? [String: Any])
        XCTAssertEqual(access["status"] as? String, "allowed")
        XCTAssertEqual(access["scope"] as? String, "product_full")
        return SmokeSession(token: data.token, actorId: data.user.id, email: data.user.email, username: data.user.username)
    }

    private func launchOrdinary(_ session: SmokeSession, through proxy: OrdinaryGoProxy) throws {
        seedAppSession(session)
        app.launchEnvironment["CHORAI_UI_TEST"] = "1"
        app.launchEnvironment[APIEnvironment.overrideEnvironmentKey] = try proxy.start()
        app.launch()
        // Subsequent launches must restore the same Keychain session and disk scope.
        for key in ["AUTH_TOKEN", "ACTOR_ID", "EMAIL", "USERNAME"] {
            app.launchEnvironment.removeValue(forKey: "CHORAI_UI_TEST_" + key)
        }
    }

    private func openOrdinaryLibrary() {
        let home = waitForButton("tab.library", timeout: 30)
        if !home.isSelected { home.tap() }
        waitFor("screen.home.content", timeout: 20)
    }

    func testOrdinaryCrossClientDocumentEditsAndReopensWithoutLoss() throws {
        struct Fixture: Decodable {
            let assetID: String
            let actorID: String
            let apiOrigin: String
            let allowedMediaOrigins: [String]
            let documentJSON: String
            let syncToken: String
            let marker: String
            let title: String
            let tags: [String]
            let mediaRef: String
            let imageSHA256: String
            let imageName: String
        }
        guard let path = ProcessInfo.processInfo.environment["CHORAI_UI_TEST_CROSS_CLIENT_FIXTURE"] else {
            throw XCTSkip("Requires an explicit task-owned Web acceptance fixture")
        }
        let fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: URL(fileURLWithPath: path)))
        XCTAssertEqual(UITestAPIConfiguration.baseURL, fixture.apiOrigin)
        let session = try ordinarySession()
        XCTAssertEqual(session.actorId, fixture.actorID)
        let proxy = try OrdinaryGoProxy()
        defer { app.terminate(); proxy.stop() }
        let beforeText = fixture.marker + " web"
        let afterText = beforeText + " iOS"

        func canonicalDocument(_ json: String) throws -> Data {
            var root = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any])
            root.removeValue(forKey: "content") // The derived fallback is checked separately.
            var blocks = try XCTUnwrap(root["blocks"] as? [[String: Any]])
            let index = try XCTUnwrap(blocks.firstIndex { $0["id"] as? String == "image" })
            var props = try XCTUnwrap(blocks[index]["props"] as? [String: Any])
            let url = try XCTUnwrap(URLComponents(string: try XCTUnwrap(props["url"] as? String)))
            XCTAssertEqual(url.path, "/api/v1/media/" + fixture.mediaRef + "/content")
            XCTAssertEqual(url.queryItems, [URLQueryItem(name: "asset_id", value: fixture.assetID)])
            if url.host != nil {
                var origin = url
                origin.path = ""; origin.query = nil; origin.fragment = nil
                XCTAssertTrue((fixture.allowedMediaOrigins + [fixture.apiOrigin, proxy.origin]).contains(origin.string ?? ""))
            }
            props["url"] = url.path + "?" + (url.percentEncodedQuery ?? "")
            blocks[index]["props"] = props
            root["blocks"] = blocks
            return try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
        }
        func assertDocument(_ card: SmokeCardResponse.SmokeCardData, text: String) throws {
            XCTAssertEqual(card.id, fixture.assetID)
            XCTAssertEqual(card.title, fixture.title)
            XCTAssertEqual(card.tags, fixture.tags)
            XCTAssertFalse(card.isPublic)
            XCTAssertTrue(card.content.contains(text))
            var expected = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(fixture.documentJSON.utf8)) as? [String: Any])
            var blocks = try XCTUnwrap(expected["blocks"] as? [[String: Any]])
            XCTAssertEqual(blocks.first?["id"] as? String, "paragraph")
            var content = try XCTUnwrap(blocks[0]["content"] as? [[String: Any]])
            content[0]["text"] = text
            blocks[0]["content"] = content
            expected["blocks"] = blocks
            let expectedJSON = try XCTUnwrap(String(data: JSONSerialization.data(withJSONObject: expected), encoding: .utf8))
            let actualJSON = try XCTUnwrap(card.contentJSON)
            XCTAssertTrue(try canonicalDocument(actualJSON) == canonicalDocument(expectedJSON),
                          "All blocks, IDs, styles, children, image references and envelope metadata must survive")
            let actual = try XCTUnwrap(try JSONSerialization.jsonObject(with: Data(actualJSON.utf8)) as? [String: Any])
            XCTAssertTrue((actual["content"] as? String)?.contains(text) == true)
        }
        let before = try fetchSmokeCard(id: fixture.assetID, token: session.token, sync: true)
        XCTAssertEqual(before.syncToken, fixture.syncToken, "Do not replay an already edited or changed fixture")
        try assertDocument(before, text: beforeText)
        try launchOrdinary(session, through: proxy)
        waitForSessionPhase("verified", timeout: 30)
        XCTAssertTrue(proxy.verifiedFullAccess(session.actorId))
        openOrdinaryLibrary()
        let preview = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", fixture.marker)).firstMatch
        XCTAssertTrue(preview.waitForExistence(timeout: 30))
        preview.tap()
        assertRenderedEditorParagraph(beforeText)
        appendToCardEditorParagraph(" iOS", after: beforeText)
        dismissCardEditorKeyboardWithVerticalDrag()
        waitForSmokeCardState(id: fixture.assetID, token: session.token, timeout: 40) { $0.content.contains(afterText) }
        try assertDocument(fetchSmokeCard(id: fixture.assetID, token: session.token, sync: true), text: afterText)
        closeNewNoteEditor()
        XCTAssertTrue(preview.waitForExistence(timeout: 15))
        preview.tap()
        assertRenderedEditorParagraph(afterText)
        try assertDocument(fetchSmokeCard(id: fixture.assetID, token: session.token, sync: true), text: afterText)
        captureVisual("cross-client-native-reopened-body")
        let image = waitFor("cardEditorBodyWebView").images.matching(NSPredicate(format: "label == %@", fixture.imageName)).firstMatch
        XCTAssertTrue(image.waitForExistence(timeout: 20))
        let viewport = app.scrollViews.firstMatch
        func imageIsFullyVisible() -> Bool {
            let visible = viewport.frame.intersection(app.frame)
            return !visible.isEmpty && visible.contains(image.frame)
        }
        for _ in 0..<6 where !imageIsFullyVisible() { viewport.swipeUp() }
        XCTAssertTrue(imageIsFullyVisible(), "The image must be inside the actual screen viewport, not just hittable in WebKit")
        XCTAssertTrue(image.isHittable)
        XCTAssertGreaterThan(image.frame.width, 64)
        XCTAssertGreaterThan(image.frame.height, 64)
        let web = waitFor("cardEditorBodyWebView")
        XCTAssertGreaterThanOrEqual(image.frame.minX, web.frame.minX - 1)
        XCTAssertLessThanOrEqual(image.frame.maxX, web.frame.maxX + 1)
        let mediaLoaded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            proxy.mediaReads.contains { read in
                read.path == "/api/v1/media/" + fixture.mediaRef + "/content" && read.assetID == fixture.assetID
                    && read.authorized && read.status == 200
                    && read.digest?.map { String(format: "%02x", $0) }.joined() == fixture.imageSHA256
            }
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [mediaLoaded], timeout: 15), .completed)
        captureVisual("cross-client-native-reopened-image")
        closeNewNoteEditor()
        // The shared proxy also records read-only visibility observations.
        let writes = proxy.mutations.filter { $0.method != "GET" }
        XCTAssertFalse(writes.isEmpty)
        for mutation in writes {
            XCTAssertEqual(mutation.method, "PUT")
            XCTAssertEqual(mutation.path, "/api/cards/" + fixture.assetID)
            XCTAssertEqual(mutation.status, 200)
            XCTAssertFalse((mutation.key ?? "").isEmpty)
            XCTAssertEqual(mutation.receipt, mutation.key)
        }
        // The external acceptance runner owns cleanup after Web reopens this asset.
    }

    func testRevokedSessionRelaunchWithGrantedScopeRetainsLocalNotes() throws {
        let proxy = try OrdinaryGoProxy()
        defer { proxy.stop() }
        let session = try ordinarySession()
        let marker = "granted-" + UUID().uuidString
        let fixture = try registerOrdinaryFixture(session, account: "A")
        let id = try createSmokeCard(token: session.token, searchToken: marker, isPublic: false)
        try fixture.recordDirectCreate(asset: id)
        try launchOrdinary(session, through: proxy)
        waitForSessionPhase("verified", timeout: 30)
        XCTAssertTrue(proxy.verifiedFullAccess(session.actorId))
        openOrdinaryLibrary()
        let preview = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", marker)).firstMatch
        XCTAssertTrue(preview.waitForExistence(timeout: 25))
        app.terminate()
        try revokeSmokeSession(token: session.token)
        app.launch()
        waitForSessionPhase("needs-login", timeout: 30)
        openOrdinaryLibrary()
        XCTAssertTrue(preview.waitForExistence(timeout: 10))
        preview.tap()
        typeInCardEditorBody(" retained local edit")
        XCTAssertTrue(app.staticTexts["Saved on this device · Sign in to sync"].waitForExistence(timeout: 15))
        closeNewNoteEditor()
        XCTAssertTrue(proxy.mutations.isEmpty)
        try assertSmokeTokenUnauthorized(session.token)
    }

    func testOfflineSessionVerificationKeepsRestoredShell() throws {
        let proxy = try OrdinaryGoProxy()
        defer { proxy.stop() }
        let session = try ordinarySession()
        try launchOrdinary(session, through: proxy)
        waitForSessionPhase("verified", timeout: 30)
        XCTAssertTrue(proxy.verifiedFullAccess(session.actorId))
        app.terminate()
        proxy.setOffline(true)
        app.launch()
        waitForSessionPhase("degraded", timeout: 30)
        openOrdinaryLibrary()
    }

    func testSessionActorMismatchClearsLocalProjection() throws {
        let session = try requireFreshSmokeSession()
        seedAppSession(session)
        app.launchEnvironment["CHORAI_UI_TEST"] = "1"
        app.launchEnvironment["CHORAI_UI_TEST_ACTOR_ID"] = "act_mismatch"
        if let baseURL = ProcessInfo.processInfo.environment[
            "CHORAI_API_BASE_URL"
        ] {
            app.launchEnvironment["CHORAI_API_BASE_URL"] = baseURL
        }
        app.launch()

        waitFor("welcome.login", timeout: 30)
        waitForSessionPhase("signed-out", timeout: 10)
    }

    func testSettingsLogoutRevokesCanonicalGoSession() throws {
        let session = try requireFreshSmokeSession()
        seedAppSession(session)
        launchAuthenticatedApp()

        waitForSessionPhase("verified", timeout: 30)
        waitFor("screen.flow.content", timeout: 20)
        tapFirstHittableButton(label: "Open sidebar")
        tap("side-menu.settings")
        waitFor("screen.settings.loaded", timeout: 20)
        captureVisual("session-settings-before-logout")

        tap("settings.logout")
        let confirmation = app.alerts.buttons["Log Out"]
        XCTAssertTrue(confirmation.waitForExistence(timeout: 10))
        confirmation.tap()

        waitFor("welcome.login", timeout: 30)
        waitForSessionPhase("signed-out", timeout: 10)
        XCTAssertFalse(
            app.alerts.firstMatch.waitForExistence(timeout: 2),
            "Logout should not leave an authenticated-screen error over welcome"
        )
        captureVisual("session-welcome-after-logout")
        try assertSmokeTokenUnauthorized(session.token)
    }

    func testOfflineLogoutClearsLocalSessionWhileRemoteTokenRemainsValid() throws {
        let proxy = try OrdinaryGoProxy()
        defer { proxy.stop() }
        let session = try ordinarySession()
        try launchOrdinary(session, through: proxy)
        waitForSessionPhase("verified", timeout: 30)
        XCTAssertTrue(proxy.verifiedFullAccess(session.actorId))
        app.terminate()
        proxy.setOffline(true)
        app.launch()
        waitForSessionPhase("degraded", timeout: 30)
        openOrdinaryLibrary()
        tapFirstHittableButton(label: "Open menu")
        tap("side-menu.settings")
        waitFor("screen.settings.loaded", timeout: 20)
        tap("settings.logout")

        let confirmation = app.alerts.buttons["Log Out"]
        XCTAssertTrue(confirmation.waitForExistence(timeout: 10))
        confirmation.tap()

        waitForSessionPhase("signed-out", timeout: 15)
        waitFor("welcome.login", timeout: 15)
        XCTAssertFalse(app.tabBars.buttons["Library"].exists)
        app.terminate()
        app.launch()
        waitForSessionPhase("signed-out", timeout: 15)
        XCTAssertEqual(
            try verifySmokeToken(token: session.token).user.id,
            session.actorId,
            "The disconnected app could not revoke the remote token"
        )
    }

    func testCanonicalOnboardingLibraryNoteAndFlowResumeGoV1() throws {
        let smoke = try requireFreshSmokeSession()
        let started = try restartSmokeOnboarding(
            token: smoke.token,
            flowVersion: 1
        )
        XCTAssertEqual(started.state, "elicit_signal")

        seedAppSession(smoke)
        app.launchEnvironment["CHORAI_UI_TEST_ONBOARDING"] = "1"
        app.launchArguments.append("--ui-test-mount-tabs-after-guide")
        launchAuthenticatedApp()

        waitForSessionPhase("verified", timeout: 30)
        waitForOnboardingAnchor("onboarding.state", value: "elicit_signal")
        waitFor("screen.home.content", timeout: 30)
        waitFor("onboarding.tip.library", timeout: 15)
        XCTAssertFalse(exists("record.open", timeout: 1))
        captureVisual("onboarding-library-plus-handoff")

        let signal = "iOS onboarding signal \(Int(Date().timeIntervalSince1970))"
        tap("note.create")
        typeInCardEditorBody(signal)
        // Creation is announced only after the first local commit.
        let localID = waitFor("note.created-card-id", timeout: 30).label
        XCTAssertTrue(localID.hasPrefix("local-note:"))
        waitFor("cardEditorContent", timeout: 5)
        XCTAssertEqual(try fetchCurrentSmokeOnboarding(token: smoke.token).state, "elicit_signal")

        let suffix = " with a second thought"
        app.typeText(suffix)
        finishOnboardingNote()
        let cards = waitForSmokeCards(search: signal, token: smoke.token) { cards in
            cards.contains { $0.content.contains(signal + suffix) }
        }.filter { $0.content.contains(signal) }
        XCTAssertEqual(cards.count, 1)
        let cardID = try XCTUnwrap(cards.first?.id)
        defer { deleteSmokeCard(id: cardID, token: smoke.token) }
        XCTAssertTrue(try fetchSmokeCard(id: cardID, token: smoke.token).content.contains(signal + suffix))

        waitFor("screen.flow.content", timeout: 30)
        waitForOnboardingAnchor(
            "onboarding.state",
            value: "product_explore_card",
            timeout: 30
        )
        let visibleCardID = waitFor("flow.visible-card.id", timeout: 30)
            .label
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertFalse(visibleCardID.isEmpty)
        waitFor("onboarding.tip.flow-card", timeout: 15)
        captureVisual("onboarding-flow-card")

        waitForButton("explore.search.open").tap()
        waitForMissing("onboarding.tip.flow-card", timeout: 10)
        waitForButton("Cancel").tap()
        waitForMissing("explore.search.input")
        XCTAssertFalse(
            exists("onboarding.tip.flow-card", timeout: 2),
            "A non-target search action must dismiss the Flow tip"
        )

        waitFor("flow.card.\(visibleCardID)").swipeLeft()
        waitForMissing("onboarding.tip.flow-card", timeout: 15)
        waitForOnboardingAnchor(
            "onboarding.state",
            value: "product_spark_intro",
            timeout: 30
        )
        waitFor("onboarding.tip.flow-spark", timeout: 15)

        let canonical = try fetchCurrentSmokeOnboarding(token: smoke.token)
        XCTAssertEqual(canonical.sessionID, started.sessionID)
        XCTAssertEqual(canonical.flowVersion, 1)
        XCTAssertEqual(canonical.state, "product_spark_intro")

        app.terminate()
        app.launch()
        waitForSessionPhase("verified", timeout: 30)
        waitForOnboardingAnchor(
            "onboarding.state",
            value: "product_spark_intro",
            timeout: 30
        )
        waitForOnboardingAnchor(
            "onboarding.session.id",
            value: started.sessionID,
            timeout: 10
        )
        waitFor("onboarding.tip.flow-spark", timeout: 15)
        captureVisual("onboarding-v1-resumed")

        let expectation = try JSONEncoder().encode([
            "actor_id": smoke.actorId, "session_id": started.sessionID,
            "note_id": cardID, "body": signal + suffix
        ])
        let evidence = XCTAttachment(data: expectation, uniformTypeIdentifier: "public.json")
        evidence.name = "first-note-guide-expectation"
        evidence.lifetime = .keepAlways
        add(evidence)
    }

    func testCancellingOnboardingNoteKeepsLibraryStep() throws {
        let smoke = try requireFreshSmokeSession()
        _ = try restartSmokeOnboarding(token: smoke.token, flowVersion: 1)

        seedAppSession(smoke)
        app.launchEnvironment["CHORAI_UI_TEST_ONBOARDING"] = "1"
        launchAuthenticatedApp()

        waitForSessionPhase("verified", timeout: 30)
        waitForOnboardingAnchor("onboarding.state", value: "elicit_signal")
        waitFor("screen.home.content", timeout: 30)
        tap("note.create")
        waitFor("cardEditorContent", timeout: 15)
        closeNewNoteEditor()

        waitForOnboardingAnchor("onboarding.state", value: "elicit_signal")
        waitFor("screen.home.content", timeout: 15)
        XCTAssertFalse(exists("onboarding.tip.library", timeout: 2))
    }

    func testCanonicalOnboardingCompletesRealGoFirstLoop() throws {
        let deliberateSparkResumeMismatch =
            "ast_deliberate_resume_mismatch"
        let smoke = try requireFreshSmokeSession()
        let started = try restartSmokeOnboarding(
            token: smoke.token,
            flowVersion: 1
        )
        XCTAssertEqual(started.state, "elicit_signal")

        seedAppSession(smoke)
        app.launchEnvironment["CHORAI_UI_TEST_ONBOARDING"] = "1"
        app.launchEnvironment[
            "CHORAI_UI_TEST_SPARK_SESSION_SCOPE"
        ] = sparkSessionScope
        app.launchEnvironment[
            "CHORAI_UI_TEST_MERGE_SESSION_SCOPE"
        ] = sparkSessionScope
        app.launchEnvironment[
            "CHORAI_UI_TEST_ONBOARDING_SPARK_RESUME_PROPOSED_CARD_ID"
        ] = deliberateSparkResumeMismatch
        launchAuthenticatedApp()

        var serverNoteID: String?
        var savedSparkCardID: String?
        var committedCardID: String?
        defer {
            if let committedCardID {
                deleteSmokeCard(id: committedCardID, token: smoke.token)
            }
            if let savedSparkCardID {
                deleteFavorite(id: savedSparkCardID, token: smoke.token)
            }
            if let serverNoteID {
                deleteSmokeCard(id: serverNoteID, token: smoke.token)
            }
        }

        waitForSessionPhase("verified", timeout: 30)
        waitForOnboardingAnchor("onboarding.state", value: "elicit_signal")
        waitFor("screen.home.content", timeout: 30)
        waitFor("onboarding.tip.library", timeout: 15)
        let signal = "iOS complete loop \(Int(Date().timeIntervalSince1970))"
        tap("note.create")
        typeInCardEditorBody(signal)
        finishOnboardingNote()
        let localNoteID = waitFor("note.created-card-id", timeout: 30).label
        XCTAssertTrue(localNoteID.hasPrefix("local-note:"))
        let notes = waitForSmokeCards(search: signal, token: smoke.token) { cards in
            cards.contains { $0.content.contains(signal) }
        }.filter { $0.content.contains(signal) }
        XCTAssertEqual(notes.count, 1)
        serverNoteID = try XCTUnwrap(notes.first?.id)

        waitFor("screen.flow.content", timeout: 30)
        waitForOnboardingAnchor(
            "onboarding.state",
            value: "product_explore_card",
            timeout: 30
        )
        let firstFlowCardID = waitFor("flow.visible-card.id", timeout: 30)
            .label
            .trimmingCharacters(in: .whitespacesAndNewlines)
        waitFor("onboarding.tip.flow-card", timeout: 15)
        waitFor("flow.card.\(firstFlowCardID)").swipeLeft()
        waitForMissing("onboarding.tip.flow-card", timeout: 15)
        waitForOnboardingAnchor(
            "onboarding.state",
            value: "product_spark_intro",
            timeout: 30
        )
        waitFor("onboarding.tip.flow-spark", timeout: 15)

        let sparkSourceID = waitFor("flow.visible-card.id", timeout: 30)
            .label
            .trimmingCharacters(in: .whitespacesAndNewlines)
        openFlowSparkWithResults(startingCardID: sparkSourceID)
        waitForMissing("onboarding.tip.flow-spark", timeout: 15)
        waitForSmokeOnboardingState(
            "product_save_material",
            token: smoke.token,
            timeout: 30
        )
        let sparkResultID = waitFor(
            "spark.visible-card.id",
            timeout: 30
        ).label.trimmingCharacters(in: .whitespacesAndNewlines)
        deleteFavorite(id: sparkResultID, token: smoke.token)
        savedSparkCardID = sparkResultID
        let mergeSearchQuery = mergeCandidateSearchQuery(
            for: try fetchSmokeCard(id: sparkResultID, token: smoke.token)
        )

        app.terminate()
        app.launch()
        waitForSessionPhase("verified", timeout: 30)
        waitForOnboardingAnchor(
            "onboarding.state",
            value: "product_save_material",
            timeout: 30
        )
        waitFor("screen.flow.content", timeout: 30)
        waitFor("onboarding.tip.spark-resume", timeout: 15)
        XCTAssertNotEqual(deliberateSparkResumeMismatch, sparkSourceID)
        tap("onboarding.spark.resume.test-hook")
        XCTAssertEqual(
            waitFor("spark.source.card-id", timeout: 30).label
                .trimmingCharacters(in: .whitespacesAndNewlines),
            sparkSourceID,
            "Resume must reopen the persisted Spark root, not the new Flow card"
        )
        XCTAssertEqual(
            waitFor("spark.visible-card.id", timeout: 30).label
                .trimmingCharacters(in: .whitespacesAndNewlines),
            sparkResultID,
            "Relaunch must restore the same Spark result before the save step"
        )
        waitFor("onboarding.tip.spark-favorite", timeout: 15)
        captureVisual("onboarding-spark-save")
        waitForButton("spark.favorite.\(sparkResultID)").tap()
        waitForMissing("onboarding.tip.spark-favorite", timeout: 15)
        waitForAssetStatus(
            kind: "favorites",
            id: sparkResultID,
            token: smoke.token,
            expected: true
        )

        waitForSmokeOnboardingState(
            "product_merge_intro",
            token: smoke.token,
            timeout: 30
        )
        waitFor("screen.home.content", timeout: 30)
        waitForOnboardingAnchor(
            "onboarding.state",
            value: "product_merge_intro",
            timeout: 30
        )
        captureVisual("onboarding-library-merge-intro")

        waitFor("card.home.\(localNoteID)", timeout: 30)
        waitFor("onboarding.tip.library-merge-entry", timeout: 15)
        tap("home.card.menu.\(localNoteID)")
        waitForMissing("onboarding.tip.library-merge-entry", timeout: 15)
        tap("popup-menu.item.edit")
        waitFor("cardEditorContent", timeout: 20)
        openEditorCardActions()
        waitForEditorCardAction("cardEditorActionMerge").tap()
        waitFor("screen.merge.loaded", timeout: 30)
        waitForMergeCardsLoaded()
        let mergeSearchInput = waitForMergeSelectionReady(timeout: 45)
        mergeSearchInput.tap()
        mergeSearchInput.typeText(mergeSearchQuery)
        waitFor("merge.card.\(sparkResultID)", timeout: 30)
        dismissKeyboard()
        tap("merge.card.\(sparkResultID)")
        waitFor("onboarding.tip.merge", timeout: 15)
        tap("merge.action")
        waitForMissing("onboarding.tip.merge", timeout: 15)

        waitForSmokeOnboardingState(
            "product_merge_preview",
            token: smoke.token,
            timeout: 30
        )
        waitForMergeArtifactReady(timeout: 180)
        RunLoop.current.run(until: Date().addingTimeInterval(0.35))
        captureVisual("onboarding-merge-preview")
        tap("merge.commit")

        waitForMissing("screen.merge.loaded", timeout: 20)
        waitFor("screen.home.content", timeout: 30)
        committedCardID = waitFor("merge.committed-card-id", timeout: 30)
            .label
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertNotEqual(committedCardID, serverNoteID)
        waitForOnboardingAnchor(
            "onboarding.phase",
            value: "completed",
            timeout: 90
        )
        captureVisual("onboarding-first-loop-complete")
        XCTAssertFalse(
            exists("screen.flow.content", timeout: 1),
            "Closing a Library-owned Merge must reveal Library"
        )
        XCTAssertFalse(
            exists("cardEditorContent", timeout: 1),
            "Guided Merge must also close its owning Card Editor"
        )

        let status = try fetchSmokeOnboardingStatus(token: smoke.token)
        XCTAssertTrue(status.completed)
        XCTAssertFalse(status.needsOnboarding)
        XCTAssertEqual(status.latestSessionID, started.sessionID)
        XCTAssertNil(status.activeSessionID)
    }

    func testActiveWebV2OnboardingContinuesOnlyAfterUserChoice() throws {
        let smoke = try requireFreshSmokeSession()
        let started = try restartSmokeOnboarding(
            token: smoke.token,
            flowVersion: 2
        )
        XCTAssertEqual(started.flowVersion, 2)

        seedAppSession(smoke)
        app.launchEnvironment["CHORAI_UI_TEST_ONBOARDING"] = "1"
        launchAuthenticatedApp()

        waitForSessionPhase("verified", timeout: 30)
        waitForOnboardingAnchor(
            "onboarding.phase",
            value: "active",
            timeout: 30
        )
        waitForOnboardingAnchor(
            "onboarding.session.id",
            value: started.sessionID,
            timeout: 10
        )
        XCTAssertFalse(exists("record.open", timeout: 2))
        XCTAssertFalse(exists("onboarding.guide", timeout: 2))
        for tip in [
            "onboarding.tip.library",
            "onboarding.tip.flow-card",
            "onboarding.tip.flow-spark",
            "onboarding.tip.spark-resume",
            "onboarding.tip.spark-favorite",
            "onboarding.tip.library-merge-entry",
            "onboarding.tip.merge",
            "onboarding.tip.merge-resume",
        ] {
            XCTAssertFalse(exists(tip, timeout: 0.2), "Unexpected v1 tip: \(tip)")
        }

        let unchanged = try fetchCurrentSmokeOnboarding(token: smoke.token)
        XCTAssertEqual(unchanged.sessionID, started.sessionID)
        XCTAssertEqual(unchanged.flowVersion, 2)
        XCTAssertEqual(unchanged.state, started.state)
        XCTAssertEqual(unchanged.status, "active")
        tap("onboarding.choice.begin")
        waitForOnboardingAnchor("onboarding.state", value: "opening_domains", timeout: 15)
        tap("onboarding.interests.skip")
        waitForOnboardingAnchor("onboarding.state", value: "explore_card_intro", timeout: 15)
        XCTAssertEqual(try fetchCurrentSmokeOnboarding(token: smoke.token).sessionID, started.sessionID)
    }

    func testSettingsPersonalDataSaveUpdatesGoProfileMe() throws {
        let session = try requireSmokeSession()

        let originalProfile = try fetchCurrentSmokeProfile(token: session.token)
        let uniqueSuffix = Int(Date().timeIntervalSince1970)
        let updatedBio = "iOS profile UI smoke \(uniqueSuffix)"
        let updatedCity = "Shanghai UI \(uniqueSuffix)"

        defer {
            try? updateCurrentSmokeProfile(
                token: session.token,
                username: originalProfile.username,
                avatarURL: originalProfile.avatarURL,
                bio: originalProfile.bio,
                city: originalProfile.city,
                birthday: originalProfile.birthday
            )
        }

        try updateCurrentSmokeProfile(
            token: session.token,
            username: originalProfile.username,
            avatarURL: originalProfile.avatarURL,
            bio: "",
            city: "",
            birthday: originalProfile.birthday
        )
        waitForCurrentSmokeProfile(token: session.token, bio: "", city: "")

        launchLiveProfileSettingsFixture(session: session)

        waitFor("screen.edit-profile.loaded", timeout: 20)
        let loadedProfileId = waitFor("edit-profile.profile-id", timeout: 20)
            .label
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(loadedProfileId, session.actorId)
        replaceText("edit-profile.bio", with: updatedBio)
        replaceText("edit-profile.location", with: updatedCity)
        dismissKeyboard()
        tapEditProfileSave()

        waitForCurrentSmokeProfile(token: session.token, bio: updatedBio, city: updatedCity)
    }

    func testSettingsAvatarPickerUploadsGoProfileAvatar() throws {
        let session = try requireSmokeSession()

        let originalProfile = try fetchCurrentSmokeProfile(token: session.token)
        defer {
            try? updateCurrentSmokeProfile(
                token: session.token,
                username: originalProfile.username,
                avatarURL: originalProfile.avatarURL,
                bio: originalProfile.bio,
                city: originalProfile.city,
                birthday: originalProfile.birthday
            )
        }

        launchLiveProfileSettingsFixture(session: session)

        waitFor("screen.edit-profile.loaded", timeout: 20)
        let loadedProfileId = waitFor("edit-profile.profile-id", timeout: 20)
            .label
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(loadedProfileId, session.actorId)

        tap("edit-profile.avatar")
        try selectFirstPhotoFromImagePicker()
        tapEditProfileSave()

        let updatedProfile = waitForCurrentSmokeProfileAvatarChanged(
            token: session.token,
            previousAvatarURL: originalProfile.avatarURL
        )
        XCTAssertFalse(updatedProfile.avatarURL.isEmpty)
    }

    func testSettingsBackgroundSaveUploadsGoProfileBackground() throws {
        let session = try requireSmokeSession()

        let originalProfile = try fetchCurrentSmokeProfile(token: session.token)
        guard !originalProfile.backgroundURL.isEmpty else {
            throw XCTSkip(
                "Pre-provision the smoke profile with a reusable background before running this mutating test"
            )
        }
        defer {
            try? updateCurrentSmokeProfile(
                token: session.token,
                username: originalProfile.username,
                avatarURL: originalProfile.avatarURL,
                bio: originalProfile.bio,
                city: originalProfile.city,
                birthday: originalProfile.birthday,
                backgroundURL: originalProfile.backgroundURL
            )
        }

        launchLiveProfileSettingsFixture(session: session)

        waitFor("screen.edit-profile.loaded", timeout: 20)
        waitForLabel(
            "edit-profile.profile-id",
            expected: session.actorId,
            timeout: 20
        )
        waitForLabel(
            "edit-profile.background",
            expected: "Change background photo",
            timeout: 20
        )
        tap("edit-profile.background-smoke-stage")
        waitForLabel(
            "edit-profile.background-upload-status",
            expected: "staged"
        )
        tapEditProfileSave()

        let updatedProfile = waitForCurrentSmokeProfileBackgroundChanged(
            token: session.token,
            previousBackgroundURL: originalProfile.backgroundURL
        )
        XCTAssertFalse(updatedProfile.backgroundURL.isEmpty)
    }

    func testSettingsAvatarSmokeUploadUpdatesGoProfileAvatar() throws {
        let session = try requireSmokeSession()

        let originalProfile = try fetchCurrentSmokeProfile(token: session.token)
        defer {
            try? updateCurrentSmokeProfile(
                token: session.token,
                username: originalProfile.username,
                avatarURL: originalProfile.avatarURL,
                bio: originalProfile.bio,
                city: originalProfile.city,
                birthday: originalProfile.birthday
            )
        }

        launchLiveProfileSettingsFixture(session: session)

        waitFor("screen.edit-profile.loaded", timeout: 20)
        let loadedProfileId = waitFor("edit-profile.profile-id", timeout: 20)
            .label
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(loadedProfileId, session.actorId)

        tap("edit-profile.avatar-smoke-upload")
        waitForEditProfileAvatarUploadStatus("success", timeout: 45)

        let updatedProfile = waitForCurrentSmokeProfileAvatarChanged(
            token: session.token,
            previousAvatarURL: originalProfile.avatarURL
        )
        XCTAssertFalse(updatedProfile.avatarURL.isEmpty)
    }

    func testNotificationDetailMarksUnreadGoNotificationRead() throws {
        let session = try requireSmokeSession()
        seedAppSession(session)

        let notificationId = try requireSmokeNotificationId()

        guard let initialReadState = try fetchNotificationReadState(notificationId: notificationId, token: session.token) else {
            throw XCTSkip("Smoke notification \(notificationId) is not present in local Go notification inbox")
        }
        guard initialReadState == false else {
            throw XCTSkip("Smoke notification \(notificationId) is already read; reset it before running the mark-read UI smoke")
        }

        launchAuthenticatedApp()

        waitFor("tab.flow")
        waitFor("screen.flow.content", timeout: 20)
        tap("side-menu.open")
        tap("side-menu.notification")

        waitFor("notification.list.loaded", timeout: 30)
        waitFor("notification.unread-dot.\(notificationId)", timeout: 10)
        tap("notification.row.\(notificationId)")

        waitFor("notification.detail.loaded", timeout: 20)
        waitForStaticText("iOS notification UI smoke \(notificationId)", timeout: 10)

        waitForNotificationReadState(notificationId: notificationId, token: session.token, expected: true)

        app.coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: 0.09)).tap()
        waitFor("notification.list.loaded", timeout: 20)
        waitForMissing("notification.unread-dot.\(notificationId)", timeout: 10)
    }

    func testFollowNotificationOpensSourceProfileAndPersistsRead() throws {
        let recipient = try requireSmokeSession()
        let source = try requireSecondarySmokeSession()
        try? setSmokeFollowing(actorID: recipient.actorId, token: source.token, following: false)
        defer {
            try? setSmokeFollowing(actorID: recipient.actorId, token: source.token, following: false)
        }
        let existing = try notificationIDs(
            sourceType: "FOLLOW",
            targetID: source.actorId,
            token: recipient.token
        )
        try setSmokeFollowing(actorID: recipient.actorId, token: source.token, following: true)
        let notification = try waitForSmokeNotification(
            sourceType: "FOLLOW",
            targetID: source.actorId,
            excluding: existing,
            token: recipient.token
        )

        seedAppSession(recipient)
        openNotificationInbox(notificationID: notification.notificationId)
        captureVisual("notification-follow-unread")
        tap("notification.row.\(notification.notificationId)")

        waitFor("screen.user-profile", timeout: 30)
        XCTAssertEqual(
            waitFor("user-profile.actor-id").label
                .trimmingCharacters(in: .whitespacesAndNewlines),
            source.actorId
        )
        captureVisual("notification-follow-source-profile")
        waitForNotificationReadState(
            notificationId: notification.notificationId,
            token: recipient.token,
            expected: true
        )
        XCTAssertFalse(app.alerts.firstMatch.exists)
    }

    func testLikeNotificationOpensCanonicalCard() throws {
        let recipient = try requireSmokeSession()
        let source = try requireSecondarySmokeSession()
        let cardID = try createPublicSmokeCard(
            token: recipient.token,
            searchToken: "notification-like-\(Int(Date().timeIntervalSince1970))"
        )
        try? setSmokeLikeStatus(false, id: cardID, token: source.token)
        defer {
            try? setSmokeLikeStatus(false, id: cardID, token: source.token)
            deleteSmokeCard(id: cardID, token: recipient.token)
        }
        let existing = try notificationIDs(
            sourceType: "LIKE",
            targetID: cardID,
            token: recipient.token
        )
        try setSmokeLikeStatus(true, id: cardID, token: source.token)
        let notification = try waitForSmokeNotification(
            sourceType: "LIKE",
            targetID: cardID,
            excluding: existing,
            token: recipient.token
        )

        seedAppSession(recipient)
        openNotificationInbox(notificationID: notification.notificationId)
        tap("notification.row.\(notification.notificationId)")

        waitFor("screen.detail.loaded", timeout: 30)
        XCTAssertEqual(
            waitFor("screen.detail.card-id").label
                .trimmingCharacters(in: .whitespacesAndNewlines),
            cardID
        )
        captureVisual("notification-like-canonical-card")
        waitForNotificationReadState(
            notificationId: notification.notificationId,
            token: recipient.token,
            expected: true
        )
        XCTAssertFalse(app.alerts.firstMatch.exists)
    }

    func testCommentNotificationOpensCanonicalCard() throws {
        let recipient = try requireSmokeSession()
        let source = try requireSecondarySmokeSession()
        let cardID = try createPublicSmokeCard(
            token: recipient.token,
            searchToken: "notification-comment-\(Int(Date().timeIntervalSince1970))"
        )
        defer { deleteSmokeCard(id: cardID, token: recipient.token) }
        let existing = try notificationIDs(
            sourceType: "COMMENT",
            targetID: cardID,
            token: recipient.token
        )
        try createSmokeComment(
            cardID: cardID,
            body: "Notification comment \(UUID().uuidString)",
            token: source.token
        )
        let notification = try waitForSmokeNotification(
            sourceType: "COMMENT",
            targetID: cardID,
            excluding: existing,
            token: recipient.token
        )

        seedAppSession(recipient)
        openNotificationInbox(notificationID: notification.notificationId)
        tap("notification.row.\(notification.notificationId)")

        waitFor("screen.detail.loaded", timeout: 30)
        XCTAssertEqual(
            waitFor("screen.detail.card-id").label
                .trimmingCharacters(in: .whitespacesAndNewlines),
            cardID
        )
        captureVisual("notification-comment-canonical-card")
        waitForNotificationReadState(
            notificationId: notification.notificationId,
            token: recipient.token,
            expected: true
        )
        XCTAssertFalse(app.alerts.firstMatch.exists)
    }

    func testNotificationReadAllAndUnreadFilterStayCanonical() throws {
        let recipient = try requireSmokeSession()
        let source = try requireSecondarySmokeSession()
        try? setSmokeFollowing(actorID: recipient.actorId, token: source.token, following: false)
        let before = try notificationIDs(
            sourceType: "FOLLOW",
            targetID: source.actorId,
            token: recipient.token
        )
        try setSmokeFollowing(actorID: recipient.actorId, token: source.token, following: true)
        defer {
            try? setSmokeFollowing(actorID: recipient.actorId, token: source.token, following: false)
        }
        let notification = try waitForSmokeNotification(
            sourceType: "FOLLOW",
            targetID: source.actorId,
            excluding: before,
            token: recipient.token
        )

        seedAppSession(recipient)
        launchAuthenticatedApp()
        tap("side-menu.open")
        waitFor("side-menu.notification-unread", timeout: 30)
        captureVisual("notification-side-menu-unread-dot")
        tap("side-menu.notification")
        waitFor("notification.row.\(notification.notificationId)", timeout: 30)
        captureVisual("notification-read-all-before")
        app.buttons["Notification filters"].tap()
        app.buttons["Read All"].tap()
        waitForNotificationReadState(
            notificationId: notification.notificationId,
            token: recipient.token,
            expected: true
        )
        tap("notification.filter.unread")
        waitForMissing("notification.row.\(notification.notificationId)", timeout: 15)
        captureVisual("notification-read-all-filtered")
        XCTAssertFalse(app.alerts.firstMatch.exists)
    }

    func testNotificationMutationFailureRemainsInlineAndRestoresUnread() throws {
        let recipient = try requireFreshSmokeSession()
        let source = try requireSecondarySmokeSession()
        try? setSmokeFollowing(actorID: recipient.actorId, token: source.token, following: false)
        let before = try notificationIDs(
            sourceType: "FOLLOW",
            targetID: source.actorId,
            token: recipient.token
        )
        try setSmokeFollowing(actorID: recipient.actorId, token: source.token, following: true)
        defer {
            try? setSmokeFollowing(actorID: recipient.actorId, token: source.token, following: false)
        }
        let notification = try waitForSmokeNotification(
            sourceType: "FOLLOW",
            targetID: source.actorId,
            excluding: before,
            token: recipient.token
        )

        seedAppSession(recipient)
        openNotificationInbox(notificationID: notification.notificationId)
        try revokeSmokeSession(token: recipient.token)
        tap("notification.row.\(notification.notificationId)")
        XCTAssertTrue(
            app.staticTexts["Couldn’t update notification. Try again."]
                .waitForExistence(timeout: 20)
        )
        waitFor("screen.notification-inbox")
        captureVisual("notification-inline-mutation-failure")
        XCTAssertFalse(app.alerts.firstMatch.exists)

        let password = ProcessInfo.processInfo.environment[
            "CHORAI_UI_TEST_PASSWORD"
        ] ?? "Password123"
        let renewed = recipient.email.isEmpty
            ? fetchLocalPhoneSmokeSession(
                phone: ProcessInfo.processInfo.environment[
                    "CHORAI_UI_TEST_DISPOSABLE_PHONE"
                ]
            )
            : fetchSmokeSession(email: recipient.email, password: password)
        guard let renewed else {
            XCTFail("Unable to re-authenticate notification recipient")
            return
        }
        Self.cachedSmokeSession = renewed
        waitForNotificationReadState(
            notificationId: notification.notificationId,
            token: renewed.token,
            expected: false
        )
    }

    func testLegacyNotificationUsesDetailFallback() throws {
        let recipient = try requireSmokeSession()
        let notificationID = try requireSmokeNotificationId()
        guard try fetchNotificationReadState(
            notificationId: notificationID,
            token: recipient.token
        ) == false else {
            XCTFail("Legacy notification fixture must start unread")
            return
        }

        seedAppSession(recipient)
        openNotificationInbox(notificationID: notificationID)
        app.buttons["Notification filters"].tap()
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.62, dy: 0.16))
            .press(
                forDuration: 0.1,
                thenDragTo: app.coordinate(
                    withNormalizedOffset: CGVector(dx: 0.22, dy: 0.16)
                )
            )
        tap("notification.filter.system")
        tap("notification.row.\(notificationID)")
        waitFor("notification.detail.loaded", timeout: 20)
        waitForStaticText("Legacy notification fixture", timeout: 10)
        captureVisual("notification-legacy-detail")
        waitForNotificationReadState(
            notificationId: notificationID,
            token: recipient.token,
            expected: true
        )
        XCTAssertFalse(app.alerts.firstMatch.exists)
    }

    func testExploreRecommendedCardOpensGoDetailRoute() throws {
        app.launchArguments.append("--ui-test-open-recommended-detail")
        launchAuthenticatedApp()

        waitFor("screen.detail.loaded", timeout: 30)
    }

    func testReopeningDetailShowsThePreviousReadDuringRefresh() {
        app.launchArguments += ["--dev-preview", "--ui-test-card-reopen"]
        app.launch()
        tap("fixture.detail.open")
        waitFor("screen.detail.loaded")
        app.navigationBars.buttons.firstMatch.tap()
        tap("fixture.detail.open")
        waitFor("screen.detail.refreshing")
        XCTAssertTrue(exists("detail.reader.document", timeout: 1))
        XCTAssertFalse(app.descendants(matching: .any)["screen.detail.loading"].exists)
    }

    func testSharedCardReadAndDiscoveryTransportContract() {
        app.launchArguments += ["--dev-preview", "--ui-test-community-card-reads"]
        app.launch()
        let result = app.staticTexts["fixture.community-card-reads.result"]
        XCTAssertTrue(result.waitForExistence(timeout: 10))
        let finished = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label != %@", "Running"), object: result)
        XCTAssertEqual(XCTWaiter.wait(for: [finished], timeout: 15), .completed)
        XCTAssertEqual(result.label, "Passed")
    }

    func testReopeningCommentsShowsThePageBeforeTheDelayedReply() {
        app.launchArguments += ["--dev-preview", "--ui-test-card-reopen"]
        app.launch()
        tap("fixture.detail.open")
        waitFor("screen.detail.loaded")
        let openComments = app.buttons["detail.comment.open"]
        for _ in 0..<7 where !openComments.isHittable || openComments.frame.maxY > app.frame.maxY - 100 {
            app.swipeUp()
        }
        openComments.tap()
        waitFor("comment.content.preview-reply")
        app.buttons["comment.close"].tap()
        let closed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: app.buttons["comment.close"])
        XCTAssertEqual(XCTWaiter.wait(for: [closed], timeout: 5), .completed)
        openComments.tap()
        XCTAssertTrue(exists("comment.content.preview-reply", timeout: 1), "The fixture delays the comment response for three seconds")
    }

    func testFlowSwipesBrowseWithoutWritesAndOnlyExplicitButtonsSendRequests() {
        app.launchArguments += ["--dev-preview", "--ui-test-card-engagement"]
        app.launch()
        let first = "preview-field-note"
        let second = "preview-field-note-1"
        let third = "preview-field-note-2"
        let writes = waitFor("fixture.flow.writeCount")
        waitFor("flow.card.\(first)").swipeRight()
        waitFor("flow.card.\(second)").swipeLeft()
        waitFor("flow.card.\(third)")
        XCTAssertEqual(writes.label, "0")
        let like = waitForButton("flow.like.\(third)")
        like.tap()
        XCTAssertEqual(like.value as? String, "true")
        waitFor("flow.like.error.\(third)")
        XCTAssertEqual(like.value as? String, "false")
        XCTAssertEqual(writes.label, "1")
        let bookmark = waitForButton("flow.favorite.\(third)")
        bookmark.tap()
        XCTAssertEqual(bookmark.value as? String, "true")
        waitFor("flow.favorite.error")
        XCTAssertEqual(bookmark.value as? String, "false")
        XCTAssertEqual(writes.label, "2")
    }

    func testExploreVisibleRecommendedCardTapOpensGoDetailRoute() throws {
        launchAuthenticatedApp()

        waitFor("tab.flow")
        waitFor("screen.flow.content", timeout: 20)

        let visibleCardId = waitFor("explore.visible-card.id", timeout: 30)
            .label
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertFalse(visibleCardId.isEmpty, "Visible recommended card id is empty")

        waitFor("flow.card.\(visibleCardId)").tap()

        waitFor("screen.detail.loaded", timeout: 30)
        let detailCardId = waitFor("screen.detail.card-id", timeout: 10)
            .label
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(detailCardId, visibleCardId)
    }

    func testFlowSwipingEitherDirectionPreservesFavoriteAndLikeStatus() throws {
        let session = try requireSmokeSession()
        seedAppSession(session)
        launchAuthenticatedApp()
        waitFor("screen.flow.content", timeout: 20)

        let swipes: [(XCUIElement) -> Void] = [{ $0.swipeLeft() }, { $0.swipeRight() }]
        for swipe in swipes {
            let cardID = flowVisibleCardID()
            let saved = try fetchAssetStatus(kind: "favorites", id: cardID, token: session.token)
            let liked = try fetchAssetStatus(kind: "likes", id: cardID, token: session.token)
            swipe(waitFor("flow.card.\(cardID)"))
            XCTAssertNotEqual(waitForDifferentVisibleFlowCard(from: cardID), cardID)
            XCTAssertEqual(try fetchAssetStatus(kind: "favorites", id: cardID, token: session.token), saved)
            XCTAssertEqual(try fetchAssetStatus(kind: "likes", id: cardID, token: session.token), liked)
        }
    }

    func testFlowGlassDeckRendersReusableRelativeAvatarAndThreeCardStack() throws {
        let session = try requireSmokeSession()
        seedAppSession(session)

        let originalProfile = try fetchCurrentSmokeProfile(token: session.token)
        let relativeAvatarURL = try reusableRelativeAvatarURL(
            from: originalProfile.avatarURL
        )
        XCTAssertTrue(
            relativeAvatarURL.hasPrefix("/")
                && !relativeAvatarURL.hasPrefix("//"),
            "The pre-provisioned fixture must use a backend-relative avatar URL"
        )

        let runID = Int(Date().timeIntervalSince1970)
        var cardIDs: [String] = []
        for index in 0..<3 {
            let cardID = try createPublicSmokeCard(
                token: session.token,
                searchToken: "flow-glass-\(runID)-\(index)"
            )
            cardIDs.append(cardID)
            addTeardownBlock { [self] in
                try permanentlyCleanUpFlowFixtureCard(
                    id: cardID,
                    token: session.token
                )
            }
        }
        let route = waitForRecommendedSmokeCardRoute(
            cardIDs: cardIDs,
            token: session.token,
            timeout: 45
        )

        launchAuthenticatedApp()
        waitFor("screen.flow.content", timeout: 30)

        var visibleCardID = flowVisibleCardID()
        for _ in 0..<50 where visibleCardID != route.targetCardID {
            waitFor("flow.card.\(visibleCardID)").swipeLeft()
            visibleCardID = waitForDifferentVisibleFlowCard(from: visibleCardID)
        }
        XCTAssertEqual(
            visibleCardID,
            route.targetCardID,
            "Flow must navigate to the ranked authored card within 50 cards"
        )
        XCTAssertTrue(
            cardIDs.contains(visibleCardID),
            "A fresh authored card must be foreground so its pre-provisioned relative avatar is visible"
        )
        captureVisual("flow-glass-avatar-stack")

        waitFor("flow.card.\(visibleCardID)").swipeLeft()
        XCTAssertNotEqual(
            waitForDifferentVisibleFlowCard(from: visibleCardID),
            visibleCardID
        )
    }

    func testFlowFavoriteIconActivatesWithoutAdvancingCard() throws {
        let session = try requireSmokeSession()
        seedAppSession(session)
        launchAuthenticatedApp()

        waitFor("tab.flow")
        waitFor("screen.flow.content", timeout: 20)

        let cardID = try waitForUnfavoritedFlowCard(token: session.token)
        defer {
            clearFavoriteLikeState(id: cardID, token: session.token)
        }

        let favorite = waitForButton("flow.favorite.\(cardID)", timeout: 30)
        let like = waitForButton("flow.like.\(cardID)", timeout: 30)
        let comment = waitForButton("flow.comment.\(cardID)", timeout: 30)
        let spark = waitForButton("flow.spark.\(cardID)", timeout: 30)

        XCTAssertFalse(
            app.buttons["flow.skip.\(cardID)"].exists,
            "Flow dismissal should be swipe-only"
        )
        XCTAssertLessThan(favorite.frame.midX, like.frame.midX)
        XCTAssertLessThan(like.frame.midX, comment.frame.midX)
        XCTAssertLessThan(
            spark.frame.midY,
            favorite.frame.midY,
            "Spark should live in the card header above the engagement footer"
        )

        favorite.tap()
        waitForAssetStatus(
            kind: "favorites",
            id: cardID,
            token: session.token,
            expected: true
        )
        waitForAccessibilityValue("flow.favorite.\(cardID)", expected: "true")
        XCTAssertEqual(flowVisibleCardID(), cardID, "Favorite tap must keep the current card visible")
        captureVisual("flow-compact-icon-chrome")

        waitFor("flow.card.\(cardID)").swipeLeft()
        XCTAssertNotEqual(waitForDifferentVisibleFlowCard(from: cardID), cardID)
    }

    func testFlowLikeAndUnlikeStayOnCardAndPersistToGo() throws {
        let session = try requireSmokeSession()
        seedAppSession(session)
        let fixtureID = try createPublicSmokeCard(
            token: session.token,
            searchToken: "flow-like-\(Int(Date().timeIntervalSince1970))"
        )
        defer {
            permanentlyCleanUpSmokeCard(id: fixtureID, token: session.token)
        }
        launchAuthenticatedApp()
        waitFor("screen.flow.content", timeout: 30)

        let cardID = flowVisibleCardID()
        XCTAssertEqual(cardID, fixtureID)
        let originalLiked = try fetchAssetStatus(
            kind: "likes",
            id: cardID,
            token: session.token
        )
        let originalFavorite = try fetchAssetStatus(
            kind: "favorites",
            id: cardID,
            token: session.token
        )
        defer {
            try? setSmokeLikeStatus(
                originalLiked,
                id: cardID,
                token: session.token
            )
        }

        if originalLiked {
            tap("flow.like.\(cardID)")
            waitForAssetStatus(
                kind: "likes",
                id: cardID,
                token: session.token,
                expected: false
            )
            waitForAccessibilityValue("flow.like.\(cardID)", expected: "false")
        }

        let baselineCount = anchorLabel("flow.like.count.\(cardID)")
        let favoriteValue = accessibilityValue("flow.favorite.\(cardID)")
        let favoriteCount = anchorLabel("flow.favorite.count.\(cardID)")

        tap("flow.like.\(cardID)")
        waitForAssetStatus(
            kind: "likes",
            id: cardID,
            token: session.token,
            expected: true
        )
        waitForAccessibilityValue("flow.like.\(cardID)", expected: "true")
        XCTAssertEqual(flowVisibleCardID(), cardID)
        XCTAssertEqual(
            try fetchAssetStatus(
                kind: "favorites",
                id: cardID,
                token: session.token
            ),
            originalFavorite
        )
        XCTAssertEqual(accessibilityValue("flow.favorite.\(cardID)"), favoriteValue)
        XCTAssertEqual(anchorLabel("flow.favorite.count.\(cardID)"), favoriteCount)
        captureVisual("flow-liked-stays-on-card")

        tap("flow.like.\(cardID)")
        waitForAssetStatus(
            kind: "likes",
            id: cardID,
            token: session.token,
            expected: false
        )
        waitForAccessibilityValue("flow.like.\(cardID)", expected: "false")
        XCTAssertEqual(flowVisibleCardID(), cardID)
        XCTAssertEqual(anchorLabel("flow.like.count.\(cardID)"), baselineCount)
        XCTAssertEqual(accessibilityValue("flow.favorite.\(cardID)"), favoriteValue)
        XCTAssertEqual(anchorLabel("flow.favorite.count.\(cardID)"), favoriteCount)
        captureVisual("flow-unliked-stays-on-card")
    }

    func testFlowLikeSynchronizesWithDetail() throws {
        let session = try requireSmokeSession()
        seedAppSession(session)
        let fixtureID = try createPublicSmokeCard(
            token: session.token,
            searchToken: "flow-detail-like-\(Int(Date().timeIntervalSince1970))"
        )
        defer {
            permanentlyCleanUpSmokeCard(id: fixtureID, token: session.token)
        }
        launchAuthenticatedApp()
        waitFor("screen.flow.content", timeout: 30)

        let cardID = flowVisibleCardID()
        XCTAssertEqual(cardID, fixtureID)
        let originalLiked = try fetchAssetStatus(
            kind: "likes",
            id: cardID,
            token: session.token
        )
        defer {
            try? setSmokeLikeStatus(
                originalLiked,
                id: cardID,
                token: session.token
            )
        }
        if originalLiked {
            tap("flow.like.\(cardID)")
            waitForAssetStatus(
                kind: "likes",
                id: cardID,
                token: session.token,
                expected: false
            )
        }

        tap("flow.like.\(cardID)")
        waitForAssetStatus(
            kind: "likes",
            id: cardID,
            token: session.token,
            expected: true
        )
        tap("flow.card.\(cardID)")
        waitFor("screen.detail.loaded", timeout: 30)
        waitForAccessibilityValue("detail.like.\(cardID)", expected: "true")
        captureVisual("flow-like-synchronized-detail")

        tap("detail.like.\(cardID)")
        waitForAssetStatus(
            kind: "likes",
            id: cardID,
            token: session.token,
            expected: false
        )
        app.navigationBars["Note"].buttons.firstMatch.tap()
        waitFor("screen.flow.content", timeout: 30)
        XCTAssertEqual(flowVisibleCardID(), cardID)
        waitForAccessibilityValue("flow.like.\(cardID)", expected: "false")
    }

    func testFlowLikeSynchronizesWithProfile() throws {
        let session = try requireSmokeSession()
        seedAppSession(session)
        let fixtureID = try createPublicSmokeCard(
            token: session.token,
            searchToken: "flow-profile-like-\(Int(Date().timeIntervalSince1970))"
        )
        defer {
            clearFavoriteLikeState(id: fixtureID, token: session.token)
            permanentlyCleanUpSmokeCard(id: fixtureID, token: session.token)
        }
        launchAuthenticatedApp()
        waitFor("screen.flow.content", timeout: 30)
        XCTAssertEqual(flowVisibleCardID(), fixtureID)

        tap("flow.like.\(fixtureID)")
        waitForAssetStatus(
            kind: "likes",
            id: fixtureID,
            token: session.token,
            expected: true
        )
        let authorButton = app.buttons["Open author"]
        XCTAssertTrue(
            authorButton.waitForExistence(timeout: 15),
            "Flow author button was not available"
        )
        authorButton.tap()

        waitFor("screen.user-profile", timeout: 30)
        waitForAccessibilityValue(
            "profile.like.\(fixtureID)",
            expected: "true",
            timeout: 30
        )
        captureVisual("flow-like-synchronized-profile")
    }

    func testFlowLikeFailureKeepsCardAndFavoriteState() throws {
        let cleanupSession = try requireSmokeSession()
        let session = try requireDisposableSmokeSession()
        let fixtureID = try createPublicSmokeCard(
            token: session.token,
            searchToken: "flow-like-failure-\(Int(Date().timeIntervalSince1970))"
        )
        defer {
            permanentlyCleanUpSmokeCard(
                id: fixtureID,
                token: cleanupSession.token
            )
        }
        seedAppSession(session)
        launchAuthenticatedApp()
        waitFor("screen.flow.content", timeout: 30)

        let cardID = flowVisibleCardID()
        XCTAssertEqual(cardID, fixtureID)
        let likeValue = accessibilityValue("flow.like.\(cardID)")
        let likeCount = anchorLabel("flow.like.count.\(cardID)")
        let favoriteValue = accessibilityValue("flow.favorite.\(cardID)")
        let favoriteCount = anchorLabel("flow.favorite.count.\(cardID)")

        try revokeSmokeSession(token: session.token)
        tap("flow.like.\(cardID)")
        waitFor("flow.like.error.\(cardID)", timeout: 30)

        XCTAssertEqual(flowVisibleCardID(), cardID)
        XCTAssertEqual(accessibilityValue("flow.like.\(cardID)"), likeValue)
        XCTAssertEqual(anchorLabel("flow.like.count.\(cardID)"), likeCount)
        XCTAssertEqual(accessibilityValue("flow.favorite.\(cardID)"), favoriteValue)
        XCTAssertEqual(anchorLabel("flow.favorite.count.\(cardID)"), favoriteCount)
        captureVisual("flow-like-failure-preserves-card")
    }

    func testFlowSparkOpensGoSparkScreen() throws {
        launchAuthenticatedApp()

        waitFor("screen.flow.content", timeout: 20)
        let cardId = waitFor("flow.visible-card.id", timeout: 30)
            .label
            .trimmingCharacters(in: .whitespacesAndNewlines)

        tap("flow.spark.\(cardId)")

        waitFor("screen.spark.loaded", timeout: 60)
        let sourceCardId = waitFor("spark.source.card-id", timeout: 10)
            .label
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(sourceCardId, cardId)
    }

    func testSparkUsesAnyNonEmptyGoBucketAndLeftSwipeAdvances() throws {
        let session = try requireSmokeSession()
        let sparkCardId = sparkSeedCardID
        openSparkFromDetail(cardID: sparkCardId, session: session)

        let activityID = sparkAnchorValue("spark.activity.id")
        let page = try fetchSparkActivity(activityID: activityID, token: session.token)
        let visibleID = sparkAnchorValue("spark.visible-card.id")
        let visibleBucket = sparkAnchorValue("spark.visible-card.bucket")

        XCTAssertTrue(page.orderedAssetIDs.contains(visibleID))
        XCTAssertEqual(page.bucketByAssetID[visibleID], visibleBucket)
        guard page.orderedAssetIDs.count > 1 else {
            throw XCTSkip("Go Spark returned only one visible result")
        }

        waitFor("spark.card.\(visibleID)").swipeLeft()
        let nextID = waitForDifferentSparkCard(from: visibleID)
        XCTAssertTrue(page.orderedAssetIDs.contains(nextID))
    }

    func testSparkFavoriteButtonSavesInPlaceWithDiscoveryContext() throws {
        let session = try requireSmokeSession()
        openSparkFromDetail(cardID: sparkSeedCardID, session: session)

        let resultID = try waitForUnfavoritedSparkResult(token: session.token)
        let activityID = sparkAnchorValue("spark.activity.id")
        let rootActivityID = sparkAnchorValue("spark.root.id")
        defer { deleteFavorite(id: resultID, token: session.token) }

        let card = waitFor("spark.card.\(resultID)")
        let favorite = waitForButton("spark.favorite.\(resultID)")
        assertPrimaryControl(
            favorite,
            identifier: "spark.favorite.\(resultID)"
        )
        XCTAssertLessThan(
            favorite.frame.midX,
            card.frame.midX,
            "The explicit Spark favorite control should stay in the card footer's leading side"
        )
        XCTAssertEqual(favorite.value as? String, "false")
        favorite.tap()
        waitForAssetStatus(
            kind: "favorites",
            id: resultID,
            token: session.token,
            expected: true
        )
        XCTAssertEqual(
            try waitForDiscoveryRoot(assetID: resultID, token: session.token),
            rootActivityID
        )
        XCTAssertFalse(activityID.isEmpty)
        XCTAssertEqual(sparkAnchorValue("spark.visible-card.id"), resultID)
        XCTAssertEqual(favorite.value as? String, "true")
        XCTAssertFalse(
            exists("screen.detail.loaded", timeout: 1),
            "The explicit favorite control must not open card detail"
        )
        XCTAssertFalse(
            app.descendants(matching: .any)["spark.save.undo"].exists,
            "Favoriting in place must not create a floating undo control"
        )
    }

    func testSparkFavoriteFailureKeepsCardAndDoesNotOpenDetail() throws {
        let session = try requireSmokeSession()
        app.launchEnvironment["CHORAI_UI_TEST_SPARK_FAIL_FAVORITE"] = "1"
        openSparkFromDetail(cardID: sparkSeedCardID, session: session)

        let resultID = try waitForUnfavoritedSparkResult(token: session.token)
        defer { deleteFavorite(id: resultID, token: session.token) }

        let favorite = waitForButton("spark.favorite.\(resultID)")
        favorite.tap()
        waitFor("spark.save.failed", timeout: 20)

        XCTAssertEqual(sparkAnchorValue("spark.visible-card.id"), resultID)
        XCTAssertEqual(favorite.value as? String, "false")
        XCTAssertFalse(
            try fetchAssetStatus(
                kind: "favorites",
                id: resultID,
                token: session.token
            )
        )
        XCTAssertFalse(
            exists("screen.detail.loaded", timeout: 1),
            "A failed favorite tap must not fall through to card detail"
        )
        XCTAssertFalse(
            app.descendants(matching: .any)["spark.save.undo"].exists
        )
    }

    func testSparkRightSwipeOnlyAdvancesWithoutFavoriting() throws {
        let session = try requireSmokeSession()
        openSparkFromDetail(cardID: sparkSeedCardID, session: session)

        let resultID = try waitForUnfavoritedSparkResult(token: session.token)
        let activityID = sparkAnchorValue("spark.activity.id")
        let page = try fetchSparkActivity(
            activityID: activityID,
            token: session.token
        )
        guard Set(page.orderedAssetIDs).count > 1 else {
            throw XCTSkip("Go Spark returned only one visible result")
        }

        waitFor("spark.card.\(resultID)").swipeRight()
        let nextID = waitForDifferentSparkCard(from: resultID)

        XCTAssertNotEqual(nextID, resultID)
        XCTAssertTrue(page.orderedAssetIDs.contains(nextID))
        XCTAssertFalse(
            try fetchAssetStatus(
                kind: "favorites",
                id: resultID,
                token: session.token
            ),
            "Right swipe should only advance the Spark deck"
        )
        XCTAssertFalse(
            app.descendants(matching: .any)["spark.save.undo"].exists,
            "Advancing must not create a favorite undo overlay"
        )
    }

    func testDiscoveryPathRendersLiveGoSparkProvenance() throws {
        let session = try requireSmokeSession()
        let resultID: String
        var createdFavoriteID: String?
        defer {
            if let createdFavoriteID { deleteFavorite(id: createdFavoriteID, token: session.token) }
        }
        if let seeded = ProcessInfo.processInfo.environment["CHORAI_UI_TEST_DISCOVERY_PATH_CARD_ID"], !seeded.isEmpty {
            resultID = seeded
        } else {
            openSparkFromDetail(cardID: sparkSeedCardID, session: session)
            resultID = try waitForUnfavoritedSparkResult(token: session.token)
            createdFavoriteID = resultID
            waitForButton("spark.favorite.\(resultID)").tap()
            waitForAssetStatus(
                kind: "favorites",
                id: resultID,
                token: session.token,
                expected: true
            )
            app.terminate()
        }
        let discovery = try waitForDiscoveryPath(
            assetID: resultID,
            token: session.token
        )
        var seen = Set<String>()
        let expectedAncestors = discovery.path
            .filter { $0.assetID != resultID }
            .sorted { $0.depth > $1.depth }
            .map(\.assetID)
            .filter { seen.insert($0).inserted }
        XCTAssertFalse(expectedAncestors.isEmpty)

        seedAppSession(session)
        app.launchEnvironment["CHORAI_UI_TEST"] = "1"
        app.launchEnvironment["CHORAI_UI_TEST_DISCOVERY_PATH_CARD_ID"] = resultID
        app.launchEnvironment["CHORAI_API_BASE_URL"] =
            UITestAPIConfiguration.baseURL
        app.launchArguments.append("--ui-test-open-discovery-path")
        app.launch()

        waitFor("screen.discovery-path", timeout: 20)
        waitFor("discovery-path.collected", timeout: 30)
        XCTAssertEqual(
            waitFor("discovery-path.order", timeout: 30).label,
            expectedAncestors.joined(separator: ",")
        )
        for assetID in expectedAncestors {
            waitFor("discovery-path.ancestor.\(assetID)", timeout: 30)
        }
        XCTAssertFalse(
            app.descendants(matching: .any)["discovery-path.error"].exists
        )
    }

    func testSparkContinueButtonCreatesChildAndChainReplayRestoresParent() throws {
        let session = try requireSmokeSession()
        openSparkFromDetail(cardID: sparkSeedCardID, session: session)

        let rootActivityID = sparkAnchorValue("spark.activity.id")
        let rootID = sparkAnchorValue("spark.root.id")
        let parentVisibleID = sparkAnchorValue("spark.visible-card.id")

        waitForButton("spark.continue.\(parentVisibleID)").tap()
        let childActivityID = waitForDifferentSparkActivity(from: rootActivityID, timeout: 90)
        XCTAssertEqual(sparkAnchorValue("spark.root.id"), rootID)
        XCTAssertEqual(sparkAnchorValue("spark.parent.id"), rootActivityID)
        XCTAssertEqual(sparkAnchorValue("spark.depth"), "1")
        XCTAssertEqual(sparkAnchorValue("spark.source.card-id"), parentVisibleID)
        XCTAssertNotEqual(childActivityID, rootActivityID)

        tap("spark.chain.\(rootActivityID)")
        waitForSparkActivity(rootActivityID, timeout: 60)
        XCTAssertEqual(sparkAnchorValue("spark.visible-card.id"), parentVisibleID)
        XCTAssertEqual(sparkAnchorValue("spark.depth"), "0")
    }

    func testSparkMenuContinuesCurrentChainWithoutPushingAnotherScreen() throws {
        let session = try requireSmokeSession()
        app.launchEnvironment["CHORAI_UI_TEST_SPARK_TRIGGER_DELAY_MS"] = "2200"
        openSparkFromDetail(cardID: sparkSeedCardID, session: session)

        let rootActivityID = sparkAnchorValue("spark.activity.id")
        let rootID = sparkAnchorValue("spark.root.id")
        let parentVisibleID = sparkAnchorValue("spark.visible-card.id")

        tap("spark.menu.\(parentVisibleID)")
        tap("popup-menu.item.spark")
        waitFor("spark.chain.pending", timeout: 10)
        captureVisual("spark-menu-pending-chain")

        let childActivityID = waitForDifferentSparkActivity(
            from: rootActivityID,
            timeout: 90
        )
        XCTAssertNotEqual(childActivityID, rootActivityID)
        XCTAssertEqual(sparkAnchorValue("spark.root.id"), rootID)
        XCTAssertEqual(sparkAnchorValue("spark.parent.id"), rootActivityID)
        XCTAssertEqual(sparkAnchorValue("spark.depth"), "1")
        XCTAssertEqual(sparkAnchorValue("spark.source.card-id"), parentVisibleID)
        waitFor("spark.chain.\(rootActivityID)")
        waitFor("spark.chain.\(childActivityID)")
        captureVisual("spark-menu-child-chain")

        tap("spark.chain.\(rootActivityID)")
        waitForSparkActivity(rootActivityID, timeout: 60)
        XCTAssertEqual(sparkAnchorValue("spark.visible-card.id"), parentVisibleID)

        tap("spark.menu.\(parentVisibleID)")
        tap("popup-menu.item.spark")
        let branchPending = waitFor("spark.chain.pending", timeout: 10)
        XCTAssertEqual(branchPending.label, "Spark depth 1, loading")
        XCTAssertFalse(
            app.descendants(matching: .any)["spark.chain.\(childActivityID)"].exists,
            "A pending branch must replace, not follow, the replayed node's descendants"
        )

        let branchActivityID = waitForDifferentSparkActivity(
            from: rootActivityID,
            timeout: 90
        )
        XCTAssertNotEqual(branchActivityID, childActivityID)
        XCTAssertEqual(sparkAnchorValue("spark.root.id"), rootID)
        XCTAssertEqual(sparkAnchorValue("spark.parent.id"), rootActivityID)
        XCTAssertEqual(sparkAnchorValue("spark.depth"), "1")
        waitFor("spark.chain.\(rootActivityID)")
        waitFor("spark.chain.\(branchActivityID)")
        XCTAssertFalse(
            app.descendants(matching: .any)["spark.chain.\(childActivityID)"].exists
        )

        tap("spark.back")
        waitFor("screen.detail.loaded", timeout: 20)
        XCTAssertEqual(
            sparkAnchorValue("screen.detail.card-id"),
            sparkSeedCardID
        )
    }

    func testSparkAcknowledgedHydrationFailureRetriesSameActivityAfterRelaunch() throws {
        try assertSparkRecoveryAfterRelaunch(unknownOutcome: false)
    }

    func testSparkUnknownExecutionRestoresSameActivityAfterRelaunch() throws {
        try assertSparkRecoveryAfterRelaunch(unknownOutcome: true)
    }

    private func assertSparkRecoveryAfterRelaunch(unknownOutcome: Bool) throws {
        let environment = ProcessInfo.processInfo.environment
        let acceptanceFlag = unknownOutcome ? "CHORAI_UI_TEST_SPARK_UNKNOWN_RECOVERY" : "CHORAI_UI_TEST_SPARK_HYDRATION_RECOVERY"
        guard environment[acceptanceFlag] == "1",
              let cardID = environment["CHORAI_UI_TEST_SPARK_CARD_ID"], !cardID.isEmpty,
              let token = environment["CHORAI_UI_TEST_AUTH_TOKEN"], !token.isEmpty,
              let actorID = environment["CHORAI_UI_TEST_ACTOR_ID"], !actorID.isEmpty,
              let apiBaseURL = environment["CHORAI_API_BASE_URL"], !apiBaseURL.isEmpty else {
            throw XCTSkip("Requires an isolated ordinary-account Spark fixture and a journaled result-read failure")
        }
        let session = SmokeSession(
            token: token, actorId: actorID,
            email: environment["CHORAI_UI_TEST_EMAIL"] ?? "rc-spark@example.invalid",
            username: environment["CHORAI_UI_TEST_USERNAME"] ?? "rc-spark"
        )
        let existingScope = environment["CHORAI_UI_TEST_SPARK_EXISTING_SESSION_SCOPE"].flatMap { $0.isEmpty ? nil : $0 }
        let existingActivity = environment["CHORAI_UI_TEST_SPARK_EXISTING_ACTIVITY_ID"].flatMap { $0.isEmpty ? nil : $0 }
        XCTAssertEqual(existingScope == nil, existingActivity == nil, "Resuming requires both the original slot and authoritative expected activity")
        if existingScope != nil { XCTAssertTrue(unknownOutcome) }
        seedAppSession(session)
        app.launchEnvironment["CHORAI_UI_TEST_DETAIL_CARD_ID"] = cardID
        app.launchEnvironment["CHORAI_UI_TEST_SPARK_SESSION_SCOPE"] = existingScope ?? sparkSessionScope
        app.launchEnvironment["CHORAI_UI_TEST"] = "1"
        app.launchEnvironment["CHORAI_API_BASE_URL"] = apiBaseURL
        func openFixtureSpark() {
            waitFor("tab.flow", timeout: 30)
            tap("tab.flow")
            waitFor("screen.flow.content", timeout: 30)
            tap("explore.card-detail")
            waitFor("screen.detail.loaded", timeout: 30)
            XCTAssertEqual(sparkAnchorValue("screen.detail.card-id"), cardID)
            for identifier in ["detail.menu.open", "popup-menu.item.spark"] {
                let button = app.buttons[identifier]
                let ready = XCTNSPredicateExpectation(
                    predicate: NSPredicate { _, _ in button.exists && button.isHittable },
                    object: button
                )
                let outcome = XCTWaiter.wait(for: [ready], timeout: 10)
                if outcome != .completed {
                    captureVisual("spark-entry-not-ready")
                    let tree = XCTAttachment(string: app.debugDescription)
                    tree.name = "Spark entry accessibility tree"
                    tree.lifetime = .keepAlways
                    add(tree)
                }
                XCTAssertEqual(outcome, .completed, "Spark entry must become hittable: \(identifier)")
                button.tap()
            }
        }
        app.launch()
        waitFor("tab.flow", timeout: 30)
        openFixtureSpark()

        var acknowledgedActivityID: String?
        if existingScope == nil {
            waitFor("screen.spark.error", timeout: 90)
            if unknownOutcome {
                XCTAssertFalse(app.descendants(matching: .any)["spark.activity.id"].exists,
                    "An unknown reply cannot manufacture an acknowledged activity")
            } else {
                acknowledgedActivityID = sparkAnchorValue("spark.activity.id")
                XCTAssertFalse(acknowledgedActivityID?.isEmpty ?? true)
            }
            XCTAssertEqual(sparkAnchorValue("spark.source.card-id"), cardID)
            captureVisual(unknownOutcome ? "spark-unknown-reply-failed" : "spark-ack-result-read-failed")
            let retry = app.buttons["Retry Spark"]
            XCTAssertTrue(retry.waitForExistence(timeout: 10))
            if unknownOutcome {
                // Reopen while only the stable request identity is known.
                app.terminate()
                app.launch()
                openFixtureSpark()
            } else {
                retry.tap()
            }
        }
        waitFor("screen.spark.loaded", timeout: 90)
        let activityID = sparkAnchorValue("spark.activity.id")
        XCTAssertFalse(activityID.isEmpty)
        if let acknowledgedActivityID { XCTAssertEqual(activityID, acknowledgedActivityID) }
        if let existingActivity { XCTAssertEqual(activityID, existingActivity) }
        let visibleID = sparkAnchorValue("spark.visible-card.id")
        XCTAssertFalse(visibleID.isEmpty)
        let historyCount = try fetchSparkHistoryTotal(cardID: cardID, token: session.token)
        XCTAssertEqual(historyCount, 1)
        captureVisual(unknownOutcome ? "spark-unknown-original-results-recovered" : "spark-ack-original-results-recovered")

        app.terminate()
        app.launch()
        openFixtureSpark()
        waitFor("screen.spark.loaded", timeout: 90)
        waitFor("spark.card.\(visibleID)", timeout: 30)
        XCTAssertEqual(sparkAnchorValue("spark.activity.id"), activityID)
        XCTAssertEqual(try fetchSparkHistoryTotal(cardID: cardID, token: session.token), historyCount)
        captureVisual(unknownOutcome ? "spark-unknown-original-activity-after-relaunch" : "spark-ack-original-activity-after-relaunch")
    }

    func testSparkRelaunchRehydratesActivityWithoutNewTrigger() throws {
        let session = try requireSmokeSession()
        let cardID = sparkSeedCardID
        openSparkFromDetail(cardID: cardID, session: session)

        let activityID = sparkAnchorValue("spark.activity.id")
        let rootActivityID = sparkAnchorValue("spark.root.id")
        let depth = sparkAnchorValue("spark.depth")
        let visibleCardID = sparkAnchorValue("spark.visible-card.id")
        let historyBefore = try fetchSparkHistoryTotal(
            cardID: cardID,
            token: session.token
        )

        app.terminate()
        app.launch()
        navigateToSparkFromFlow(cardID: cardID)

        waitFor("spark.card.\(visibleCardID)", timeout: 30)

        XCTAssertEqual(sparkAnchorValue("spark.activity.id"), activityID)
        XCTAssertEqual(sparkAnchorValue("spark.root.id"), rootActivityID)
        XCTAssertEqual(sparkAnchorValue("spark.depth"), depth)
        XCTAssertEqual(sparkAnchorValue("spark.visible-card.id"), visibleCardID)
        XCTAssertEqual(
            try fetchSparkHistoryTotal(cardID: cardID, token: session.token),
            historyBefore,
            "Relaunch replay must not create another Spark activity"
        )
    }

    func testSparkContinueFailureRestoresParentCard() throws {
        let session = try requireSmokeSession()
        app.launchEnvironment["CHORAI_UI_TEST_SPARK_FAIL_CHILD_TRIGGER"] = "1"
        openSparkFromDetail(cardID: sparkSeedCardID, session: session)

        let parentActivityID = sparkAnchorValue("spark.activity.id")
        let parentVisibleID = sparkAnchorValue("spark.visible-card.id")
        waitForButton("spark.continue.\(parentVisibleID)").tap()

        waitFor("screen.spark.error", timeout: 20)
        XCTAssertEqual(sparkAnchorValue("spark.activity.id"), parentActivityID)
        XCTAssertEqual(sparkAnchorValue("spark.visible-card.id"), parentVisibleID)
        waitFor("spark.card.\(parentVisibleID)")
        XCTAssertFalse(waitFor("spark.continue.\(parentVisibleID)").isEnabled)

        tap("spark.menu.\(parentVisibleID)")
        XCTAssertFalse(waitFor("popup-menu.item.spark").isEnabled)
    }

    func testSparkResultDetailAndMenuRemainReachable() throws {
        let session = try requireSmokeSession()
        openSparkFromDetail(cardID: sparkSeedCardID, session: session)

        let visibleCardID = sparkAnchorValue("spark.visible-card.id")
        tap("spark.card.\(visibleCardID)")
        waitFor("screen.detail.loaded", timeout: 30)
        XCTAssertEqual(sparkAnchorValue("screen.detail.card-id"), visibleCardID)

        app.navigationBars["Note"].buttons.firstMatch.tap()
        waitFor("screen.spark.loaded", timeout: 20)
        tap("spark.menu.\(visibleCardID)")
        waitFor("popup-menu.item.view", timeout: 10)
    }

    func testSparkVisualEvidenceMatrix() throws {
        guard ProcessInfo.processInfo.environment[
            "CHORAI_CAPTURE_SPARK_VISUALS"
        ] == "1" else {
            throw XCTSkip("Set CHORAI_CAPTURE_SPARK_VISUALS=1 to capture evidence")
        }

        let session = try requireSmokeSession()
        let cardID = sparkSeedCardID

        prepareSparkVisualApp(
            session: session,
            cardID: cardID,
            suffix: "root-child-favorite",
            environment: ["CHORAI_UI_TEST_SPARK_TRIGGER_DELAY_MS": "1200"]
        )
        openSparkRouteFromFlow(cardID: cardID)
        waitFor("screen.spark.loading", timeout: 10)
        captureSparkVisual("initial-loading")
        waitFor("screen.spark.loaded", timeout: 90)
        captureSparkVisual("root-loaded")

        let rootActivityID = sparkAnchorValue("spark.activity.id")
        let rootVisibleID = sparkAnchorValue("spark.visible-card.id")
        waitForButton("spark.continue.\(rootVisibleID)").tap()
        waitFor("screen.spark.loading", timeout: 10)
        captureSparkVisual("child-loading")
        _ = waitForDifferentSparkActivity(from: rootActivityID, timeout: 90)
        captureSparkVisual("child-loaded")

        let favoriteID = try waitForUnfavoritedSparkResult(token: session.token)
        waitForButton("spark.favorite.\(favoriteID)").tap()
        waitForAssetStatus(
            kind: "favorites",
            id: favoriteID,
            token: session.token,
            expected: true
        )
        XCTAssertEqual(sparkAnchorValue("spark.visible-card.id"), favoriteID)
        XCTAssertFalse(
            app.descendants(matching: .any)["spark.save.undo"].exists
        )
        captureSparkVisual("favorite-success")
        deleteFavorite(id: favoriteID, token: session.token)
        waitForAssetStatus(
            kind: "favorites",
            id: favoriteID,
            token: session.token,
            expected: false
        )

        prepareSparkVisualApp(
            session: session,
            cardID: cardID,
            suffix: "error",
            environment: ["CHORAI_UI_TEST_SPARK_FAIL_CHILD_TRIGGER": "1"]
        )
        navigateToSparkFromFlow(cardID: cardID)
        let errorParentID = sparkAnchorValue("spark.visible-card.id")
        waitForButton("spark.continue.\(errorParentID)").tap()
        waitFor("screen.spark.error", timeout: 20)
        captureSparkVisual("confirmed-trigger-error")

        prepareSparkVisualApp(
            session: session,
            cardID: cardID,
            suffix: "empty",
            environment: ["CHORAI_UI_TEST_SPARK_EMPTY_ROOT": "1"]
        )
        openSparkRouteFromFlow(cardID: cardID)
        waitFor("screen.spark.empty", timeout: 30)
        captureSparkVisual("all-groups-empty")

        prepareSparkVisualApp(
            session: session,
            cardID: cardID,
            suffix: "favorite-rollback",
            environment: ["CHORAI_UI_TEST_SPARK_FAIL_FAVORITE": "1"]
        )
        navigateToSparkFromFlow(cardID: cardID)
        let rollbackID = try waitForUnfavoritedSparkResult(token: session.token)
        waitForButton("spark.favorite.\(rollbackID)").tap()
        waitFor("spark.save.failed", timeout: 20)
        XCTAssertEqual(sparkAnchorValue("spark.visible-card.id"), rollbackID)
        XCTAssertFalse(
            exists("screen.detail.loaded", timeout: 1)
        )
        XCTAssertFalse(
            app.descendants(matching: .any)["spark.save.undo"].exists
        )
        captureSparkVisual("favorite-rollback")
        deleteFavorite(id: rollbackID, token: session.token)

        prepareSparkVisualApp(
            session: session,
            cardID: cardID,
            suffix: "restored",
            environment: [:]
        )
        navigateToSparkFromFlow(cardID: cardID)
        let restoredActivityID = sparkAnchorValue("spark.activity.id")
        let restoredVisibleID = sparkAnchorValue("spark.visible-card.id")
        app.terminate()
        app.launch()
        navigateToSparkFromFlow(cardID: cardID)
        waitFor("spark.card.\(restoredVisibleID)", timeout: 30)
        XCTAssertEqual(sparkAnchorValue("spark.activity.id"), restoredActivityID)
        captureSparkVisual("restored-session")

        prepareSparkVisualApp(
            session: session,
            cardID: cardID,
            suffix: "accessibility",
            environment: ["CHORAI_UI_TEST_SPARK_ACCESSIBILITY_MODE": "1"]
        )
        navigateToSparkFromFlow(cardID: cardID)
        captureSparkVisual("accessibility-xxxl-contrast-reduced-motion")
    }

    func testLibraryPlusCreatesPrivateGoCardAndRefreshesLibrary() throws {
        let session = try requireSmokeSession()
        seedAppSession(session)
        launchAuthenticatedApp()

        tap("tab.library")
        waitFor("note.create", timeout: 15)
        let content = "Library note \(Int(Date().timeIntervalSince1970))"
        tap("note.create")
        typeInCardEditorBody(content)

        let cardId = waitFor("note.created-card-id", timeout: 30)
            .label
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertTrue(cardId.hasPrefix("local-note:"))
        waitFor("cardEditorContent")
        closeNewNoteEditor()
        let notes = waitForSmokeCards(search: content, token: session.token) { cards in
            cards.contains { $0.content.contains(content) }
        }.filter { $0.content.contains(content) }
        XCTAssertEqual(notes.count, 1)
        let serverID = try XCTUnwrap(notes.first?.id)
        defer {
            deleteSmokeCard(id: serverID, token: session.token)
        }

        let card = try fetchSmokeCard(id: serverID, token: session.token)
        XCTAssertTrue(card.content.contains(content))
        XCTAssertFalse(card.isPublic)

        waitFor("card.home.\(cardId)", timeout: 30)
    }

    func testLibraryActionBoxEditorReturnsToLibraryOrigin() throws {
        let session = try requireSmokeSession()
        seedAppSession(session)
        let suffix = "editor-return-\(Int(Date().timeIntervalSince1970))"
        let cardID = try createSmokeCard(
            token: session.token,
            searchToken: suffix,
            isPublic: false
        )
        defer {
            permanentlyCleanUpSmokeCard(id: cardID, token: session.token)
        }

        launchAuthenticatedApp()
        tap("tab.library")
        waitFor("card.home.\(cardID)", timeout: 30)
        tap("home.card.menu.\(cardID)")
        tap("popup-menu.item.edit")
        waitFor("cardEditorContent", timeout: 20)

        closeNewNoteEditor()

        waitForMissing("cardEditorContent", timeout: 20)
        waitFor("screen.home.content", timeout: 20)
        XCTAssertFalse(
            exists("screen.flow.content", timeout: 1),
            "Closing a Library-owned editor must reveal its Library origin"
        )
    }

    func testLibraryOwnedCardVisibilityAndPinMutateGoState() throws {
        let proxy = try OrdinaryGoProxy()
        defer { proxy.stop() }
        let session = try ordinarySession()
        let marker = "Steward" + UUID().uuidString
        app.launchArguments.append("--ui-test-ordinary-note-binding")
        try launchOrdinary(session, through: proxy)
        waitForSessionPhase("verified", timeout: 30)
        openOrdinaryLibrary()
        let journal = try registerOrdinaryFixture(session, account: "A")
        proxy.captureCreation(journal, token: session.token, expectedContent: marker + "\n")
        tap("note.create")
        pasteFixtureMarker(marker)
        let local = waitFor("note.created-card-id", timeout: 25).label
        XCTAssertTrue(app.staticTexts["Synced"].waitForExistence(timeout: 40))
        let cardID = try XCTUnwrap(journal.snapshot().asset)
        closeNewNoteEditor()
        waitFor("card.home.\(local)", timeout: 30)

        let menu = waitFor("home.card.menu.\(local)")
        menu.tap()
        for action in ["edit", "spark", "merge", "public", "share", "link", "root", "remove", "pin"] {
            XCTAssertTrue(waitForButton("popup-menu.item." + action).isHittable)
        }
        XCTAssertFalse(app.buttons["popup-menu.close"].exists)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.04, dy: 0.14)).tap()
        waitForMissing("popup-menu.item.edit")
        XCTAssertTrue(menu.isHittable)
        for (action, desired) in [("public", true), ("private", false)] {
            menu.tap()
            tap("popup-menu.item." + action)
            audienceAction(desired ? "Make Public" : "Make Private").tap()
            waitForSmokeCardState(id: cardID, token: session.token) { $0.isPublic == desired }
            let path = "/api/v1/assets/" + cardID + "/visibility"
            let observations = proxy.mutations.filter { $0.path == path && $0.status == 200 }
            let write = try XCTUnwrap(observations.last { $0.method == "POST" })
            XCTAssertNotNil(write.key)
            XCTAssertEqual(write.receipt, write.key)
            XCTAssertEqual(write.audience, desired ? "PUBLIC" : "PRIVATE")
            XCTAssertEqual(write.basePolicy, observations.last { $0.method == "GET" }?.policyToken)
        }
        menu.tap()
        tap("popup-menu.item.pin")
        waitForSmokeCardState(id: cardID, token: session.token) { $0.isPinned }
        menu.tap()
        captureVisual("library-owned-card-pinned")
        tap("popup-menu.item.unpin")
        waitForSmokeCardState(id: cardID, token: session.token) { !$0.isPinned }
    }

    func testLocalGoHomeEditRelaunchTrashRestoreAndPurge() throws {
        let session = try requireSmokeSession()
        seedAppSession(session)
        let marker = "live-note-\(Int(Date().timeIntervalSince1970))"
        let cardID = try createSmokeCard(token: session.token, searchToken: marker, isPublic: false)
        defer { app.terminate(); permanentlyCleanUpSmokeCard(id: cardID, token: session.token) }
        launchAuthenticatedApp()
        app.tabBars.buttons["Library"].tap()
        let row = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "card.home.local-note:"))
            .containing(NSPredicate(format: "label CONTAINS %@", marker)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 20))
        let localID = String(row.identifier.dropFirst("card.home.".count))
        captureVisual("live-home-synced")
        tap("home.card.menu.\(localID)")
        tap("popup-menu.item.edit")
        let editor = waitFor("cardEditorBodyWebView")
        XCTAssertEqual(waitForButton("cardEditorLeadingAction").label, "Close note")
        editor.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.04)).tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 8))
        let edit = "Observed on this phone. "
        app.typeText(edit)
        dismissCardEditorKeyboardWithVerticalDrag()
        waitForLabel("cardEditorLeadingAction", expected: "Close note")
        captureVisual("live-editor-saved")
        waitForButton("cardEditorLeadingAction").tap()
        waitForSmokeCardState(id: cardID, token: session.token) { $0.content.contains(edit) }
        app.terminate()
        launchAuthenticatedApp()
        app.tabBars.buttons["Library"].tap()
        XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", edit)).firstMatch.waitForExistence(timeout: 15))
        captureVisual("live-home-relaunched")

        tap("home.card.menu.\(localID)")
        tap("popup-menu.item.remove")
        app.buttons.matching(identifier: "card-action.remove.confirm").firstMatch.tap()
        waitForTrashCard(id: cardID, token: session.token, isPresent: true)
        tapButton("side-menu.open")
        app.buttons["Trash"].tap()
        waitForTrashCardVisible(localID)
        captureVisual("live-trash-synced")
        tap("trash.card.delete.\(localID)")
        tap("trash.delete.cancel")
        XCTAssertTrue(exists("trash.card.\(localID)", timeout: 5))
        XCTAssertTrue(try fetchSmokeTrashCardIDs(token: session.token).contains(cardID))
        tap("trash.card.restore.\(localID)")
        waitForTrashCard(id: cardID, token: session.token, isPresent: false)
        waitForMissing("trash.card.\(localID)")

        app.terminate()
        launchAuthenticatedApp()
        app.tabBars.buttons["Library"].tap()
        waitFor("home.card.menu.\(localID)").tap()
        tap("popup-menu.item.remove")
        app.buttons.matching(identifier: "card-action.remove.confirm").firstMatch.tap()
        waitForTrashCard(id: cardID, token: session.token, isPresent: true)
        tapButton("side-menu.open")
        app.buttons["Trash"].tap()
        waitForTrashCardVisible(localID)
        tap("trash.card.delete.\(localID)")
        tap("trash.delete.confirm")
        waitForTrashCard(id: cardID, token: session.token, isPresent: false)
        waitForMissing("trash.card.\(localID)")
        captureVisual("live-trash-purged")
        XCTAssertThrowsError(try fetchSmokeCard(id: cardID, token: session.token)) { error in
            XCTAssertEqual((error as NSError).code, 404)
        }
    }

    func testLocalGoImportRecoveryStatusSurvivesRelaunch() throws {
        let environment = ProcessInfo.processInfo.environment
        guard let goodSource = environment["CHORAI_UI_TEST_IMPORT_GOOD_SOURCE"],
              let badSource = environment["CHORAI_UI_TEST_IMPORT_BAD_SOURCE"],
              let phase = environment["CHORAI_UI_TEST_IMPORT_PHASE"] else {
            throw XCTSkip("Requires the isolated Go import recovery scenario")
        }
        XCTAssertTrue(["running", "done"].contains(phase))
        let session = try requireSmokeSession()
        seedAppSession(session)
        defer { app.terminate() }

        for launch in 0..<2 {
            launchAuthenticatedApp()
            tapButton("side-menu.open")
            tap("side-menu.settings")
            waitFor("screen.settings.loaded")
            let profile = waitForButton("settings.choraProfile")
            for _ in 0..<5 where !profile.isHittable { app.swipeUp() }
            profile.tap()
            waitFor("screen.choraProfile")
            let localNotes = waitFor("chora.sources.localNotes", timeout: 20)
            for _ in 0..<6 where !localNotes.isHittable { app.swipeUp() }
            localNotes.tap()
            let good = waitFor("chora.sources.localNotes.file.\(goodSource)", timeout: 20)
            let bad = waitFor("chora.sources.localNotes.file.\(badSource)", timeout: 20)
            XCTAssertEqual(good.value as? String, phase == "done" ? "Imported" : "Pending")
            XCTAssertEqual(bad.value as? String, phase == "done" ? "Failed" : "Pending")
            XCTAssertEqual(
                app.buttons["chora.sources.localNotes.cancel"].exists,
                phase == "running"
            )
            captureVisual("live-import-\(phase)-launch-\(launch)")
            app.terminate()
        }
    }

    func testLocalGoProfileAndSettingsRetainAuthenticatedIdentity() throws {
        let session = try requireSmokeSession()
        seedAppSession(session)
        launchAuthenticatedApp()
        tapButton("side-menu.open")
        tap("side-menu.profile")
        waitFor("profile.primary-surface", timeout: 20)
        captureVisual("live-my-profile")
        app.terminate()
        launchAuthenticatedApp()
        tapButton("side-menu.open")
        tap("side-menu.settings")
        waitFor("screen.settings.loaded")
        captureVisual("live-settings")
        tap("settings.personal-data")
        waitFor("screen.edit-profile.loaded", timeout: 20)
        XCTAssertEqual(waitFor("edit-profile.profile-id").label, session.actorId)
        captureVisual("live-personal-data")
        tapButton("edit-profile.back")
        waitFor("screen.settings.loaded")
        app.terminate()
    }

    func testLibrarySoftDeleteMovesCardToTrashAndRestoresIt() throws {
        let session = try requireSmokeSession()
        seedAppSession(session)
        let suffix = "trash-restore-\(Int(Date().timeIntervalSince1970))"
        let cardID = try createSmokeCard(
            token: session.token,
            searchToken: suffix,
            isPublic: false
        )
        defer {
            permanentlyCleanUpSmokeCard(id: cardID, token: session.token)
        }

        launchAuthenticatedApp()
        tap("tab.library")
        waitFor("card.home.\(cardID)", timeout: 30)
        tap("home.card.menu.\(cardID)")
        tap("popup-menu.item.remove")

        waitFor("home.delete.confirmation", timeout: 10)
        captureVisual("library-soft-delete-confirmation")
        tap("home.delete.confirm")
        waitForTrashCard(id: cardID, token: session.token, isPresent: true)
        waitForMissing("card.home.\(cardID)", timeout: 20)

        tap("side-menu.open")
        tap("side-menu.item.Trash")
        waitFor("screen.trash", timeout: 20)
        waitForTrashCardVisible(cardID)
        captureVisual("trash-card-ready-to-restore")

        tap("trash.card.restore.\(cardID)")
        waitForTrashCard(id: cardID, token: session.token, isPresent: false)
        waitForMissing("trash.card.\(cardID)", timeout: 20)
        XCTAssertEqual(try fetchSmokeCard(id: cardID, token: session.token).id, cardID)
    }

    func testCardEditorSavePersistsNormalizedTagsToGo() throws {
        let session = try requireSmokeSession()
        seedAppSession(session)
        let suffix = "editor-save-\(Int(Date().timeIntervalSince1970))"
        let cardID = try createSmokeCard(
            token: session.token,
            searchToken: suffix,
            isPublic: false
        )
        defer {
            permanentlyCleanUpSmokeCard(id: cardID, token: session.token)
        }

        launchAuthenticatedApp()
        tap("tab.library")
        waitFor("card.home.\(cardID)", timeout: 30).tap()
        waitFor("cardEditorContent", timeout: 20)

        beginCardEditorTagEntryFromTools()
        let tagInput = waitFor("cardEditorTagInput")
        tagInput.typeText("## editortag ")
        waitForLabel("cardEditorLeadingAction", expected: "Save note")
        saveCardEditor()
        XCTAssertTrue(waitFor("cardEditorTag.editortag").exists)
        XCTAssertTrue(exists("cardEditorContent", timeout: 2))

        beginCardEditorTagEntryFromTools()
        waitFor("cardEditorTagInput").typeText("#editortag\n")
        XCTAssertEqual(
            app.descendants(matching: .any)
                .matching(identifier: "cardEditorTag.editortag").count,
            1
        )

        XCTAssertEqual(
            waitForButton("cardEditorLeadingAction").label,
            "Close note"
        )
        waitForButton("cardEditorLeadingAction").tap()
        waitForMissing("cardEditorContent", timeout: 30)

        waitForSmokeCardState(id: cardID, token: session.token) { card in
            !card.content.contains("#editortag")
                && card.tags.filter { $0 == "editortag" }.count == 1
                && card.contentJSON != nil
        }
        waitFor("screen.home.content", timeout: 20)
    }

    func testCardEditorLinkFailureKeepsCanonicalRelationshipList() throws {
        let session = try requireSmokeSession()
        seedAppSession(session)
        let suffix = Int(Date().timeIntervalSince1970)
        let sourceID = try createSmokeCard(
            token: session.token,
            searchToken: "editor-link-source-\(suffix)",
            isPublic: false
        )
        let targetToken = "editor-link-target-\(suffix)"
        let targetID = try createSmokeCard(
            token: session.token,
            searchToken: targetToken,
            isPublic: false
        )
        defer {
            permanentlyCleanUpSmokeCard(id: sourceID, token: session.token)
            permanentlyCleanUpSmokeCard(id: targetID, token: session.token)
        }

        launchAuthenticatedApp()
        tap("tab.library")
        waitFor("card.home.\(sourceID)", timeout: 30).tap()
        waitFor("cardEditorContent", timeout: 20)
        openEditorCardActions()
        waitForEditorCardAction(
            "cardEditorActionLink",
            timeout: 20,
            requireHittable: true
        ).tap()
        waitFor("linkPopup", timeout: 20)
        let search = waitFor("linkPopupSearch")
        search.tap()
        search.typeText(targetToken)
        waitFor("linkPopupCard.\(targetID)", timeout: 30)

        permanentlyCleanUpSmokeCard(id: targetID, token: session.token)
        tap("linkPopupCard.\(targetID)")

        XCTAssertEqual(
            waitFor("cardEditorSaveMessage", timeout: 20).label,
            "Couldn't add that link. Retry."
        )
        XCTAssertEqual(
            waitForButton("cardEditorLeadingAction").label,
            "Close note"
        )
        XCTAssertTrue(exists("cardEditorContent", timeout: 2))
        XCTAssertFalse(exists("cardEditorLinksDisclosure", timeout: 2))
        captureVisual("card-editor-link-failure-retained")

        closeNewNoteEditor()
        XCTAssertTrue(
            waitFor("screen.home.content", timeout: 20).exists,
            "Back must abandon only the failed link intent and leave the editor"
        )
    }

    func testCardEditorOutgoingUnlinkRemovesCanonicalEdgeAndStaysRemoved() throws {
        let session = try requireSmokeSession()
        seedAppSession(session)
        let suffix = UUID().uuidString.lowercased()
        let sourceToken = "editor-unlink-source-\(suffix)"
        let targetToken = "editor-unlink-target-\(suffix)"
        var sourceID: String?
        var targetID: String?
        defer {
            if let sourceID {
                permanentlyCleanUpSmokeCard(id: sourceID, token: session.token)
            }
            if let targetID {
                permanentlyCleanUpSmokeCard(id: targetID, token: session.token)
            }
        }

        let sourceCardID = try createSmokeCard(
            token: session.token,
            searchToken: sourceToken,
            isPublic: false
        )
        sourceID = sourceCardID
        let targetCardID = try createSmokeCard(
            token: session.token,
            searchToken: targetToken,
            isPublic: false
        )
        targetID = targetCardID

        launchAuthenticatedApp()
        tap("tab.library")
        let sourceRow = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "card.home.local-note:"))
            .containing(NSPredicate(format: "label CONTAINS %@", sourceToken)).firstMatch
        XCTAssertTrue(sourceRow.waitForExistence(timeout: 30))
        let localID = String(sourceRow.identifier.dropFirst("card.home.".count))
        let directedIdentifier = "\(localID.replacingOccurrences(of: ":", with: "-"))--\(targetCardID)"
        let rowIdentifier = "cardEditorLink.\(directedIdentifier)"
        let removeIdentifier = "cardEditorRemoveLink.\(directedIdentifier)"
        sourceRow.tap()
        waitFor("cardEditorContent", timeout: 20)

        openEditorCardActions()
        waitForEditorCardAction(
            "cardEditorActionLink",
            timeout: 20,
            requireHittable: true
        ).tap()
        waitFor("linkPopup", timeout: 20)
        let search = waitFor("linkPopupSearch")
        search.tap()
        search.typeText(targetToken)
        waitFor("linkPopupCard.\(targetCardID)", timeout: 30).tap()
        waitForMissing("linkPopup", timeout: 20)

        let createdEdges = try fetchSmokeCardLinks(
            id: sourceCardID,
            token: session.token
        )
        XCTAssertTrue(
            createdEdges.contains {
                $0.sourceAssetID == sourceCardID
                    && $0.targetAssetID == targetCardID
            },
            "The supported Link flow must create the exact directed edge before unlinking"
        )

        closeNewNoteEditor()
        waitFor("card.home.\(localID)", timeout: 30).tap()
        waitFor("cardEditorContent", timeout: 20)
        waitForButton("cardEditorLinksDisclosure", timeout: 30).tap()
        XCTAssertTrue(waitFor(rowIdentifier, timeout: 30).exists)

        let remove = waitForButton(removeIdentifier, timeout: 20)
        assertPrimaryControl(remove, identifier: removeIdentifier)
        remove.tap()

        let confirmation = app.alerts["Unlink this note?"]
        XCTAssertTrue(confirmation.waitForExistence(timeout: 5))
        confirmation.buttons["Unlink"].tap()

        waitForMissing(rowIdentifier, timeout: 30)
        waitForMissing(removeIdentifier, timeout: 30)
        let edgesAfterUnlink = try fetchSmokeCardLinks(
            id: sourceCardID,
            token: session.token
        )
        XCTAssertFalse(
            edgesAfterUnlink.contains {
                $0.sourceAssetID == sourceCardID
                    && $0.targetAssetID == targetCardID
            },
            "Unlink must remove the exact source-to-target edge from canonical storage"
        )

        closeNewNoteEditor()
        waitFor("card.home.\(localID)", timeout: 30).tap()
        waitFor("cardEditorContent", timeout: 20)
        let disclosure = app.buttons["cardEditorLinksDisclosure"]
        if disclosure.waitForExistence(timeout: 3) {
            disclosure.tap()
            XCTAssertEqual(disclosure.value as? String, "Expanded")
            XCTAssertFalse(
                app.descendants(matching: .any)[rowIdentifier]
                    .waitForExistence(timeout: 3),
                "The hydrated related-notes section must not restore the removed edge"
            )
            XCTAssertFalse(app.buttons[removeIdentifier].exists)
        } else {
            XCTAssertFalse(
                disclosure.exists,
                "A source with no remaining links must omit Related Notes after hydration"
            )
        }
        XCTAssertFalse(
            try fetchSmokeCardLinks(id: sourceCardID, token: session.token)
                .contains {
                    $0.sourceAssetID == sourceCardID
                        && $0.targetAssetID == targetCardID
                },
            "The removed edge must remain absent canonically after reopening"
        )
    }

    func testNewDirtyCardLinkActionCreatesOnceAndPersistsCanonicalRelation() throws {
        let session = try requireSmokeSession()
        seedAppSession(session)
        let suffix = Int(Date().timeIntervalSince1970)
        let targetToken = "new-editor-link-target-\(suffix)"
        let bodyText = "New editor link source \(suffix)"
        let targetID = try createSmokeCard(
            token: session.token,
            searchToken: targetToken,
            isPublic: false
        )
        var createdID: String?
        defer {
            permanentlyCleanUpSmokeCard(id: targetID, token: session.token)
            if let createdID {
                permanentlyCleanUpSmokeCard(id: createdID, token: session.token)
            }
            if let duplicateSources = try? fetchSmokeCards(
                search: bodyText,
                token: session.token
            ) {
                for card in duplicateSources where card.content.contains(bodyText) {
                    permanentlyCleanUpSmokeCard(id: card.id, token: session.token)
                }
            }
        }

        launchAuthenticatedApp()
        tap("tab.library")
        waitForButton("note.create", timeout: 20).tap()
        waitFor("cardEditorContent", timeout: 20)
        typeInCardEditorBody(bodyText)
        dismissCardEditorKeyboardWithVerticalDrag()

        openEditorCardActions()
        waitForEditorCardAction(
            "cardEditorActionLink",
            timeout: 20,
            requireHittable: true
        ).tap()
        waitFor("linkPopup", timeout: 30)
        let search = waitFor("linkPopupSearch")
        search.tap()
        search.typeText(targetToken)
        waitFor("linkPopupCard.\(targetID)", timeout: 30).tap()

        waitForMissing("linkPopup", timeout: 20)
        waitForButton("cardEditorLinksDisclosure", timeout: 30).tap()
        let selectedLink = app.descendants(matching: .any).matching(NSPredicate(
            format: "identifier BEGINSWITH %@ AND identifier ENDSWITH %@",
            "cardEditorLink.local-note-", "--\(targetID)"
        ))
        XCTAssertTrue(selectedLink.firstMatch.waitForExistence(timeout: 30))
        XCTAssertEqual(selectedLink.count, 1, "The current local editor must expose exactly one link to the selected server note")
        closeNewNoteEditor()

        let localID = waitFor("note.created-card-id", timeout: 30)
            .label.trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertTrue(localID.hasPrefix("local-note:"), "The create callback identifies the durable local note")
        let matchingSources = waitForSmokeCards(search: bodyText, token: session.token) {
            $0.filter { $0.content.contains(bodyText) }.count == 1
        }.filter { $0.content.contains(bodyText) }
        XCTAssertEqual(matchingSources.count, 1, "Link and Back must keep exactly one canonical note")
        let canonicalID = try XCTUnwrap(matchingSources.first?.id)
        XCTAssertNotEqual(canonicalID, targetID)
        createdID = canonicalID
        let card = try fetchSmokeCard(id: canonicalID, token: session.token)
        XCTAssertTrue(card.content.contains(bodyText))
        XCTAssertNotNil(card.contentJSON)
        let matchingEdges = try fetchSmokeCardLinks(
            id: canonicalID,
            token: session.token
        ).filter {
            $0.sourceAssetID == canonicalID && $0.targetAssetID == targetID
        }
        XCTAssertEqual(
            matchingEdges.count,
            1,
            "The create-before-picker path must keep one canonical card and one relation"
        )
    }

    func testCancelDisplaysLatestOwnerBackgroundInMountedEditor() {
        app.launchArguments.append("--ui-test-card-editor-shell")
        app.launchEnvironment["CHORAI_CARD_EDITOR_FIXTURE_MODE"] = "owner-background"
        app.launch()
        waitForLabel("fixture.background.render", expected: "/fixture/A observed=/fixture/A")
        revealEditorBackgroundButton().tap()
        tapBackgroundDialogAction("cardEditorReplaceBackgroundButton")
        waitForLabel("fixture.background.render", expected: "local observed=local")
        revealEditorBackgroundButton().tap()
        tapBackgroundDialogAction("cardEditorRestoreBackgroundButton")
        waitForLabel("fixture.background.render", expected: "/fixture/B observed=/fixture/B")
        tap("fixture.background.inspect")
        waitForBackgroundProof(waitFor("fixture.background.live-proof", timeout: 10),
                               counts: "creates=1 uploads=0 writes=0", state: "phase=none")
    }

    func testPickerDismissalKeepsFreshOwnerBackgroundWithoutWriting() {
        app.launchArguments.append("--ui-test-card-editor-shell")
        app.launchEnvironment["CHORAI_CARD_EDITOR_FIXTURE_MODE"] = "owner-background"
        app.launchEnvironment["CHORAI_CARD_EDITOR_BACKGROUND_REFRESH"] = "replace"
        app.launch()
        waitForLabel("fixture.background.render", expected: "/fixture/A observed=/fixture/A")
        revealEditorBackgroundButton().tap()
        tapBackgroundDialogAction("cardEditorReplaceBackgroundButton")
        let cancel = app.buttons.matching(NSPredicate(format: "label == 'Cancel' OR label == 'Close'")).firstMatch
        XCTAssertTrue(cancel.waitForExistence(timeout: 15), "The real system photo picker must open")
        cancel.tap()
        let rendered = waitFor("fixture.background.render", timeout: 10)
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label BEGINSWITH %@", "/fixture/B observed="), object: rendered
        )], timeout: 10), .completed,
                      "Dismissing the picker must keep the current owner background, not cached A")
        tap("fixture.background.inspect")
        waitForBackgroundProof(waitFor("fixture.background.live-proof", timeout: 10),
                               counts: "creates=1 uploads=0 writes=0", state: "phase=none")
    }

    func testRemoveAfterRemoteRemovalSettlesWithoutWriting() {
        app.launchArguments.append("--ui-test-card-editor-shell")
        app.launchEnvironment["CHORAI_CARD_EDITOR_FIXTURE_MODE"] = "owner-background"
        app.launchEnvironment["CHORAI_CARD_EDITOR_BACKGROUND_REFRESH"] = "remove"
        app.launch()
        waitForLabel("fixture.background.render", expected: "/fixture/A observed=/fixture/A")
        revealEditorBackgroundButton().tap()
        tapBackgroundDialogAction("cardEditorRemoveBackgroundButton")
        let rendered = waitFor("fixture.background.render", timeout: 10)
        XCTAssertEqual(XCTWaiter.wait(for: [XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label BEGINSWITH %@", "none observed="), object: rendered
        )], timeout: 10), .completed,
                      "An already-removed background needs no pending-command cancellation")
        XCTAssertFalse(app.staticTexts["Couldn’t change the pending background. Retry when ready."].exists)
        tap("fixture.background.inspect")
        waitForBackgroundProof(waitFor("fixture.background.live-proof", timeout: 10),
                               counts: "creates=1 uploads=0 writes=0", state: "phase=none")
    }

    func testBackgroundOnlySaveAndReopenedCancelUseRealEditor() {
        app.launchArguments.append("--ui-test-card-editor-shell")
        app.launchEnvironment["CHORAI_CARD_EDITOR_FIXTURE_MODE"] = "persisted-background"
        app.launch()
        for _ in 0..<2 {
            waitForLabel("cardEditorLeadingAction", expected: "Save note")
            waitForButton("cardEditorLeadingAction").tap()
            waitForEnabled(waitForButton("cardEditorLeadingAction"))
            tap("fixture.background.inspect")
            waitForLabel("fixture.background.live-proof", expected: "creates=0 uploads=0 writes=0 revision=1 ack=0 phase=staged public=false body=")
            XCTAssertTrue(app.staticTexts["Add content before saving this background."].exists)
            revealEditorBackgroundButton().tap()
            tapBackgroundDialogAction("cardEditorCloseWithPendingBackground")
            let proof = waitFor("fixture.background.proof", timeout: 10)
            waitForLabel("fixture.background.proof", expected: "creates=0 uploads=0 writes=0 revision=1 ack=0 phase=staged public=false body=")
            XCTAssertTrue(proof.exists)
            tap("fixture.background.open")
        }
        revealEditorBackgroundButton().tap()
        tapBackgroundDialogAction("cardEditorRestoreBackgroundButton")
        typeInCardEditorBody("\n")
        dismissCardEditorKeyboardWithVerticalDrag()
        waitForLabel("cardEditorLeadingAction", expected: "Save note")
        waitForButton("cardEditorLeadingAction").tap()
        waitForEnabled(waitForButton("cardEditorLeadingAction"))
        tap("fixture.background.inspect")
        waitForLabel("fixture.background.live-proof", expected: "creates=0 uploads=0 writes=0 revision=1 ack=0 phase=none public=false body=")
        XCTAssertTrue(app.staticTexts["Add content before saving this note."].exists)
        typeInCardEditorBody("New authored body")
        dismissCardEditorKeyboardWithVerticalDrag()
        closeNewNoteEditor()
        let proof = waitFor("fixture.background.proof", timeout: 10)
        waitForBackgroundProof(proof, counts: "creates=1 uploads=0 writes=0", state: "phase=none public=false body=New authored body")
        tap("fixture.background.open")
        XCTAssertTrue(waitFor("cardEditorBodyWebView", timeout: 15).exists)
        waitForLabel("cardEditorLeadingAction", expected: "Close note")

        // Start a new isolated note and keep its original picture through its first private CREATE.
        app.terminate()
        app.launch()
        waitForLabel("cardEditorLeadingAction", expected: "Save note")
        typeInCardEditorBody("First meaningful body")
        dismissCardEditorKeyboardWithVerticalDrag()
        tap("fixture.background.inspect")
        let first = waitFor("fixture.background.live-proof", timeout: 10)
        waitForBackgroundProof(first, counts: "creates=1 uploads=0 writes=0", state: "phase=staged public=false body=First meaningful body")
        saveCardEditor()
        tap("fixture.background.inspect")
        waitForBackgroundProof(first, counts: "creates=1 uploads=1 writes=1", state: "phase=none public=false body=First meaningful body")
    }

    func testAppendingToWrappedEditorParagraphKeepsWholeBody() {
        app.launchArguments.append("--ui-test-card-editor-shell")
        app.launchEnvironment["CHORAI_CARD_EDITOR_FIXTURE_MODE"] = "held-background"
        app.launch()
        waitForLabel("cardEditorLeadingAction", expected: "Save note")
        let continuation = " Audience819022AA-7158-44DB-B27A-0C8BDBF2ED52"
        let wrapped = "Initial body" + continuation
        appendToCardEditorParagraph(continuation, after: "Initial body")
        dismissCardEditorKeyboardWithVerticalDrag()
        assertRenderedEditorParagraph(wrapped)
        appendToCardEditorParagraph(" edited", after: wrapped)
        dismissCardEditorKeyboardWithVerticalDrag()
        tap("fixture.background.inspect")
        waitForBackgroundProof(waitFor("fixture.background.live-proof", timeout: 10),
                               counts: "creates=1 uploads=0 writes=0",
                               state: "phase=staged public=false body=" + wrapped + " edited")
        assertRenderedEditorParagraph(wrapped + " edited")
    }

    func testHeldBackgroundAllowsRealEditorCloseWithLatestBody() {
        app.launchArguments.append("--ui-test-card-editor-shell")
        app.launchEnvironment["CHORAI_CARD_EDITOR_FIXTURE_MODE"] = "held-background"
        app.launch()
        waitForLabel("cardEditorLeadingAction", expected: "Save note")
        assertRenderedEditorParagraph("Initial body")
        appendToCardEditorParagraph(" prepared", after: "Initial body")
        dismissCardEditorKeyboardWithVerticalDrag()
        tap("fixture.background.inspect")
        let preflight = waitFor("fixture.background.live-proof", timeout: 10)
        waitForBackgroundProof(preflight, counts: "creates=1 uploads=0 writes=0", state: "phase=staged public=false body=Initial body prepared")
        func field(_ name: String, in label: String) -> Int? {
            let token = label.split(separator: " ").first { $0.hasPrefix(name + "=") }
            return token.flatMap { Int($0.dropFirst(name.count + 1)) }
        }
        let before = field("revision", in: preflight.label)
        saveCardEditor()
        waitForLabel("cardEditorLeadingAction", expected: "Close note")
        appendToCardEditorParagraph(" edited during upload", after: "Initial body prepared")
        dismissCardEditorKeyboardWithVerticalDrag()
        waitForButton("cardEditorLeadingAction").tap()
        waitForMissing("cardEditorContent", timeout: 10)
        waitForMissing("cardEditorBodyWebView", timeout: 10)
        let proof = waitFor("fixture.background.proof", timeout: 15)
        waitForBackgroundProof(proof, counts: "creates=1 uploads=1 writes=0", state: "phase=submitted public=false body=Initial body prepared edited during upload")
        guard let before, let latest = field("revision", in: proof.label) else { return XCTFail("Missing stored body revisions") }
        XCTAssertGreaterThan(latest, before)
        XCTAssertEqual(field("ack", in: proof.label), latest)
        tap("fixture.background.open")
        assertRenderedEditorParagraph("Initial body prepared edited during upload")
        let retry = app.staticTexts["Background unconfirmed · Retry Save"]
        XCTAssertTrue(retry.waitForExistence(timeout: 10))
        waitForButton("cardEditorLeadingAction").tap()
        let failedRetry = app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Retry the pending background.")).firstMatch
        XCTAssertTrue(failedRetry.waitForExistence(timeout: 10))
        tap("fixture.background.release")
        let settled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: retry)
        XCTAssertEqual(XCTWaiter.wait(for: [settled], timeout: 12), .completed)
        XCTAssertFalse(failedRetry.exists)
        waitForLabel("cardEditorLeadingAction", expected: "Close note")
        revealEditorBackgroundButton().tap()
        tapBackgroundDialogAction("cardEditorRemoveBackgroundButton")
        tap("fixture.background.inspect")
        waitForBackgroundProof(waitFor("fixture.background.live-proof", timeout: 10), counts: "creates=1 uploads=1 writes=1",
                               state: "phase=staged public=false body=Initial body prepared edited during upload")
    }

    func testNewCardStagesBackgroundAndPrivacyBeforeFirstSave() throws {
        let proxy = try OrdinaryGoProxy()
        defer { proxy.stop() }
        let session = try ordinarySession()
        let marker = "Audience" + UUID().uuidString
        app.launchArguments.append("--ui-test-ordinary-note-binding")
        try launchOrdinary(session, through: proxy)
        waitForSessionPhase("verified", timeout: 30)
        openOrdinaryLibrary()
        let fixture = try registerOrdinaryFixture(session, account: "A")
        proxy.captureCreation(fixture, token: session.token, expectedContent: marker + "\n")

        proxy.setOffline(true)
        tap("note.create")
        revealEditorBackgroundButton().tap()
        try selectFirstPhotoFromImagePicker()
        XCTAssertTrue(app.staticTexts["Background selected · Save to apply"].waitForExistence(timeout: 15))
        XCTAssertFalse(proxy.mutations.contains { $0.path == "/api/cards" || $0.path == "/api/v1/media/upload" || $0.path.hasSuffix("/background") })
        revealEditorBackgroundButton().tap()
        tapBackgroundDialogAction("cardEditorRestoreBackgroundButton")
        pasteFixtureMarker(marker)
        let local = waitFor("note.created-card-id", timeout: 25).label
        XCTAssertTrue(local.hasPrefix("local-note:"))
        XCTAssertFalse(waitForButton("cardEditorPrivacyButton").isEnabled)
        openEditorCardActions()
        XCTAssertTrue(waitForEditorCardAction("cardEditorBackgroundButton").isEnabled)
        dismissEditorCardActions()
        closeNewNoteEditor()
        app.terminate()
        app.launch()
        waitForSessionPhase("degraded", timeout: 30)
        openOrdinaryLibrary()
        XCTAssertTrue(app.staticTexts[marker].waitForExistence(timeout: 20))
        tap("card.home." + local)
        XCTAssertFalse(waitForButton("cardEditorPrivacyButton").isEnabled)
        XCTAssertTrue(proxy.mutations.filter { $0.path.hasSuffix("/visibility") || $0.path == "/api/v1/media/upload" }.isEmpty)
        XCTAssertTrue(proxy.uploadedImages.isEmpty)
        XCTAssertTrue(try fetchSmokeCards(search: marker, token: session.token).filter { $0.content.contains(marker) }.isEmpty)

        proxy.setOffline(false)
        recoverAppAfterTransportRestores()
        XCTAssertTrue(app.staticTexts["Synced"].waitForExistence(timeout: 40))
        let asset = try XCTUnwrap(fixture.snapshot().asset)
        XCTAssertFalse(try fetchSmokeCard(id: asset, token: session.token).isPublic)
        waitForEnabledButton("cardEditorPrivacyButton", timeout: 30).tap()
        audienceAction("Make Public").tap()
        waitForSmokeCardState(id: asset, token: session.token) { $0.isPublic }
        waitForLabel("cardEditorPrivacyButton", expected: "Make Private")
        let prior = try fetchSmokeCard(id: asset, token: session.token)
        let priorRevision = try XCTUnwrap(prior.backgroundRevision)
        revealEditorBackgroundButton().tap()
        try selectFirstPhotoFromImagePicker()
        XCTAssertTrue(app.staticTexts["Background selected · Save to apply"].waitForExistence(timeout: 15))
        revealEditorBackgroundButton().tap()
        tapBackgroundDialogAction("cardEditorRestoreBackgroundButton")
        waitForLabel("cardEditorLeadingAction", expected: "Close note")
        XCTAssertEqual(try fetchSmokeCard(id: asset, token: session.token).backgroundRevision, priorRevision)
        revealEditorBackgroundButton().tap()
        try selectFirstPhotoFromImagePicker()
        XCTAssertTrue(app.staticTexts["Background selected · Save to apply"].waitForExistence(timeout: 15))
        revealEditorBackgroundButton().tap()
        tapBackgroundDialogAction("cardEditorCloseWithPendingBackground")
        tap("card.home." + local)
        XCTAssertTrue(app.staticTexts["Background selected · Save to apply"].waitForExistence(timeout: 15))
        let updated = marker + " edited"
        appendToCardEditorParagraph(" edited", after: marker)
        dismissCardEditorKeyboardWithVerticalDrag()
        waitForSmokeCardState(id: asset, token: session.token) { $0.content == updated || $0.content == updated + "\n" }
        let afterFlush = try fetchSmokeCard(id: asset, token: session.token)
        XCTAssertEqual(afterFlush.backgroundMediaRef, prior.backgroundMediaRef)
        XCTAssertEqual(afterFlush.backgroundRevision, priorRevision)
        XCTAssertFalse(proxy.mutations.contains { $0.path == "/api/v1/media/upload" || $0.path.hasSuffix("/background") })
        saveCardEditor()
        waitForSmokeCardState(id: asset, token: session.token) {
            $0.isPublic && $0.backgroundRevision == priorRevision + 1 && !($0.backgroundMediaRef ?? "").isEmpty
        }
        let upload = try XCTUnwrap(proxy.mutations.first { $0.path == "/api/v1/media/upload" })
        XCTAssertTrue(upload.backgroundUpload)
        XCTAssertEqual(upload.status, 201)
        XCTAssertFalse((upload.key ?? "").isEmpty)
        let attachment = try XCTUnwrap(proxy.mutations.first { $0.method == "PATCH" && $0.path.hasSuffix("/background") })
        XCTAssertEqual(attachment.ifMatch, "\"" + String(priorRevision) + "\"")
        let ref = try XCTUnwrap(attachment.backgroundRef)
        XCTAssertNotNil(ref.range(of: "^med_[a-f0-9]{16}$", options: .regularExpression))
        closeNewNoteEditor()
        let readsBeforeReopen = proxy.mediaReads.count
        tap("card.home." + local)
        waitForLabel("cardEditorPrivacyButton", expected: "Make Private")
        assertRenderedEditorParagraph(updated)
        let saved = try fetchSmokeCard(id: asset, token: session.token)
        XCTAssertEqual(saved.content, afterFlush.content)
        XCTAssertEqual(saved.backgroundMediaRef, "/api/v1/media/" + ref + "/content?asset_id=" + asset)
        XCTAssertFalse((saved.backgroundMediaRef ?? "").isEmpty)
        XCTAssertEqual(try fetchSmokeCards(search: marker, token: session.token).filter { $0.content.contains(marker) }.map(\.id), [asset])
        let creates = proxy.mutations.filter { $0.method == "POST" && $0.path == "/api/cards" && $0.status == 201 }
        XCTAssertEqual(creates.count, 1)
        let creation = try XCTUnwrap(creates.first)
        XCTAssertNotNil(creation.key)
        XCTAssertEqual(creation.receipt, creation.key)
        XCTAssertEqual(creation.initialIsPublic, false)
        let backgroundPath = "/api/v1/media/" + ref + "/content"
        let contentURL = try XCTUnwrap(URL(string: UITestAPIConfiguration.baseURL + backgroundPath + "?asset_id=" + asset))
        var read = URLRequest(url: contentURL)
        read.setValue("Bearer " + session.token, forHTTPHeaderField: "Authorization")
        let bytes = try sendRawRequest(read)
        XCTAssertTrue(proxy.uploadedImages.contains(bytes), "Accepted background must resolve to its exact uploaded bytes")
        let digest = Data(SHA256.hash(data: bytes))
        func waitForBackgroundLoad(after boundary: Int) {
            let loaded = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
                proxy.mediaReads.dropFirst(boundary).contains { $0.path == backgroundPath && $0.assetID == asset
                    && $0.authorized && $0.status == 200 && $0.digest == digest }
            }, object: nil)
            XCTAssertEqual(XCTWaiter.wait(for: [loaded], timeout: 12), .completed,
                           "The real editor must fetch its background after reopening or same-session recovery")
        }
        waitForBackgroundLoad(after: readsBeforeReopen)
        captureVisual("card-editor-synced-background-privacy")

        closeNewNoteEditor()
        proxy.setOffline(true)
        XCUIDevice.shared.press(.home)
        app.activate()
        waitForSessionPhase("degraded", timeout: 30)
        openOrdinaryLibrary()
        tap("card.home." + local)
        assertRenderedEditorParagraph(updated)
        let readsBeforeRecovery = proxy.mediaReads.count
        proxy.setOffline(false)
        recoverAppAfterTransportRestores()
        waitForBackgroundLoad(after: readsBeforeRecovery)
        assertRenderedEditorParagraph(updated)
        captureVisual("card-editor-recovered-background-privacy")
    }

    func testOpeningCardActionsOnNewCardDoesNotCreateServerCard() throws {
        let session = try requireSmokeSession()
        seedAppSession(session)
        let bodyText = "Card actions no create \(UUID().uuidString.lowercased())"

        launchAuthenticatedApp()
        tap("tab.library")
        waitForButton("note.create", timeout: 20).tap()
        waitFor("cardEditorContent", timeout: 20)
        typeInCardEditorBody(bodyText)
        dismissCardEditorKeyboardWithVerticalDrag()

        let baselineCardIDs = try fetchAllSmokeCardIDs(token: session.token)
        defer {
            if let currentIDs = try? fetchAllSmokeCardIDs(token: session.token) {
                for cardID in currentIDs.subtracting(baselineCardIDs) {
                    permanentlyCleanUpSmokeCard(
                        id: cardID,
                        token: session.token
                    )
                }
            }
        }

        openEditorCardActions()
        XCTAssertTrue(
            waitForEditorCardAction("cardEditorActionLink").isEnabled
        )
        XCTAssertEqual(
            waitForEditorCardAction("cardEditorBackgroundButton").label,
            "Background"
        )
        XCTAssertFalse(app.buttons["cardEditorRemoveBackgroundButton"].exists)
        captureVisual("card-editor-card-actions-unsaved")
        try assertNoNewSmokeCardIDs(
            baseline: baselineCardIDs,
            token: session.token,
            duration: 3
        )

        dismissEditorCardActions()
        app.terminate()
        XCTAssertEqual(
            try fetchAllSmokeCardIDs(token: session.token),
            baselineCardIDs,
            "Closing the app after Card Actions must leave the draft local"
        )
    }

    func testNewCardCreateResponseLossRetryReusesCanonicalCard() throws {
        let session = try requireSmokeSession()
        seedAppSession(session)
        let suffix = Int(Date().timeIntervalSince1970)
        let bodyText = "New editor response loss \(suffix)"
        var canonicalID: String?
        defer {
            if let matching = try? fetchSmokeCards(
                search: bodyText,
                token: session.token
            ) {
                for card in matching where card.content.contains(bodyText) {
                    permanentlyCleanUpSmokeCard(
                        id: card.id,
                        token: session.token
                    )
                }
            }
        }

        app.launchEnvironment[
            "CHORAI_UI_TEST_CARD_CREATE_RESPONSE_LOSS_TOKEN"
        ] = bodyText
        launchAuthenticatedApp()
        tap("tab.library")
        waitForButton("note.create", timeout: 20).tap()
        waitFor("cardEditorContent", timeout: 20)
        typeInCardEditorBody(bodyText)

        tapButton("cardEditorLeadingAction")
        XCTAssertEqual(
            waitFor("cardEditorSaveMessage", timeout: 30).label,
            "Couldn't save this note. Retry when ready."
        )
        XCTAssertEqual(
            waitForButton("cardEditorLeadingAction").label,
            "Retry saving note"
        )
        XCTAssertTrue(
            exists("cardEditorContent", timeout: 2),
            "A lost create response must keep the editor on screen"
        )

        let cardsAfterLostResponse = waitForSmokeCards(
            search: bodyText,
            token: session.token
        ) { cards in
            cards.filter { $0.content.contains(bodyText) }.count == 1
        }.filter { $0.content.contains(bodyText) }
        XCTAssertEqual(cardsAfterLostResponse.count, 1)
        canonicalID = cardsAfterLostResponse.first?.id

        let latestSuffix = " recovered latest \(suffix)"
        replaceCardEditorBody(with: bodyText + latestSuffix)
        dismissCardEditorKeyboardWithVerticalDrag()
        waitForButton("cardEditorLeadingAction").tap()
        waitForLabel(
            "cardEditorLeadingAction",
            expected: "Close note",
            timeout: 30
        )
        XCTAssertTrue(exists("cardEditorContent", timeout: 2))
        waitForButton("cardEditorLeadingAction").tap()
        waitForMissing("cardEditorContent", timeout: 30)
        let callbackID = waitFor("note.created-card-id", timeout: 30)
            .label
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(callbackID, canonicalID)

        let cardsAfterRetry = waitForSmokeCards(
            search: bodyText,
            token: session.token
        ) { cards in
            cards.filter { $0.content.contains(bodyText) }.count == 1
        }.filter { $0.content.contains(bodyText) }
        XCTAssertEqual(cardsAfterRetry.map(\.id), [callbackID])
        let latestCard = try fetchSmokeCard(id: callbackID, token: session.token)
        XCTAssertTrue(latestCard.content.contains(bodyText))
        XCTAssertTrue(
            latestCard.content.contains(latestSuffix),
            "Retry must recover the frozen create before updating the latest draft"
        )
    }

    func testCardEditorCardActionsExposeLinkBackgroundAndIDScopedActions() throws {
        let session = try requireSmokeSession()
        seedAppSession(session)
        let cardID = try createSmokeCard(
            token: session.token,
            searchToken: "editor-actions-\(Int(Date().timeIntervalSince1970))",
            isPublic: false
        )
        defer {
            permanentlyCleanUpSmokeCard(id: cardID, token: session.token)
        }

        launchAuthenticatedApp()
        tap("tab.library")
        waitFor("card.home.\(cardID)", timeout: 30).tap()
        waitFor("cardEditorContent", timeout: 20)
        _ = waitFor("cardEditorTools", timeout: 20)
        openEditorCardActions()

        let actions = editorActionButtons()
        XCTAssertEqual(actions.count, 8)
        XCTAssertEqual(
            actions.map(\.label),
            [
                "Background", "Spark", "Merge", "Share",
                "Link notes", "Root", "Remove", "Pin",
            ]
        )
        XCTAssertFalse(app.buttons["cardEditorRemoveBackgroundButton"].exists)
        assertEditorActionsInsideWindow(actions)
        XCTAssertFalse(app.buttons["cardEditorActionsClose"].exists)
        captureVisual("card-editor-action-box-grid")
        dismissEditorCardActions()

        openEditorCardActions()
        _ = waitForButton("cardEditorActionSpark")
        dismissEditorCardActions()
        closeNewNoteEditor()
    }

    func testCardEditorCardActionsRemainUsableAtAccessibilityTextSize() throws {
        let session = try requireSmokeSession()
        seedAppSession(session)
        let cardID = try createSmokeCard(
            token: session.token,
            searchToken: "editor-actions-xxxl-\(Int(Date().timeIntervalSince1970))",
            isPublic: false
        )
        defer {
            permanentlyCleanUpSmokeCard(id: cardID, token: session.token)
        }

        app.launchArguments += [
            "-UIPreferredContentSizeCategoryName",
            "UICTContentSizeCategoryAccessibilityXXXL",
        ]
        launchAuthenticatedApp()
        tap("tab.library")
        waitFor("card.home.\(cardID)", timeout: 30).tap()
        waitFor("cardEditorContent", timeout: 20)
        openEditorCardActions()

        let actions = editorActionButtons()
        XCTAssertEqual(actions.count, 8)
        assertEditorActionsInsideWindow(actions)
        XCTAssertFalse(app.buttons["cardEditorActionsClose"].exists)
        for action in actions {
            XCTAssertTrue(action.isEnabled)
            XCTAssertTrue(action.isHittable)
        }
        captureVisual("card-editor-action-box-grid-accessibility-xxxl")
        dismissEditorCardActions()
        closeNewNoteEditor()
    }

    func testCardEditorBackgroundUploadPersistsToGo() throws {
        let session = try requireSmokeSession()
        seedAppSession(session)
        let suffix = "editor-background-\(Int(Date().timeIntervalSince1970))"
        let cardID = try createSmokeCard(
            token: session.token,
            searchToken: suffix,
            isPublic: false
        )
        defer {
            permanentlyCleanUpSmokeCard(id: cardID, token: session.token)
        }

        launchAuthenticatedApp()
        tap("tab.library")
        waitFor("card.home.\(cardID)", timeout: 30).tap()
        waitFor("cardEditorContent", timeout: 20)
        let initialBackground = revealEditorBackgroundButton()
        XCTAssertEqual(editorActionButtons().count, 8)
        initialBackground.tap()
        try selectFirstPhotoFromImagePicker()
        waitForLabel("cardEditorLeadingAction", expected: "Save note")
        XCTAssertNil(
            try fetchSmokeCard(id: cardID, token: session.token).backgroundMediaRef,
            "A selected background must remain local before Save"
        )
        saveCardEditor()
        waitForSmokeCardState(id: cardID, token: session.token) {
            !($0.backgroundMediaRef ?? "").isEmpty
        }
        let firstBackgroundRef = try XCTUnwrap(
            fetchSmokeCard(id: cardID, token: session.token).backgroundMediaRef
        )
        waitForButton("cardEditorLeadingAction").tap()
        waitForMissing("cardEditorContent", timeout: 30)
        waitFor("card.home.\(cardID)", timeout: 30).tap()
        waitFor("cardEditorContent", timeout: 20)

        let replaceBackground = revealEditorBackgroundButton()
        XCTAssertEqual(editorActionButtons().count, 8)
        replaceBackground.tap()
        XCTAssertTrue(
            waitForBackgroundDialogButton(
                "cardEditorReplaceBackgroundButton"
            ).exists
        )
        XCTAssertTrue(
            waitForBackgroundDialogButton(
                "cardEditorRemoveBackgroundButton"
            ).exists
        )
        waitForBackgroundDialogButton(
            "cardEditorReplaceBackgroundButton"
        ).tap()
        try selectFirstPhotoFromImagePicker()
        waitForLabel("cardEditorLeadingAction", expected: "Save note")
        XCTAssertEqual(
            try fetchSmokeCard(id: cardID, token: session.token).backgroundMediaRef,
            firstBackgroundRef,
            "Replacement must remain local before Save"
        )
        saveCardEditor()
        waitForSmokeCardState(id: cardID, token: session.token) {
            guard let ref = $0.backgroundMediaRef else { return false }
            return !ref.isEmpty && ref != firstBackgroundRef
        }
        let replacementRef = try XCTUnwrap(
            fetchSmokeCard(id: cardID, token: session.token).backgroundMediaRef
        )
        waitForButton("cardEditorLeadingAction").tap()
        waitForMissing("cardEditorContent", timeout: 30)
        waitFor("card.home.\(cardID)", timeout: 30).tap()
        waitFor("cardEditorContent", timeout: 20)

        let removeBackground = revealEditorBackgroundButton()
        XCTAssertEqual(editorActionButtons().count, 8)
        removeBackground.tap()
        waitForBackgroundDialogButton(
            "cardEditorRemoveBackgroundButton"
        ).tap()
        waitForLabel("cardEditorLeadingAction", expected: "Save note")
        XCTAssertEqual(
            try fetchSmokeCard(id: cardID, token: session.token).backgroundMediaRef,
            replacementRef,
            "Removal must remain local before Save"
        )
        let stagedRemovalBackground = revealEditorBackgroundButton()
        XCTAssertEqual(editorActionButtons().count, 8)
        stagedRemovalBackground.tap()
        XCTAssertTrue(
            waitForBackgroundDialogButton(
                "cardEditorRestoreBackgroundButton"
            ).exists
        )
        waitForBackgroundDialogButton(
            "cardEditorRestoreBackgroundButton"
        ).tap()
        waitForLabel("cardEditorLeadingAction", expected: "Close note")

        let finalRemovalBackground = revealEditorBackgroundButton()
        XCTAssertEqual(editorActionButtons().count, 8)
        finalRemovalBackground.tap()
        waitForBackgroundDialogButton(
            "cardEditorRemoveBackgroundButton"
        ).tap()
        waitForLabel("cardEditorLeadingAction", expected: "Save note")
        saveCardEditor()
        waitForSmokeCardState(id: cardID, token: session.token) {
            $0.backgroundMediaRef == nil
        }
        waitForButton("cardEditorLeadingAction").tap()
        waitForMissing("cardEditorContent", timeout: 30)
    }

    func testLibrarySoftDeleteFailureKeepsRetryableConfirmation() throws {
        let session = try requireSmokeSession()
        seedAppSession(session)
        let suffix = "trash-error-\(Int(Date().timeIntervalSince1970))"
        let cardID = try createSmokeCard(
            token: session.token,
            searchToken: suffix,
            isPublic: false
        )
        defer {
            permanentlyCleanUpSmokeCard(id: cardID, token: session.token)
        }

        launchAuthenticatedApp()
        tap("tab.library")
        waitFor("card.home.\(cardID)", timeout: 30)
        tap("home.card.menu.\(cardID)")
        tap("popup-menu.item.remove")
        waitFor("home.delete.confirmation", timeout: 10)

        deleteSmokeCard(id: cardID, token: session.token)
        tap("home.delete.confirm")

        waitFor("home.delete.error", timeout: 20)
        waitFor("home.delete.confirm")
        XCTAssertFalse(
            app.alerts["Error"].exists,
            "The retryable delete dialog must own its error presentation"
        )
        captureVisual("library-soft-delete-retryable-error")
    }

    func testTrashPermanentlyDeletesCardFromGo() throws {
        let session = try requireSmokeSession()
        seedAppSession(session)
        let suffix = "trash-permanent-\(Int(Date().timeIntervalSince1970))"
        let cardID = try createSmokeCard(
            token: session.token,
            searchToken: suffix,
            isPublic: false
        )
        defer {
            permanentlyCleanUpSmokeCard(id: cardID, token: session.token)
        }
        deleteSmokeCard(id: cardID, token: session.token)
        waitForTrashCard(id: cardID, token: session.token, isPresent: true)
        XCTAssertEqual(try fetchSmokeTrashCardIDsInOrder(token: session.token).first, cardID)

        launchAuthenticatedApp()
        tapButton("side-menu.open")
        tap("side-menu.item.Trash")
        waitFor("screen.trash", timeout: 20)
        let localID = waitForLocalTrashCard(containing: suffix)
        tapButton("trash.card.delete.\(localID)")
        waitFor("trash.delete.confirmation", timeout: 10)
        captureVisual("trash-permanent-delete-confirmation")
        tapButton("trash.delete.confirm")

        waitForTrashCard(id: cardID, token: session.token, isPresent: false)
        waitForMissing("trash.card.\(localID)", timeout: 20)
    }

    func testTrashPermanentDeleteFailureKeepsRetryableConfirmation() throws {
        let session = try requireSmokeSession()
        seedAppSession(session)
        let suffix = "trash-permanent-error-\(Int(Date().timeIntervalSince1970))"
        let cardID = try createSmokeCard(
            token: session.token,
            searchToken: suffix,
            isPublic: false
        )
        defer {
            permanentlyCleanUpSmokeCard(id: cardID, token: session.token)
        }
        deleteSmokeCard(id: cardID, token: session.token)
        waitForTrashCard(id: cardID, token: session.token, isPresent: true)

        launchAuthenticatedApp()
        tapButton("side-menu.open")
        tap("side-menu.item.Trash")
        waitFor("screen.trash", timeout: 20)
        let localID = waitForLocalTrashCard(containing: suffix)
        tapButton("trash.card.delete.\(localID)")
        waitFor("trash.delete.confirmation", timeout: 10)

        // Preserve the open confirmation's old baseline while another device
        // restores and trashes the same note. Absence now has a successful local
        // resolution path, so it is no longer a valid failure fixture.
        let oldBase = try XCTUnwrap(fetchSmokeCard(id: cardID, token: session.token, sync: true).syncToken)
        try restoreSmokeCard(id: cardID, token: session.token)
        deleteSmokeCard(id: cardID, token: session.token)
        let newBase = try XCTUnwrap(fetchSmokeCard(id: cardID, token: session.token, sync: true).syncToken)
        XCTAssertNotEqual(oldBase, newBase)
        tapButton("trash.delete.confirm")

        waitFor("trash.delete.error", timeout: 20)
        waitFor("trash.delete.confirm")
        XCTAssertFalse(app.alerts["Error"].exists)
        captureVisual("trash-permanent-delete-retryable-error")

        tapButton("trash.delete.cancel")
        waitForMissing("trash.delete.confirmation", timeout: 10)
        XCTAssertFalse(app.descendants(matching: .any)["trash.card.error.\(localID)"].exists)
    }

    func testTrashRestoreFailureStaysOnCardAndCanRetry() throws {
        let session = try requireSmokeSession()
        seedAppSession(session)
        let suffix = "trash-restore-error-\(Int(Date().timeIntervalSince1970))"
        let cardID = try createSmokeCard(
            token: session.token,
            searchToken: suffix,
            isPublic: false
        )
        defer {
            permanentlyCleanUpSmokeCard(id: cardID, token: session.token)
        }
        deleteSmokeCard(id: cardID, token: session.token)
        waitForTrashCard(id: cardID, token: session.token, isPresent: true)
        XCTAssertEqual(try fetchSmokeTrashCardIDsInOrder(token: session.token).first, cardID)

        launchAuthenticatedApp()
        tap("side-menu.open")
        tap("side-menu.item.Trash")
        waitFor("screen.trash", timeout: 20)
        waitForTrashCardVisible(cardID)

        permanentlyCleanUpSmokeCard(id: cardID, token: session.token)
        tap("trash.card.restore.\(cardID)")

        waitFor("trash.card.error.\(cardID)", timeout: 20)
        waitFor("trash.card.restore.\(cardID)")
        XCTAssertTrue(app.descendants(matching: .any)["trash.card.\(cardID)"].exists)
        XCTAssertFalse(app.alerts["Error"].exists)
        captureVisual("trash-restore-retryable-error")
    }

    func testLibraryCardShareLoadsGoArtifactAndOpensNativeShare() throws {
        let session = try requireSmokeSession()
        seedAppSession(session)
        let suppliedCardID = ProcessInfo.processInfo.environment[
            "CHORAI_UI_TEST_SHARE_CARD_ID"
        ]?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cardID: String
        let ownsFixture = suppliedCardID?.isEmpty != false
        if let suppliedCardID, !suppliedCardID.isEmpty {
            cardID = suppliedCardID
        } else {
            let searchToken = "share-\(Int(Date().timeIntervalSince1970))"
            cardID = try createPublicSmokeCard(
                token: session.token,
                searchToken: searchToken
            )
        }
        defer {
            if ownsFixture {
                deleteSmokeCard(id: cardID, token: session.token)
            }
        }
        let canonicalPreview = try fetchSmokeSharePreview(
            cardID: cardID,
            token: session.token
        )

        let source = try fetchSmokeCard(id: cardID, token: session.token, sync: true)
        let marker = String(try XCTUnwrap(source.content.split(separator: "\n").first))
        launchAuthenticatedApp()
        tap("tab.library")
        let row = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "card.home.local-note:"))
            .containing(NSPredicate(format: "label CONTAINS %@", marker)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 30), "Synchronized NOTE missing from local Library")
        let localID = String(row.identifier.dropFirst("card.home.".count))
        tap("home.card.menu.\(localID)")
        tap("popup-menu.item.share")

        waitFor("screen.share-card", timeout: 20)
        waitFor("share-card.preview", timeout: 30)
        XCTAssertEqual(
            waitFor("share-card.artifact-id")
                .label
                .trimmingCharacters(in: .whitespacesAndNewlines),
            canonicalPreview.artifact.id
        )
        captureShareVisual("library-card-share-preview")

        tap("share-card.action")
        XCTAssertTrue(
            app.otherElements["ActivityListView"].waitForExistence(timeout: 20),
            "Native share sheet did not open after Go artifact pin"
        )
    }

    func testLibraryCardShareShowsRetryableErrorWhenCardDisappears() throws {
        let session = try requireSmokeSession()
        seedAppSession(session)
        let searchToken = "share-error-\(Int(Date().timeIntervalSince1970))"
        let cardID = try createPublicSmokeCard(
            token: session.token,
            searchToken: searchToken
        )

        launchAuthenticatedApp()
        tap("tab.library")
        waitFor("card.home.\(cardID)", timeout: 30)
        deleteSmokeCard(id: cardID, token: session.token)

        tap("home.card.menu.\(cardID)")
        tap("popup-menu.item.share")

        waitFor("screen.share-card", timeout: 20)
        waitFor("share-card.error", timeout: 30)
        XCTAssertEqual(
            waitFor("share-card.error-code")
                .label
                .trimmingCharacters(in: .whitespacesAndNewlines),
            "forbidden"
        )
        waitFor("share-card.retry")
        captureShareVisual("library-card-share-error")
    }

    func testPublicCardReportCreatesCanonicalGoCase() throws {
        let session = try requireSmokeSession()
        let targetSession = try requireSecondarySmokeSession()
        XCTAssertNotEqual(session.actorId, targetSession.actorId)
        seedAppSession(session)
        let searchToken = "report-\(Int(Date().timeIntervalSince1970))"
        let cardID = try createPublicSmokeCard(
            token: targetSession.token,
            searchToken: searchToken
        )
        defer {
            deleteSmokeCard(id: cardID, token: targetSession.token)
        }

        launchAuthenticatedApp()
        showExploreSearchResult(
            searchToken: searchToken,
            expectedCardId: cardID
        )
        tap("ellipsis")
        tap("popup-menu.item.report")

        waitFor("screen.content-report", timeout: 20)
        waitFor("content-report.reason")
        captureReportVisual("content-report-form")
        tap("content-report.submit")

        waitFor("content-report.submitted", timeout: 30)
        let reportID = waitFor("content-report.report-id")
            .label
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let report = try fetchSmokeReport(id: reportID, token: session.token)
        XCTAssertEqual(report.reportID, reportID)
        XCTAssertEqual(report.status, "OPEN")
        captureReportVisual("content-report-submitted")
    }

    func testPublicCardReportFailureKeepsRetryableDraft() throws {
        let session = try requireSmokeSession()
        let targetSession = try requireSecondarySmokeSession()
        seedAppSession(session)
        let searchToken = "report-error-\(Int(Date().timeIntervalSince1970))"
        let cardID = try createPublicSmokeCard(
            token: targetSession.token,
            searchToken: searchToken
        )

        launchAuthenticatedApp()
        showExploreSearchResult(
            searchToken: searchToken,
            expectedCardId: cardID
        )
        deleteSmokeCard(id: cardID, token: targetSession.token)
        tap("ellipsis")
        tap("popup-menu.item.report")
        waitFor("screen.content-report", timeout: 20)
        tap("content-report.submit")

        waitFor("content-report.error", timeout: 30)
        waitFor("content-report.retry")
        XCTAssertFalse(
            waitFor("content-report.error-code")
                .label
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .isEmpty
        )
        XCTAssertTrue(waitFor("content-report.reason").label.contains("Spam"))
        captureReportVisual("content-report-error")
    }

    func testPublicProfileReportCreatesCanonicalActorCase() throws {
        let session = try requireSmokeSession()
        let targetSession = try requireSecondarySmokeSession()
        seedAppSession(session)
        let searchToken = "actor-report-\(Int(Date().timeIntervalSince1970))"
        let cardID = try createPublicSmokeCard(
            token: targetSession.token,
            searchToken: searchToken
        )
        defer {
            deleteSmokeCard(id: cardID, token: targetSession.token)
        }

        launchAuthenticatedApp()
        showExploreSearchResult(
            searchToken: searchToken,
            expectedCardId: cardID
        )
        tapFirstHittableButton(label: "avatar")

        waitFor("screen.user-profile", timeout: 30)
        XCTAssertEqual(
            waitFor("user-profile.actor-id")
                .label
                .trimmingCharacters(in: .whitespacesAndNewlines),
            targetSession.actorId
        )
        tapFirstExistingButton(["user-profile.actions"], timeout: 20)
        let reportAction = app.buttons["Report this user"]
        XCTAssertTrue(reportAction.waitForExistence(timeout: 10))
        reportAction.tap()

        waitFor("screen.content-report", timeout: 20)
        tap("content-report.submit")
        waitFor("content-report.submitted", timeout: 30)
        let reportID = waitFor("content-report.report-id")
            .label
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let report = try fetchSmokeReport(id: reportID, token: session.token)
        XCTAssertEqual(report.reportID, reportID)
        XCTAssertEqual(report.status, "OPEN")
        captureReportVisual("actor-report-submitted")
    }

    func testOwnPublicProfileHidesSelfSocialActions() throws {
        let session = try requireSmokeSession()
        seedAppSession(session)
        launchProfileTestRoute(actorID: session.actorId)

        waitFor("screen.user-profile", timeout: 30)
        XCTAssertEqual(
            waitFor("user-profile.actor-id")
                .label
                .trimmingCharacters(in: .whitespacesAndNewlines),
            session.actorId
        )
        waitFor("user-profile.followers-count", timeout: 30)
        XCTAssertFalse(exists("user-profile.actions", timeout: 2))
        XCTAssertFalse(exists("user-profile.follow", timeout: 2))
        XCTAssertFalse(exists("user-profile.chat", timeout: 2))
        captureVisual("profile-own-no-self-actions")
    }

    func testPublicProfileFollowAndUnfollowCommitCanonicalCount() throws {
        let session = try requireSmokeSession()
        let target = try requireSecondarySmokeSession()
        XCTAssertNotEqual(session.actorId, target.actorId)
        try? setSmokeBlocked(
            actorID: target.actorId,
            token: session.token,
            blocked: false
        )
        try? setSmokeFollowing(
            actorID: target.actorId,
            token: session.token,
            following: false
        )
        defer {
            try? setSmokeFollowing(
                actorID: target.actorId,
                token: session.token,
                following: false
            )
        }

        let initial = try fetchSmokePublicProfile(
            actorID: target.actorId,
            token: session.token
        )
        XCTAssertFalse(initial.isFollowing)
        seedAppSession(session)
        launchProfileTestRoute(actorID: target.actorId)

        waitFor("screen.user-profile", timeout: 30)
        waitForProfileFollowValue("not-following")
        tap("user-profile.follow")
        waitForProfileFollowValue("following", timeout: 30)
        let followed = waitForSmokePublicProfile(
            actorID: target.actorId,
            token: session.token,
            isFollowing: true
        )
        XCTAssertEqual(followed.followerCount, initial.followerCount + 1)
        waitForAccessibilityValue(
            "user-profile.followers-count",
            value: "\(followed.followerCount)"
        )

        tap("user-profile.follow")
        waitForProfileFollowValue("not-following", timeout: 30)
        let unfollowed = waitForSmokePublicProfile(
            actorID: target.actorId,
            token: session.token,
            isFollowing: false
        )
        XCTAssertEqual(unfollowed.followerCount, initial.followerCount)
        captureVisual("profile-follow-round-trip")
    }

    func testFollowersListHonorsCanonicalPrivacy() throws {
        let session = try requireSmokeSession()
        let target = try requireSecondarySmokeSession()
        let originalPrivacy = try fetchSmokePrivacy(token: target.token)
        try? setSmokeBlocked(
            actorID: target.actorId,
            token: session.token,
            blocked: false
        )
        try setSmokePrivacy(token: target.token, showFollowLists: true)
        try ensureSmokeFollowing(
            actorID: target.actorId,
            token: session.token,
            following: true
        )
        defer {
            try? ensureSmokeFollowing(
                actorID: target.actorId,
                token: session.token,
                following: false
            )
            try? setSmokePrivacy(
                token: target.token,
                showFollowLists: originalPrivacy.showFollowLists
            )
        }

        seedAppSession(session)
        launchProfileTestRoute(actorID: target.actorId)
        waitFor("user-profile.followers-count", timeout: 30).tap()
        waitFor("screen.follow-list", timeout: 20)
        waitFor("follow-list.row.\(session.actorId)", timeout: 30)
        captureVisual("profile-followers-visible")

        app.terminate()
        try setSmokePrivacy(token: target.token, showFollowLists: false)
        app.launch()
        waitFor("user-profile.followers-count", timeout: 30).tap()
        waitFor("follow-list.private", timeout: 30)
        captureVisual("profile-followers-private")
    }

    func testAccountPrivacyLoadsAndPersistsCanonicalGoSetting() throws {
        let session = try requireSmokeSession()
        let original = try fetchSmokePrivacy(token: session.token)
        defer {
            try? setSmokePrivacy(
                token: session.token,
                showFollowLists: original.showFollowLists
            )
        }

        seedAppSession(session)
        launchAuthenticatedApp()
        tap("side-menu.open")
        tap("side-menu.settings")
        waitFor("screen.settings.loaded", timeout: 20)
        tap("settings.account-privacy")
        waitFor("screen.account-privacy", timeout: 20)

        let identifiers = [
            "show_follow_lists",
            "allow_follow",
            "show_email",
            "show_phone",
            "show_location",
            "show_birthday"
        ].map { "account-privacy.toggle.\($0)" }
        for identifier in identifiers {
            waitFor(identifier, timeout: 30)
        }

        let toggle = waitFor(
            "account-privacy.toggle.show_follow_lists",
            timeout: 30
        )
        let originalValue = original.showFollowLists ? "enabled" : "disabled"
        let changedValue = original.showFollowLists ? "disabled" : "enabled"
        XCTAssertEqual(toggle.value as? String, originalValue)

        XCTAssertTrue(toggle.isHittable)
        toggle.tap()
        waitForAccessibilityValue(
            "account-privacy.toggle.show_follow_lists",
            expected: changedValue,
            timeout: 20
        )
        waitForSmokePrivacy(
            token: session.token,
            showFollowLists: !original.showFollowLists
        )
        captureVisual("account-privacy-canonical-toggle")

        waitFor("account-privacy.toggle.show_follow_lists").tap()
        waitForAccessibilityValue(
            "account-privacy.toggle.show_follow_lists",
            expected: originalValue,
            timeout: 20
        )
        waitForSmokePrivacy(
            token: session.token,
            showFollowLists: original.showFollowLists
        )
    }

    func testBlockedUserPersistsAcrossRelaunchAndCanBeUnblocked() throws {
        let session = try requireSmokeSession()
        let target = try requireSecondarySmokeSession()
        try? setSmokeBlocked(
            actorID: target.actorId,
            token: session.token,
            blocked: false
        )
        defer {
            try? setSmokeBlocked(
                actorID: target.actorId,
                token: session.token,
                blocked: false
            )
        }

        seedAppSession(session)
        launchProfileTestRoute(actorID: target.actorId)
        waitFor("screen.user-profile", timeout: 30)
        tap("user-profile.actions")
        let blockAction = app.buttons["Block this user"]
        XCTAssertTrue(blockAction.waitForExistence(timeout: 10))
        blockAction.tap()
        let confirmation = app.alerts.buttons["Block"]
        XCTAssertTrue(confirmation.waitForExistence(timeout: 10))
        confirmation.tap()
        waitForSmokeBlockedActor(
            actorID: target.actorId,
            token: session.token,
            blocked: true
        )

        app.terminate()
        app.launchArguments.removeAll { $0 == "--ui-test-open-profile" }
        app.launchEnvironment.removeValue(
            forKey: "CHORAI_UI_TEST_PROFILE_ACTOR_ID"
        )
        launchAuthenticatedApp()
        tap("side-menu.open")
        tap("side-menu.settings")
        waitFor("screen.settings.loaded", timeout: 20)
        tap("settings.account-privacy")
        let blockedUsers = waitFor("account-privacy.blocked-users")
        for _ in 0..<6 where !blockedUsers.isHittable {
            app.swipeUp()
        }
        XCTAssertTrue(blockedUsers.isHittable)
        blockedUsers.tap()
        waitFor("screen.blocked-users", timeout: 20)
        waitFor("blocked-users.row.\(target.actorId)", timeout: 30)
        captureVisual("profile-blocked-users-restored")

        tap("blocked-users.unblock.\(target.actorId)")
        waitFor("blocked-users.empty", timeout: 30)
        waitForSmokeBlockedActor(
            actorID: target.actorId,
            token: session.token,
            blocked: false
        )
    }

    func testPublicProfileTransportFailureRemainsInline() throws {
        let session = try requireSmokeSession()
        let target = try requireSecondarySmokeSession()
        seedAppSession(session)
        app.launchEnvironment["CHORAI_API_BASE_URL"] = "http://127.0.0.1:1"
        launchProfileTestRoute(actorID: target.actorId)

        waitFor("screen.user-profile", timeout: 15)
        waitFor("user-profile.load-error", timeout: 20)
        XCTAssertFalse(
            app.alerts.firstMatch.waitForExistence(timeout: 2),
            "Profile transport errors should stay local to the profile screen"
        )
    }

    func testRecordIsAbsentAndLibraryPlusIsTheOnlyCreateEntry() throws {
        let session = try requireSmokeSession()
        seedAppSession(session)
        launchAuthenticatedApp()

        for tabId in ["tab.flow", "tab.library", "tab.chat"] {
            tap(tabId)
            XCTAssertFalse(
                exists("record.open", timeout: 1),
                "Record must be absent on \(tabId)"
            )
        }

        tap("tab.library")
        let create = waitFor("note.create", timeout: 15)
        XCTAssertTrue(create.isHittable)
        create.tap()
        waitFor("cardEditorContent", timeout: 15)
        closeNewNoteEditor()
    }

    func testRecommendedDetailCommentCreateAppearsInVisibleList() throws {
        app.launchArguments.append("--ui-test-open-recommended-detail")
        launchAuthenticatedApp()

        waitFor("screen.detail.loaded", timeout: 30)
        tap("detail.comment.open")
        waitFor("comment.popup", timeout: 15)

        let commentText = "iOS UI comment \(Int(Date().timeIntervalSince1970))"
        let input = app.textFields.firstMatch
        XCTAssertTrue(input.waitForExistence(timeout: 10), "Missing comment text field")
        input.tap()
        input.typeText(commentText)

        tapFirstExistingButton(["comment.send", "send"])
        waitForStaticText(commentText, timeout: 30)
    }

    func testRecommendedDetailSparkMenuOpensGoSparkResults() throws {
        let session = try requireSmokeSession()
        let sparkCardId = sparkSeedCardID
        openSparkFromDetail(cardID: sparkCardId, session: session)

        let sourceCardId = waitFor("spark.source.card-id", timeout: 10)
            .label
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(sourceCardId, sparkCardId)

        let activityID = sparkAnchorValue("spark.activity.id")
        let page = try fetchSparkActivity(activityID: activityID, token: session.token)
        let visibleID = sparkAnchorValue("spark.visible-card.id")
        XCTAssertTrue(
            page.orderedAssetIDs.contains(visibleID),
            "Visible Spark card \(visibleID) was not in Go activity \(activityID)"
        )
    }

    func testFirstRunInterestsLoadAndSaveCanonicalSelection() throws {
        let session = try requireSmokeSession()
        let original = try fetchSmokeInterests(token: session.token)
        let options = try fetchSmokeInterestOptions(token: session.token)
        guard options.count >= 2 else {
            throw XCTSkip("Local Go needs at least two canonical interest options")
        }

        defer {
            _ = try? saveSmokeInterests(original.domains, token: session.token)
        }

        _ = try saveSmokeInterests([options[0]], token: session.token)
        seedAppSession(session)
        launchInterestTestRoute()

        waitFor("screen.interests", timeout: 30)
        XCTAssertEqual(waitFor("interests.option.0").value as? String, "selected")
        tap("interests.option.1")
        tap("interests.next")
        waitFor("tab.flow", timeout: 30)

        let saved = try fetchSmokeInterests(token: session.token)
        XCTAssertEqual(Set(saved.domains), Set(options.prefix(2)))
        XCTAssertTrue(saved.interestSelectionCompleted)
    }

    func testFirstRunInterestsSkipDoesNotWrite() throws {
        let session = try requireSmokeSession()
        let original = try fetchSmokeInterests(token: session.token)
        seedAppSession(session)
        launchInterestTestRoute()

        waitFor("screen.interests", timeout: 30)
        tap("interests.skip")
        waitFor("tab.flow", timeout: 30)

        let after = try fetchSmokeInterests(token: session.token)
        XCTAssertEqual(after.domains, original.domains)
        XCTAssertEqual(
            after.interestSelectionCompleted,
            original.interestSelectionCompleted
        )
    }

    private func launchAuthenticatedApp() {
        let environment = ProcessInfo.processInfo.environment

        app.launchEnvironment["CHORAI_UI_TEST"] = "1"
        if let baseURL = environment["CHORAI_API_BASE_URL"], !baseURL.isEmpty {
            app.launchEnvironment["CHORAI_API_BASE_URL"] = baseURL
        }
        if app.launchEnvironment["CHORAI_UI_TEST_AUTH_TOKEN"] == nil,
           let token = environment["CHORAI_UI_TEST_AUTH_TOKEN"],
           !token.isEmpty {
            app.launchEnvironment["CHORAI_UI_TEST_AUTH_TOKEN"] = token
        }
        if app.launchEnvironment["CHORAI_UI_TEST_ACTOR_ID"] == nil,
           let actorId = environment["CHORAI_UI_TEST_ACTOR_ID"],
           !actorId.isEmpty {
            app.launchEnvironment["CHORAI_UI_TEST_ACTOR_ID"] = actorId
        }
        if app.launchEnvironment["CHORAI_UI_TEST_AUTH_TOKEN"] == nil,
           let session = fetchLocalSmokeSession() {
            app.launchEnvironment["CHORAI_UI_TEST_AUTH_TOKEN"] = session.token
            app.launchEnvironment["CHORAI_UI_TEST_ACTOR_ID"] = session.actorId
            app.launchEnvironment["CHORAI_UI_TEST_EMAIL"] = session.email
            app.launchEnvironment["CHORAI_UI_TEST_USERNAME"] = session.username
        }
        app.launch()

        if app.launchArguments.contains("--ui-test-open-recommended-detail") {
            return
        }

        if !exists("tab.flow", timeout: 10) {
            signInWithLocalSmokeUser()
        }
    }

    private func signInWithLocalSmokeUser() {
        let environment = ProcessInfo.processInfo.environment
        let email = environment["CHORAI_UI_TEST_EMAIL"] ?? "ios-smoke-a-20260619@example.com"
        let password = environment["CHORAI_UI_TEST_PASSWORD"] ?? "Password123"

        if exists("welcome.login", timeout: 5) {
            tap("welcome.login")
        }

        let emailField = waitFor("signin.email", timeout: 15)
        emailField.tap()
        emailField.typeText(email)

        let passwordField = waitFor("signin.password")
        passwordField.tap()
        passwordField.typeText(password)

        tap("signin.submit")
        waitFor("tab.flow", timeout: 30)
    }

    private func seedAppSession(_ session: SmokeSession) {
        app.launchEnvironment["CHORAI_UI_TEST_AUTH_TOKEN"] = session.token
        app.launchEnvironment["CHORAI_UI_TEST_ACTOR_ID"] = session.actorId
        app.launchEnvironment["CHORAI_UI_TEST_EMAIL"] = session.email
        app.launchEnvironment["CHORAI_UI_TEST_USERNAME"] = session.username
    }

    private func launchInterestTestRoute() {
        app.launchEnvironment["CHORAI_UI_TEST"] = "1"
        let environment = ProcessInfo.processInfo.environment
        if let baseURL = environment["CHORAI_API_BASE_URL"], !baseURL.isEmpty {
            app.launchEnvironment["CHORAI_API_BASE_URL"] = baseURL
        }
        app.launchArguments.append("--ui-test-open-interests")
        app.launch()
    }

    private func launchProfileTestRoute(actorID: String) {
        app.launchEnvironment["CHORAI_UI_TEST"] = "1"
        if let baseURL = ProcessInfo.processInfo.environment[
            "CHORAI_API_BASE_URL"
        ], app.launchEnvironment["CHORAI_API_BASE_URL"] == nil {
            app.launchEnvironment["CHORAI_API_BASE_URL"] = baseURL
        }
        app.launchEnvironment["CHORAI_UI_TEST_PROFILE_ACTOR_ID"] = actorID
        if !app.launchArguments.contains("--ui-test-open-profile") {
            app.launchArguments.append("--ui-test-open-profile")
        }
        app.launch()
    }

    private func waitForProfileFollowValue(
        _ expected: String,
        timeout: TimeInterval = 15,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        waitForAccessibilityValue(
            "user-profile.follow",
            value: expected,
            timeout: timeout,
            file: file,
            line: line
        )
    }

    private func waitForAccessibilityValue(
        _ identifier: String,
        value expected: String,
        timeout: TimeInterval = 15,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let element = waitFor(identifier, timeout: timeout, file: file, line: line)
        let predicate = NSPredicate(format: "value == %@", expected)
        let expectation = XCTNSPredicateExpectation(
            predicate: predicate,
            object: element
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [expectation], timeout: timeout),
            .completed,
            "Timed out waiting for \(identifier) value \(expected)",
            file: file,
            line: line
        )
    }

    private func launchChoraProfileFixture(mode: String) {
        if app.state != .notRunning {
            app.terminate()
        }
        app = XCUIApplication()
        app.launchArguments.append("--ui-test-chora-profile")
        app.launchEnvironment["CHORAI_CHORA_PROFILE_FIXTURE_MODE"] = mode
        app.launch()
        waitFor("screen.choraProfile")
    }

    private func launchInvitationCreditFixture(mode: String) {
        if app.state != .notRunning {
            app.terminate()
        }
        app = XCUIApplication()
        app.launchArguments.append("--ui-test-invitation-credits")
        app.launchEnvironment["CHORAI_INVITATION_CREDIT_FIXTURE_MODE"] = mode
        app.launch()
    }

    private func openInvitationCreditDetail(
        link: String,
        screen: String,
        empty: String,
        rowPrefix: String,
        error: String
    ) {
        let destination = waitFor(link)
        for _ in 0..<5 where !destination.isHittable {
            app.swipeUp()
        }
        XCTAssertTrue(destination.isHittable)
        destination.tap()

        waitFor(screen, timeout: 20)
        let terminalContent = app.descendants(matching: .any).matching(
            NSPredicate(
                format: "identifier == %@ OR identifier BEGINSWITH %@",
                empty,
                rowPrefix
            )
        ).firstMatch
        XCTAssertTrue(
            terminalContent.waitForExistence(timeout: 20),
            "Missing decoded content for \(screen)"
        )
        XCTAssertFalse(app.descendants(matching: .any)[error].exists)

        app.navigationBars.buttons.firstMatch.tap()
        waitFor("screen.invitation-credits", timeout: 10)
    }

    private func waitForLabel(
        _ identifier: String,
        expected: String,
        timeout: TimeInterval = 10,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let element = app.descendants(matching: .any)[identifier]
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label == %@", expected),
            object: element
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [expectation], timeout: timeout),
            .completed,
            "Timed out waiting for \(identifier) label \(expected)",
            file: file,
            line: line
        )
    }

    private func assertInvitationFixtureHasNoPendingRedemption() {
        XCTAssertFalse(app.descendants(matching: .any)["invitation-credits.redeem.pending"].exists)
        XCTAssertFalse(app.descendants(matching: .any)["invitation-credits.redeem.error"].exists)
        XCTAssertNotEqual(waitFor("invitation-credits.redeem.code").value as? String, "MixedCase09")
        XCTAssertFalse(waitFor("invitation-credits.redeem.submit").isEnabled)
    }

    private func submitInvitationFixtureCode(_ code: String) {
        waitFor("screen.invitation-credits")
        tap("invitation-credits.redeem.disclosure")
        let field = waitFor("invitation-credits.redeem.code")
        field.tap()
        field.typeText(code)
        app.swipeUp()
        let submit = waitFor("invitation-credits.redeem.submit")
        for _ in 0..<4 where !submit.isHittable {
            app.swipeUp()
        }
        XCTAssertTrue(submit.isHittable)
        submit.tap()
    }

    private func launchDiscoveryPathFixture(mode: String) {
        app.launchArguments.append("--ui-test-discovery-path")
        app.launchEnvironment["CHORAI_DISCOVERY_PATH_FIXTURE_MODE"] = mode
        app.launch()
    }

    private func launchCardEditorFixture(mode: String) {
        app.launchArguments.append("--ui-test-card-editor-shell")
        app.launchEnvironment["CHORAI_CARD_EDITOR_FIXTURE_MODE"] = mode
        app.launch()
        waitFor("screen.card-editor-shell")
        if mode != "blocked" {
            waitForEnabled(waitForButton("cardEditorLeadingAction"))
        }
    }

    @discardableResult
    private func waitForEnabled(
        _ element: XCUIElement,
        timeout: TimeInterval = 10,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> XCUIElement {
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "enabled == true"),
            object: element
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [expectation], timeout: timeout),
            .completed,
            "Timed out waiting for \(element) to become enabled",
            file: file,
            line: line
        )
        return element
    }

    private func assertPrimaryControl(
        _ element: XCUIElement,
        identifier: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertTrue(element.isHittable, "\(identifier) must be hittable", file: file, line: line)
        XCTAssertGreaterThanOrEqual(
            element.frame.width,
            44,
            "\(identifier) must be at least 44 points wide",
            file: file,
            line: line
        )
        XCTAssertGreaterThanOrEqual(
            element.frame.height,
            44,
            "\(identifier) must be at least 44 points tall",
            file: file,
            line: line
        )
    }

    private func assertReadingOrder(
        _ first: XCUIElement,
        before second: XCUIElement,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let sameLine = abs(first.frame.midY - second.frame.midY) < 4
        let ordered = sameLine
            ? first.frame.maxX <= second.frame.minX
            : first.frame.minY < second.frame.minY
        XCTAssertTrue(
            ordered,
            "Expected \(first.identifier) before \(second.identifier)",
            file: file,
            line: line
        )
    }

    private func waitForElementToDisappear(
        _ element: XCUIElement,
        timeout: TimeInterval = 10,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == false"),
            object: element
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [expectation], timeout: timeout),
            .completed,
            "Element still exists: \(element)",
            file: file,
            line: line
        )
    }

    private func replaceShortFixtureText(_ identifier: String, with text: String) {
        let field = waitFor(identifier)
        field.tap()
        RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        let currentLength = (field.value as? String)?.count ?? 0
        field.typeText(
            String(
                repeating: XCUIKeyboardKey.delete.rawValue,
                count: currentLength
            )
        )
        field.typeText(text)
        XCTAssertEqual(field.value as? String, text)
    }

    private func launchPrivateBetaEntry(
        fixture: String,
        storedCode: String? = nil
    ) {
        app.launchArguments.append("--ui-test-private-beta-entry")
        app.launchEnvironment[
            "CHORAI_PRIVATE_BETA_PREFLIGHT_FIXTURE"
        ] = fixture
        if let storedCode {
            app.launchEnvironment[
                "CHORAI_PRIVATE_BETA_STORED_CODE"
            ] = storedCode
        }
        app.launch()
    }

    @discardableResult
    private func waitFor(_ identifier: String, timeout: TimeInterval = 10, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        let element = systemTab(identifier) ?? app.descendants(matching: .any)[identifier]
        XCTAssertTrue(element.waitForExistence(timeout: timeout), "Missing accessibility identifier: \(identifier)", file: file, line: line)
        return element
    }

    @discardableResult
    private func waitForButton(
        _ identifier: String,
        timeout: TimeInterval = 10,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> XCUIElement {
        let button = systemTab(identifier) ?? app.buttons[identifier]
        XCTAssertTrue(
            button.waitForExistence(timeout: timeout),
            "Missing button accessibility identifier: \(identifier)",
            file: file,
            line: line
        )
        return button
    }

    @discardableResult
    private func waitForExactlyOneMergeTaskRail(
        timeout: TimeInterval = 10,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> XCUIElement {
        let rails = app.buttons.matching(identifier: "merge.task-rail")
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline, rails.count != 1 {
            RunLoop.current.run(until: Date().addingTimeInterval(0.1))
        }
        XCTAssertEqual(
            rails.count,
            1,
            "Expected exactly one visible Merge task rail",
            file: file,
            line: line
        )
        return rails.element(boundBy: 0)
    }

    @discardableResult
    private func waitForBackgroundDialogButton(
        _ identifier: String,
        timeout: TimeInterval = 10,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> XCUIElement {
        let backgroundDialogIdentifiers = [
            "cardEditorReplaceBackgroundButton",
            "cardEditorRemoveBackgroundButton",
            "cardEditorRestoreBackgroundButton",
        ]
        XCTAssertTrue(
            backgroundDialogIdentifiers.contains(identifier),
            "Unexpected background dialog identifier: \(identifier)",
            file: file,
            line: line
        )
        let button = app.buttons.matching(identifier: identifier).firstMatch
        XCTAssertTrue(
            button.waitForExistence(timeout: timeout),
            "Missing background dialog button: \(identifier)",
            file: file,
            line: line
        )
        return button
    }

    private func dismissBackgroundActionDialog(
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let visibleAction = waitForBackgroundDialogButton(
            "cardEditorRemoveBackgroundButton",
            file: file,
            line: line
        )
        let cancel = app.buttons["Cancel"]
        if cancel.waitForExistence(timeout: 2) {
            cancel.tap()
        } else {
            let dialog = app.sheets["Background"]
            XCTAssertTrue(
                dialog.waitForExistence(timeout: 2),
                "Missing native Background dialog container",
                file: file,
                line: line
            )
            let appFrame = app.frame
            let pointAbove = dialog.frame.minY - 20
            let outsideY = pointAbove > appFrame.minY + 1
                ? pointAbove
                : min(appFrame.maxY - 1, dialog.frame.maxY + 20)
            let normalizedPoint = CGVector(
                dx: (dialog.frame.midX - appFrame.minX) / appFrame.width,
                dy: (outsideY - appFrame.minY) / appFrame.height
            )
            RunLoop.current.run(until: Date().addingTimeInterval(0.6))
            app.coordinate(withNormalizedOffset: normalizedPoint).tap()
        }
        waitForElementToDisappear(
            visibleAction,
            file: file,
            line: line
        )
        XCTAssertTrue(
            waitForButton("cardEditorMoreButton", file: file, line: line)
                .isHittable,
            "More must be hittable after dismissing Background actions",
            file: file,
            line: line
        )
    }

    private func waitForEnabledButton(
        _ identifier: String,
        timeout: TimeInterval = 10,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> XCUIElement {
        let button = waitForButton(
            identifier,
            timeout: timeout,
            file: file,
            line: line
        )
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "isEnabled == true"),
            object: button
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [expectation], timeout: timeout),
            .completed,
            "Button never became enabled: \(identifier)",
            file: file,
            line: line
        )
        return button
    }

    private func waitForDifferentVisibleFlowCard(
        from initialCardId: String,
        timeout: TimeInterval = 10,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> String {
        let anchor = app.staticTexts["flow.visible-card.id"]
        let deadline = Date().addingTimeInterval(timeout)

        while Date() < deadline {
            let cardId = anchor.label.trimmingCharacters(in: .whitespacesAndNewlines)
            if anchor.exists, !cardId.isEmpty, cardId != initialCardId {
                return cardId
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }

        XCTFail("Flow did not advance from card \(initialCardId)", file: file, line: line)
        return initialCardId
    }

    private func flowVisibleCardID() -> String {
        anchorLabel("flow.visible-card.id")
    }

    private struct SmokeRecommendedRoute {
        let targetCardID: String
    }

    private func waitForRecommendedSmokeCardRoute(
        cardIDs: [String],
        token: String,
        timeout: TimeInterval,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> SmokeRecommendedRoute {
        let expectedIDs = Set(cardIDs)
        let deadline = Date().addingTimeInterval(timeout)
        var lastCardIDs: [String] = []
        var lastError: Error?
        var previousStableTriple: [String]?

        while Date() < deadline {
            do {
                var orderedCardIDs: [String] = []
                var seenCardIDs = Set<String>()
                var refreshToken: String?

                for _ in 0..<3 {
                    let page = try fetchRecommendedSmokePage(
                        token: token,
                        refreshToken: refreshToken
                    )
                    let countBeforePage = orderedCardIDs.count
                    for cardID in page.cardIDs
                    where seenCardIDs.insert(cardID).inserted {
                        orderedCardIDs.append(cardID)
                    }

                    guard orderedCardIDs.count > countBeforePage,
                          let nextToken = page.nextRefreshToken,
                          !nextToken.isEmpty else {
                        break
                    }
                    refreshToken = nextToken
                }
                if let rankedCard = orderedCardIDs.enumerated().first(where: {
                    expectedIDs.contains($0.element)
                        && $0.offset < 50
                        && $0.offset + 2 < orderedCardIDs.count
                }) {
                    let stableTriple = Array(
                        orderedCardIDs[rankedCard.offset...(rankedCard.offset + 2)]
                    )
                    if stableTriple == previousStableTriple {
                        return SmokeRecommendedRoute(
                            targetCardID: rankedCard.element
                        )
                    }
                    previousStableTriple = stableTriple
                } else {
                    previousStableTriple = nil
                }
                lastCardIDs = orderedCardIDs
            } catch {
                lastError = error
            }
            RunLoop.current.run(until: Date().addingTimeInterval(3))
        }

        XCTFail(
            "A fresh authored card with two successors did not become ranked; "
                + "created=\(cardIDs), last=\(lastCardIDs), "
                + "error=\(String(describing: lastError))",
            file: file,
            line: line
        )
        return SmokeRecommendedRoute(
            targetCardID: cardIDs.first ?? ""
        )
    }

    private func fetchRecommendedSmokePage(
        token: String,
        refreshToken: String?
    ) throws -> (cardIDs: [String], nextRefreshToken: String?) {
        let baseURL = UITestAPIConfiguration.baseURL
        guard var components = URLComponents(
            string: "\(baseURL)/api/v1/explore/recommended"
        ) else {
            throw URLError(.badURL)
        }
        components.queryItems = [URLQueryItem(name: "limit", value: "20")]
        if let refreshToken, !refreshToken.isEmpty {
            components.queryItems?.append(
                URLQueryItem(name: "refresh_token", value: refreshToken)
            )
        }
        guard let url = components.url else {
            throw URLError(.badURL)
        }

        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let data = try sendRawRequest(request)
        guard
            let response = try JSONSerialization.jsonObject(with: data)
                as? [String: Any],
            let cards = response["data"] as? [[String: Any]]
        else {
            throw NSError(
                domain: "ArcNoteUITests",
                code: 32,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Invalid recommended cards response"
                ]
            )
        }
        return (
            cards.compactMap { $0["id"] as? String },
            response["next_refresh_token"] as? String
        )
    }

    private func anchorLabel(_ identifier: String) -> String {
        waitFor(identifier, timeout: 30)
            .label
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func accessibilityValue(_ identifier: String) -> String {
        (waitFor(identifier, timeout: 30).value as? String) ?? ""
    }

    private func waitForAccessibilityValue(
        _ identifier: String,
        expected: String,
        timeout: TimeInterval = 15,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let element = app.descendants(matching: .any)[identifier]
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if (element.value as? String) == expected {
                return
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        }
        XCTFail(
            "Accessibility value for \(identifier) did not become \(expected)",
            file: file,
            line: line
        )
    }

    private func assertFocusedMergeBodyLineIsReadable(
        _ lineElement: XCUIElement,
        editor: XCUIElement,
        keyboard: XCUIElement,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(
            editor.value as? String,
            "Editing",
            file: file,
            line: line
        )
        XCTAssertTrue(keyboard.exists, file: file, line: line)
        XCTAssertTrue(lineElement.exists, file: file, line: line)
        XCTAssertTrue(
            lineElement.isHittable,
            "Focused Merge body line must remain readable and interactive; "
                + "line=\(lineElement.frame), editor=\(editor.frame), "
                + "keyboard=\(keyboard.frame)",
            file: file,
            line: line
        )
        XCTAssertGreaterThanOrEqual(
            lineElement.frame.minY,
            editor.frame.minY,
            file: file,
            line: line
        )
        XCTAssertLessThanOrEqual(
            lineElement.frame.maxY,
            min(editor.frame.maxY, keyboard.frame.minY - 8),
            "Focused Merge body line must remain fully above the keyboard; "
                + "line=\(lineElement.frame), editor=\(editor.frame), "
                + "keyboard=\(keyboard.frame)",
            file: file,
            line: line
        )
    }

    private func openSparkFromDetail(
        cardID: String,
        session: SmokeSession
    ) {
        seedAppSession(session)
        app.launchEnvironment["CHORAI_UI_TEST_DETAIL_CARD_ID"] = cardID
        app.launchEnvironment["CHORAI_UI_TEST_SPARK_SESSION_SCOPE"] = sparkSessionScope
        launchAuthenticatedApp()

        navigateToSparkFromFlow(cardID: cardID)
    }

    private func openFlowSparkWithResults(
        startingCardID: String,
        maxAttempts: Int = 6,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        var cardID = startingCardID

        for _ in 0..<maxAttempts {
            tap("flow.spark.\(cardID)", file: file, line: line)
            if waitForSparkLoadedOrTerminal(file: file, line: line) {
                return
            }

            tap("spark.back", file: file, line: line)
            waitFor("screen.flow.content", timeout: 30, file: file, line: line)
            waitFor("flow.card.\(cardID)", file: file, line: line).swipeLeft()
            cardID = waitForDifferentVisibleFlowCard(
                from: cardID,
                timeout: 30,
                file: file,
                line: line
            )
            waitFor(
                "flow.spark.\(cardID)",
                timeout: 20,
                file: file,
                line: line
            )
        }

        XCTFail(
            "Flow did not yield a Spark result after \(maxAttempts) cards",
            file: file,
            line: line
        )
    }

    private func waitForSparkLoadedOrTerminal(
        timeout: TimeInterval = 90,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        let loaded = app.descendants(matching: .any)["screen.spark.loaded"]
        let empty = app.descendants(matching: .any)["screen.spark.empty"]
        let failed = app.descendants(matching: .any)["screen.spark.error"]

        while Date() < deadline {
            if loaded.exists { return true }
            if empty.exists || failed.exists { return false }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        }

        XCTFail(
            "Spark did not reach loaded, empty, or failed state",
            file: file,
            line: line
        )
        return false
    }

    private func mergeCandidateSearchQuery(
        for card: SmokeCardResponse.SmokeCardData
    ) -> String {
        let asciiTokens = card.content
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { token in
                token.count >= 6
                    && token.unicodeScalars.allSatisfy { $0.isASCII }
            }
        let token = asciiTokens.max { $0.count < $1.count }
            ?? card.title
            ?? card.id
        return String(token.prefix(24))
    }

    private func navigateToSparkFromFlow(cardID: String) {
        openSparkRouteFromFlow(cardID: cardID)
        waitFor("screen.spark.loaded", timeout: 90)
    }

    private func openSparkRouteFromFlow(cardID: String) {
        waitFor("screen.flow.content", timeout: 30)
        tap("explore.card-detail")
        waitFor("screen.detail.loaded", timeout: 30)
        XCTAssertEqual(
            waitFor("screen.detail.card-id")
                .label
                .trimmingCharacters(in: .whitespacesAndNewlines),
            cardID
        )
        tap("detail.menu.open")
        tap("popup-menu.item.spark")
    }

    private func prepareSparkVisualApp(
        session: SmokeSession,
        cardID: String,
        suffix: String,
        environment: [String: String]
    ) {
        if app.state != .notRunning {
            app.terminate()
        }
        app = XCUIApplication()
        sparkSessionScope = "\(name).\(suffix).\(UUID().uuidString)"
        seedAppSession(session)
        app.launchEnvironment["CHORAI_UI_TEST_DETAIL_CARD_ID"] = cardID
        app.launchEnvironment[
            "CHORAI_UI_TEST_SPARK_SESSION_SCOPE"
        ] = sparkSessionScope
        for (key, value) in environment {
            app.launchEnvironment[key] = value
        }
        launchAuthenticatedApp()
    }

    private func captureSparkVisual(_ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func captureMergeVisual(_ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "merge-\(name)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func matchingPixelCount(
        in element: XCUIElement,
        normalizedRect: CGRect,
        matching predicate: (UInt8, UInt8, UInt8, UInt8) -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> Int {
        guard let inputImage = CIImage(
            data: element.screenshot().pngRepresentation
        ) else {
            XCTFail("Could not decode the element screenshot", file: file, line: line)
            return 0
        }

        let extent = inputImage.extent
        let crop = CGRect(
            x: extent.minX + normalizedRect.minX * extent.width,
            y: extent.minY + (1 - normalizedRect.maxY) * extent.height,
            width: normalizedRect.width * extent.width,
            height: normalizedRect.height * extent.height
        ).integral
        let width = Int(crop.width)
        let height = Int(crop.height)
        var rgba = [UInt8](repeating: 0, count: width * height * 4)
        CIContext(options: [.workingColorSpace: NSNull()]).render(
            inputImage,
            toBitmap: &rgba,
            rowBytes: width * 4,
            bounds: crop,
            format: .RGBA8,
            colorSpace: CGColorSpace(name: CGColorSpace.sRGB)
        )

        var count = 0
        for offset in stride(from: 0, to: rgba.count, by: 4) {
            if predicate(
                rgba[offset],
                rgba[offset + 1],
                rgba[offset + 2],
                rgba[offset + 3]
            ) {
                count += 1
            }
        }
        return count
    }

    private func averageLuminance(
        of element: XCUIElement,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> CGFloat {
        guard let inputImage = CIImage(
            data: element.screenshot().pngRepresentation
        ) else {
            XCTFail("Could not decode the element screenshot", file: file, line: line)
            return 1
        }
        guard let filter = CIFilter(
            name: "CIAreaAverage",
            parameters: [
                kCIInputImageKey: inputImage,
                kCIInputExtentKey: CIVector(cgRect: inputImage.extent),
            ]
        ), let outputImage = filter.outputImage else {
            XCTFail("Could not average the element screenshot", file: file, line: line)
            return 1
        }

        var rgba = [UInt8](repeating: 0, count: 4)
        CIContext(options: [.workingColorSpace: NSNull()]).render(
            outputImage,
            toBitmap: &rgba,
            rowBytes: 4,
            bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
            format: .RGBA8,
            colorSpace: CGColorSpace(name: CGColorSpace.sRGB)
        )

        let red = CGFloat(rgba[0]) / 255
        let green = CGFloat(rgba[1]) / 255
        let blue = CGFloat(rgba[2]) / 255
        return (0.2126 * red) + (0.7152 * green) + (0.0722 * blue)
    }

    private func captureShareVisual(_ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func captureReportVisual(_ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func renderedTextFrame(containing text: String) throws -> CGRect {
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.recognitionLanguages = ["en-US"]
        request.usesLanguageCorrection = false
        let shot = app.screenshot()
        try VNImageRequestHandler(cgImage: XCTUnwrap(shot.image.cgImage)).perform([request])
        for observation in request.results ?? [] {
            guard let candidate = observation.topCandidates(1).first,
                  let range = candidate.string.range(of: text),
                  let box = try candidate.boundingBox(for: range)?.boundingBox else { continue }
            let window = app.windows.firstMatch.frame
            return CGRect(x: window.minX + box.minX * window.width,
                          y: window.minY + (1 - box.maxY) * window.height,
                          width: box.width * window.width, height: box.height * window.height)
        }
        let evidence = XCTAttachment(screenshot: shot)
        evidence.name = "Missing rendered text: \(text)"
        evidence.lifetime = .keepAlways
        add(evidence)
        return try XCTUnwrap(nil as CGRect?, "The actual edited text must be readable in the screenshot")
    }

    private func captureVisual(_ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func assertEqualTabBarHitRegions(
        _ tabs: [XCUIElement],
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        guard let reference = tabs.first else {
            XCTFail("Expected at least one tab", file: file, line: line)
            return
        }

        XCTAssertGreaterThanOrEqual(
            reference.frame.height,
            44,
            file: file,
            line: line
        )
        for tab in tabs.dropFirst() {
            XCTAssertEqual(
                tab.frame.width,
                reference.frame.width,
                accuracy: 1,
                file: file,
                line: line
            )
            XCTAssertEqual(
                tab.frame.height,
                reference.frame.height,
                accuracy: 1,
                file: file,
                line: line
            )
            XCTAssertEqual(
                tab.frame.midY,
                reference.frame.midY,
                accuracy: 1,
                file: file,
                line: line
            )
        }
    }

    private func waitForSessionPhase(
        _ expected: String,
        timeout: TimeInterval,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let deadline = Date().addingTimeInterval(timeout)
        let phase = app.descendants(matching: .any)["auth.session.phase"]
        var lastPhase = "missing"
        while Date() < deadline {
            if phase.exists {
                lastPhase = phase.label.trimmingCharacters(
                    in: .whitespacesAndNewlines
                )
                if lastPhase == expected {
                    return
                }
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        XCTFail(
            "Session phase did not become \(expected); last phase: \(lastPhase)",
            file: file,
            line: line
        )
    }

    private func waitForOnboardingAnchor(
        _ identifier: String,
        value expected: String,
        timeout: TimeInterval = 20,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let deadline = Date().addingTimeInterval(timeout)
        let anchor = app.descendants(matching: .any)[identifier]
        var lastValue = "missing"
        while Date() < deadline {
            if anchor.exists {
                lastValue = anchor.label.trimmingCharacters(
                    in: .whitespacesAndNewlines
                )
                if lastValue == expected {
                    return
                }
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        XCTFail(
            "\(identifier) did not become \(expected); last value: \(lastValue)",
            file: file,
            line: line
        )
    }

    private func mergeAnchorValue(
        _ identifier: String,
        timeout: TimeInterval = 10,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> String {
        waitFor(identifier, timeout: timeout, file: file, line: line)
            .label
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func sparkAnchorValue(
        _ identifier: String,
        timeout: TimeInterval = 10,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> String {
        waitFor(identifier, timeout: timeout, file: file, line: line)
            .label
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private func waitForDifferentSparkCard(
        from initialCardID: String,
        timeout: TimeInterval = 15,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> String {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let current = app.staticTexts["spark.visible-card.id"]
                .label
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !current.isEmpty, current != initialCardID {
                return current
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        XCTFail("Spark did not advance from \(initialCardID)", file: file, line: line)
        return initialCardID
    }

    private func waitForDifferentSparkActivity(
        from initialActivityID: String,
        timeout: TimeInterval,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> String {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let current = app.staticTexts["spark.activity.id"]
                .label
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if !current.isEmpty, current != initialActivityID,
               exists("screen.spark.loaded", timeout: 0.2) {
                return current
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        XCTFail("Spark did not create a child activity", file: file, line: line)
        return initialActivityID
    }

    private func waitForSparkActivity(
        _ expectedActivityID: String,
        timeout: TimeInterval,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            let current = app.staticTexts["spark.activity.id"]
                .label
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if current == expectedActivityID,
               exists("screen.spark.loaded", timeout: 0.2) {
                return
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        XCTFail(
            "Spark did not restore activity \(expectedActivityID)",
            file: file,
            line: line
        )
    }

    private func waitForUnfavoritedSparkResult(
        token: String,
        maximumAttempts: Int = 10,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> String {
        for _ in 0..<maximumAttempts {
            let resultID = sparkAnchorValue(
                "spark.visible-card.id",
                timeout: 30,
                file: file,
                line: line
            )
            if try !fetchAssetStatus(kind: "favorites", id: resultID, token: token) {
                return resultID
            }
            waitFor("spark.card.\(resultID)", file: file, line: line).swipeLeft()
            _ = waitForDifferentSparkCard(from: resultID, file: file, line: line)
        }
        throw XCTSkip("No unfavorited Spark result was available")
    }

    private func waitForCompactUnfavoritedSparkResult(
        token: String,
        maximumContentLength: Int = 900,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> String {
        for _ in 0..<12 {
            let resultID = waitFor(
                "spark.visible-card.id",
                timeout: 30,
                file: file,
                line: line
            ).label.trimmingCharacters(in: .whitespacesAndNewlines)
            let card = try fetchSmokeCard(id: resultID, token: token)
            let isFavorite = try fetchAssetStatus(
                kind: "favorites",
                id: resultID,
                token: token
            )
            if !isFavorite, card.content.count <= maximumContentLength {
                return resultID
            }

            waitFor(
                "spark.card.\(resultID)",
                file: file,
                line: line
            ).swipeLeft()
            _ = waitForDifferentSparkCard(
                from: resultID,
                file: file,
                line: line
            )
        }

        throw XCTSkip("No compact unfavorited Spark result was available")
    }

    private func waitForUnfavoritedFlowCard(
        token: String,
        maximumAttempts: Int = 10,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> String {
        for _ in 0..<maximumAttempts {
            let cardId = waitFor("flow.visible-card.id", timeout: 30, file: file, line: line)
                .label
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if app.buttons["flow.favorite.\(cardId)"].exists,
               try !fetchAssetStatus(kind: "favorites", id: cardId, token: token) {
                return cardId
            }

            waitFor("flow.card.\(cardId)", file: file, line: line).swipeLeft()
            _ = waitForDifferentVisibleFlowCard(from: cardId, file: file, line: line)
        }

        throw XCTSkip("No unfavorited recommendation was available for the Flow save test")
    }

    private func tap(_ identifier: String, file: StaticString = #filePath, line: UInt = #line) {
        let element = waitFor(identifier, file: file, line: line)
        XCTAssertTrue(element.isHittable, "Identifier is not hittable: \(identifier)", file: file, line: line)
        element.tap()
    }

    private func tapButton(_ identifier: String, file: StaticString = #filePath, line: UInt = #line) {
        let button = waitForButton(identifier, file: file, line: line)
        XCTAssertTrue(button.isHittable, "Button is not hittable: \(identifier)", file: file, line: line)
        button.tap()
    }

    private func exists(_ identifier: String, timeout: TimeInterval) -> Bool {
        (systemTab(identifier) ?? app.descendants(matching: .any)[identifier]).waitForExistence(timeout: timeout)
    }

    private func systemTab(_ identifier: String) -> XCUIElement? {
        // Native TabView exposes the system button's title, not its Label's ID.
        let titles = ["tab.flow": "Curator", "tab.library": "Library", "tab.chat": "Chat"]
        return titles[identifier].map { app.tabBars.buttons[$0] }
    }

    private func openExploreSearchMode(file: StaticString = #filePath, line: UInt = #line) {
        if exists("explore.search.open", timeout: 2) {
            tap("explore.search.open", file: file, line: line)
        } else if exists("explore.search.open.test-hook", timeout: 2) {
            tap("explore.search.open.test-hook", file: file, line: line)
        } else {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.92, dy: 0.09)).tap()
        }

        _ = waitFor("explore.search.input", timeout: 10, file: file, line: line)
    }

    private func pasteFixtureMarker(_ marker: String) {
        UIPasteboard.general.setItems([["public.utf8-plain-text": marker]], options: [
            .localOnly: true, .expirationDate: Date().addingTimeInterval(90)
        ])
        let point = waitFor("cardEditorBodyWebView").coordinate(withNormalizedOffset: CGVector(dx: 0.22, dy: 0.10))
        point.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 10))
        point.press(forDuration: 1.0)
        let paste = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "Paste")).firstMatch
        XCTAssertTrue(paste.waitForExistence(timeout: 5))
        paste.tap()
    }

    private func typeInCardEditorBody(
        _ text: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let body = waitFor(
            "cardEditorBodyWebView",
            timeout: 20,
            file: file,
            line: line
        )
        body.coordinate(
            withNormalizedOffset: CGVector(dx: 0.22, dy: 0.10)
        ).tap()
        XCTAssertTrue(
            app.keyboards.firstMatch.waitForExistence(timeout: 10),
            "The body editor never accepted focus",
            file: file,
            line: line
        )
        app.typeText(text)
    }

    private func dismissCardEditorKeyboardWithVerticalDrag(
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let keyboard = app.keyboards.firstMatch
        XCTAssertTrue(
            keyboard.exists,
            "Expected the Card Editor keyboard before dismissing it",
            file: file,
            line: line
        )

        let body = waitFor(
            "cardEditorBodyWebView",
            timeout: 10,
            file: file,
            line: line
        )
        let formattingBar = waitFor(
            "cardEditorFormattingBar",
            timeout: 10,
            file: file,
            line: line
        )
        let startY = min(
            body.frame.maxY - 12,
            formattingBar.frame.minY - 24,
            app.frame.maxY - 24
        )
        XCTAssertGreaterThan(
            startY,
            body.frame.minY + 24,
            "The vertical dismissal drag must start inside the editor body",
            file: file,
            line: line
        )
        let origin = app.coordinate(
            withNormalizedOffset: CGVector(dx: 0, dy: 0)
        )
        let start = origin.withOffset(
            CGVector(dx: body.frame.midX, dy: startY)
        )
        let end = origin.withOffset(
            CGVector(dx: body.frame.midX, dy: startY - 96)
        )
        start.press(forDuration: 0.05, thenDragTo: end)

        let viewportBottom = app.frame.maxY
        let expectation = XCTNSPredicateExpectation(
            predicate: NSPredicate { evaluatedObject, _ in
                guard let element = evaluatedObject as? XCUIElement else {
                    return false
                }
                return !element.exists || element.frame.minY >= viewportBottom
            },
            object: keyboard
        )
        XCTAssertEqual(
            XCTWaiter.wait(for: [expectation], timeout: 10),
            .completed,
            "The Card Editor keyboard must leave the visible viewport",
            file: file,
            line: line
        )
    }

    private func tapCardEditorNonEditorGutter(
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let content = waitFor(
            "cardEditorContent",
            file: file,
            line: line
        )
        let tags = waitFor(
            "cardEditorTagsRow",
            file: file,
            line: line
        )
        let gutterX = app.frame.minX + 8
        let gutterY = (content.frame.maxY + tags.frame.minY) / 2
        XCTAssertLessThan(
            gutterX,
            content.frame.minX,
            "The tag completion tap must land in the shell gutter, not the body editor",
            file: file,
            line: line
        )
        XCTAssertLessThan(
            content.frame.maxY,
            gutterY,
            "The shell gutter must stay below the body editor",
            file: file,
            line: line
        )
        XCTAssertLessThan(
            gutterY,
            tags.frame.minY,
            "The shell gutter must stay above the metadata controls",
            file: file,
            line: line
        )
        let origin = app.coordinate(
            withNormalizedOffset: CGVector(dx: 0, dy: 0)
        )
        origin.withOffset(CGVector(dx: gutterX, dy: gutterY)).tap()
    }

    private func cardEditorFixtureLinkIdentifier(
        _ targetID: String,
        sourceID: String = "ast_fixture_source"
    ) -> String {
        "cardEditorLink.\(sourceID)--\(targetID)"
    }

    private func cardEditorFixtureRemoveLinkIdentifier(
        _ targetID: String,
        sourceID: String = "ast_fixture_source"
    ) -> String {
        "cardEditorRemoveLink.\(sourceID)--\(targetID)"
    }

    private func assertRenderedEditorParagraph(_ text: String, file: StaticString = #filePath, line: UInt = #line) {
        let web = waitFor("cardEditorBodyWebView", timeout: 15)
        let paragraph = web.descendants(matching: .any).matching(NSPredicate(format: "label == %@ OR value == %@", text, text)).firstMatch
        XCTAssertTrue(paragraph.waitForExistence(timeout: 10), "Reopened editor did not render its exact accepted paragraph", file: file, line: line)
    }

    private func appendToCardEditorParagraph(_ suffix: String, after text: String) {
        let body = waitFor("cardEditorBodyWebView", timeout: 15)
        let paragraph = body.descendants(matching: .any)
            .matching(NSPredicate(format: "label == %@ OR value == %@", text, text)).firstMatch
        XCTAssertTrue(paragraph.waitForExistence(timeout: 10))
        // Tap below the text while the keyboard is hidden to place the caret
        // after the paragraph. Retapping after focus can hit the formatting bar
        // covering the lower part of the WebView's accessibility frame.
        XCTAssertFalse(app.keyboards.firstMatch.exists)
        paragraph.coordinate(withNormalizedOffset: CGVector(dx: 0.99, dy: 0.90)).tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 8))
        app.typeText(suffix)
    }

    private func replaceCardEditorBody(
        with text: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let body = waitFor(
            "cardEditorBodyWebView",
            timeout: 20,
            file: file,
            line: line
        )
        body.coordinate(
            withNormalizedOffset: CGVector(dx: 0.22, dy: 0.10)
        ).tap()
        XCTAssertTrue(
            app.keyboards.firstMatch.waitForExistence(timeout: 10),
            "The body editor never accepted focus",
            file: file,
            line: line
        )
        app.typeKey("a", modifierFlags: .command)
        app.typeText(text)
    }

    private func saveCardEditor(
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let leading = waitForButton(
            "cardEditorLeadingAction",
            file: file,
            line: line
        )
        XCTAssertTrue(
            ["Save note", "Retry saving note"].contains(leading.label),
            "Expected a commit action, got \(leading.label)",
            file: file,
            line: line
        )
        leading.tap()
        waitForLabel(
            "cardEditorLeadingAction",
            expected: "Close note",
            timeout: 30,
            file: file,
            line: line
        )
    }

    private func finishOnboardingNote(
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let leading = waitForButton(
            "cardEditorLeadingAction",
            file: file,
            line: line
        )
        XCTAssertTrue(
            ["Save note", "Retry saving note", "Close note"].contains(leading.label),
            "Expected an explicit finish action, got \(leading.label)",
            file: file,
            line: line
        )
        leading.tap()
        waitForMissing(
            "cardEditorContent",
            timeout: 30,
            file: file,
            line: line
        )
    }

    private func closeNewNoteEditor(
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let leading = waitForButton(
            "cardEditorLeadingAction",
            file: file,
            line: line
        )
        if leading.label != "Close note" {
            saveCardEditor(file: file, line: line)
        }
        waitForButton(
            "cardEditorLeadingAction",
            file: file,
            line: line
        ).tap()
        waitForMissing("cardEditorContent", timeout: 30, file: file, line: line)
    }

    private func showExploreSearchResult(searchToken: String, expectedCardId: String, file: StaticString = #filePath, line: UInt = #line) {
        waitFor("tab.flow", file: file, line: line)
        waitFor("screen.flow.content", timeout: 20, file: file, line: line)
        openExploreSearchMode(file: file, line: line)

        let input = waitFor("explore.search.input", file: file, line: line)
        input.tap()
        input.typeText(searchToken)
        input.typeText("\n")

        waitFor("explore.search.results", timeout: 30, file: file, line: line)
        let resultCardId = waitFor("explore.search.result.card-id", timeout: 10, file: file, line: line)
            .label
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(resultCardId, expectedCardId, file: file, line: line)
    }

    private func tapFirstExistingButton(_ identifiers: [String], timeout: TimeInterval = 10, file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(timeout)
        var candidate: XCUIElement?

        while Date() < deadline {
            for identifier in identifiers {
                let button = app.buttons[identifier]
                if button.exists {
                    candidate = button
                    if button.isHittable {
                        button.tap()
                        return
                    }
                }
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }

        if let candidate {
            XCTAssertTrue(candidate.isHittable, "Button is not hittable: \(candidate)", file: file, line: line)
        } else {
            let identifierList = identifiers.joined(separator: ", ")
            XCTFail("Missing button identifiers: \(identifierList)", file: file, line: line)
        }
    }

    private func tapFirstHittableButton(
        label: String,
        timeout: TimeInterval = 10,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let deadline = Date().addingTimeInterval(timeout)
        let query = app.buttons.matching(
            NSPredicate(format: "label == %@", label)
        )

        while Date() < deadline {
            for index in 0..<query.count {
                let button = query.element(boundBy: index)
                if button.isHittable {
                    button.tap()
                    return
                }
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }

        XCTFail("Missing hittable button with label: \(label)", file: file, line: line)
    }

    private func replaceText(_ identifier: String, with text: String, file: StaticString = #filePath, line: UInt = #line) {
        let element = waitFor(identifier, timeout: 10, file: file, line: line)
        XCTAssertTrue(element.isHittable, "Identifier is not hittable: \(identifier)", file: file, line: line)
        element.tap()
        RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        app.typeKey("a", modifierFlags: .command)
        app.typeKey(.delete, modifierFlags: [])
        let remaining = (element.value as? String) ?? ""
        let placeholder = element.placeholderValue ?? ""
        if !remaining.isEmpty && remaining != placeholder {
            element.tap()
            element.typeText(
                String(
                    repeating: XCUIKeyboardKey.delete.rawValue,
                    count: remaining.count
                )
            )
            let uncleared = (element.value as? String) ?? ""
            if !uncleared.isEmpty && uncleared != placeholder {
                XCTFail(
                    "Could not clear text for \(identifier)",
                    file: file,
                    line: line
                )
                return
            }
        }
        app.typeText(text)
        XCTAssertEqual(
            element.value as? String ?? "",
            text,
            "Could not replace text for \(identifier)",
            file: file,
            line: line
        )
    }

    private func dismissKeyboard() {
        if app.keyboards.firstMatch.exists {
            app.typeText("\n")
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        }
    }

    @discardableResult
    private func waitForEditorCardAction(
        _ identifier: String,
        timeout: TimeInterval = 10,
        requireEnabled: Bool = true,
        requireHittable: Bool = false,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> XCUIElement {
        let action = app.buttons[identifier].firstMatch
        XCTAssertTrue(
            action.waitForExistence(timeout: timeout),
            "Missing Card Actions entry: \(identifier)",
            file: file,
            line: line
        )
        if requireEnabled {
            _ = waitForEnabled(
                action,
                timeout: timeout,
                file: file,
                line: line
            )
        }
        if requireHittable {
            let deadline = Date().addingTimeInterval(timeout)
            while Date() < deadline && !action.isHittable {
                RunLoop.current.run(until: Date().addingTimeInterval(0.1))
            }
            XCTAssertTrue(
                action.isHittable,
                "Card Actions entry is not hittable: \(identifier)",
                file: file,
                line: line
            )
        }
        return action
    }

    private func editorActionButtons(
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> [XCUIElement] {
        let identifiers = [
            "cardEditorBackgroundButton", "cardEditorActionSpark",
            "cardEditorActionMerge", "cardEditorActionShare", "cardEditorActionLink",
            "cardEditorActionRoot", "cardEditorActionRemove", "cardEditorActionPin",
        ]
        return identifiers.map {
            waitForEditorCardAction($0, timeout: 10, requireHittable: true, file: file, line: line)
        }
    }

    private func assertEditorActionsInsideWindow(
        _ actions: [XCUIElement],
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertEqual(Set(actions.map(\.identifier)).count, 8, file: file, line: line)
        let window = app.frame.insetBy(dx: -1, dy: -1)
        for action in actions {
            XCTAssertTrue(action.isHittable, action.identifier, file: file, line: line)
            XCTAssertTrue(window.contains(action.frame), action.identifier, file: file, line: line)
            XCTAssertGreaterThan(action.frame.height, 0, file: file, line: line)
            // System Menu owns its row metrics; custom controls keep separate 44 pt checks.
        }
    }

    private func beginCardEditorTagEntryFromTools(file: StaticString = #filePath, line: UInt = #line) {
        waitForEnabledButton("cardEditorTools", timeout: 20, file: file, line: line).tap()
        waitForEnabledButton("cardEditorToolsAddTag", timeout: 10, file: file, line: line).tap()
        _ = waitFor("cardEditorTagInput", file: file, line: line)
    }

    private func openEditorCardActions(file: StaticString = #filePath, line: UInt = #line) {
        _ = waitFor("cardEditorTools", timeout: 20, file: file, line: line)
        waitForEnabledButton("cardEditorMoreButton", timeout: 20, file: file, line: line).tap()
        _ = waitForButton("cardEditorActionSpark", file: file, line: line)
    }

    private func dismissEditorCardActions(file: StaticString = #filePath, line: UInt = #line) {
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.02, dy: 0.5)).tap()
        waitForMissing("cardEditorActionSpark", file: file, line: line)
    }

    private func dismissActionBoxFromBackdrop(
        surfaceIdentifier: String,
        overlayIdentifier: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let surface = waitFor(
            surfaceIdentifier,
            timeout: 10,
            file: file,
            line: line
        )
        let appFrame = app.frame
        let pointAbove = surface.frame.minY - 20
        let outsideY = pointAbove > appFrame.minY + 1
            ? pointAbove
            : min(appFrame.maxY - 1, surface.frame.maxY + 20)
        let normalizedPoint = CGVector(
            dx: (surface.frame.midX - appFrame.minX) / appFrame.width,
            dy: (outsideY - appFrame.minY) / appFrame.height
        )

        RunLoop.current.run(until: Date().addingTimeInterval(0.6))
        app.coordinate(withNormalizedOffset: normalizedPoint).tap()
        waitForMissing(
            overlayIdentifier,
            timeout: 10,
            file: file,
            line: line
        )
    }

    private func tapBackgroundDialogAction(_ identifier: String) {
        let button = app.sheets["Background"].buttons.matching(identifier: identifier).firstMatch
        XCTAssertTrue(button.waitForExistence(timeout: 8))
        button.tap()
    }

    private func waitForBackgroundProof(_ element: XCUIElement, counts: String, state: String) {
        let ready = XCTNSPredicateExpectation(predicate: NSPredicate(format: "label CONTAINS %@ AND label CONTAINS %@", counts, state), object: element)
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 10), .completed, element.label)
    }

    private func revealEditorBackgroundButton(
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> XCUIElement {
        openEditorCardActions(file: file, line: line)
        return waitForEditorCardAction(
            "cardEditorBackgroundButton",
            requireHittable: true,
            file: file,
            line: line
        )
    }

    private func tapEditProfileSave(file: StaticString = #filePath, line: UInt = #line) {
        let saveButton = waitForButton(
            "edit-profile.save",
            timeout: 10,
            file: file,
            line: line
        )
        XCTAssertTrue(
            saveButton.isHittable,
            "Edit profile Save must be inside the tappable safe area",
            file: file,
            line: line
        )
        saveButton.tap()
    }

    private func launchLiveProfileSettingsFixture(
        session: SmokeSession,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        seedAppSession(session)
        app.launchEnvironment["CHORAI_UI_TEST"] = "1"
        app.launchEnvironment["CHORAI_API_BASE_URL"] =
            UITestAPIConfiguration.baseURL
        app.launchArguments.append("--ui-test-settings-live-profile")
        app.launch()
        waitFor("screen.settings.loaded", timeout: 20, file: file, line: line)
        let personalData = waitFor(
            "settings.personal-data",
            timeout: 10,
            file: file,
            line: line
        )
        for _ in 0..<4 where !personalData.isHittable {
            app.swipeUp()
        }
        XCTAssertTrue(
            personalData.isHittable,
            "Personal Data should be reachable by scrolling Settings",
            file: file,
            line: line
        )
        personalData.tap()
    }

    private func waitForFinalEditProfileSaveStatus(timeout: TimeInterval = 20, file: StaticString = #filePath, line: UInt = #line) -> String {
        let deadline = Date().addingTimeInterval(timeout)
        let element = waitFor("edit-profile.save-status", timeout: 10, file: file, line: line)
        var lastStatus = element.label.trimmingCharacters(in: .whitespacesAndNewlines)

        while Date() < deadline {
            lastStatus = element.label.trimmingCharacters(in: .whitespacesAndNewlines)
            if lastStatus != "idle" && lastStatus != "attempted" {
                return lastStatus
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        }

        XCTFail("Timed out waiting for final edit profile save status; last status: \(lastStatus)", file: file, line: line)
        return lastStatus
    }

    @discardableResult
    private func waitForStaticText(_ text: String, timeout: TimeInterval = 10, file: StaticString = #filePath, line: UInt = #line) -> XCUIElement {
        let element = app.staticTexts[text]
        XCTAssertTrue(element.waitForExistence(timeout: timeout), "Missing static text: \(text)", file: file, line: line)
        return element
    }

    private func waitForMergeArtifactReady(
        timeout: TimeInterval = 90,
        maxRetries: Int = 2,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        var deadline = Date().addingTimeInterval(timeout)
        let ready = app.descendants(matching: .any)["merge.artifact.ready"]
        let paused = app.descendants(matching: .any)["merge.phase.paused"]
        let failed = app.descendants(matching: .any)["merge.phase.failed"]
        let retry = app.descendants(matching: .any)["merge.retry"]
        let jobID = app.descendants(matching: .any)["merge.job.id"]
        var retryCount = 0
        var lastStatus = "missing"

        while Date() < deadline {
            if ready.exists {
                return
            }
            if paused.exists || failed.exists {
                if retryCount < maxRetries,
                   retry.waitForExistence(timeout: 3) {
                    let previousJobID = jobID.exists
                        ? jobID.label.trimmingCharacters(
                            in: .whitespacesAndNewlines
                        )
                        : ""
                    retry.tap()
                    retryCount += 1
                    let transitionDeadline = Date().addingTimeInterval(10)
                    var didBeginRetry = false
                    while Date() < transitionDeadline {
                        if ready.exists {
                            return
                        }
                        let currentJobID = jobID.exists
                            ? jobID.label.trimmingCharacters(
                                in: .whitespacesAndNewlines
                            )
                            : ""
                        if !paused.exists && !failed.exists {
                            didBeginRetry = true
                            break
                        }
                        if !previousJobID.isEmpty,
                           !currentJobID.isEmpty,
                           currentJobID != previousJobID {
                            didBeginRetry = true
                            break
                        }
                        RunLoop.current.run(
                            until: Date().addingTimeInterval(0.25)
                        )
                    }
                    guard didBeginRetry else {
                        XCTFail(
                            "Merge retry did not leave its recoverable state",
                            file: file,
                            line: line
                        )
                        return
                    }
                    deadline = Date().addingTimeInterval(timeout)
                    continue
                }
                XCTFail(
                    "Merge remained recoverable after \(retryCount) retries",
                    file: file,
                    line: line
                )
                return
            }
            let status = app.descendants(matching: .any)["merge.job.status"]
            if status.exists {
                lastStatus = status.label.trimmingCharacters(
                    in: .whitespacesAndNewlines
                )
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        }

        XCTFail(
            "Timed out waiting for Merge artifact; last job status: \(lastStatus)",
            file: file,
            line: line
        )
    }

    private func waitForCommittedMergeCardInLibrary(
        excluding sourceCardID: String,
        containing bodyMarker: String,
        timeout: TimeInterval = 90,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> String? {
        let deadline = Date().addingTimeInterval(timeout)
        let committedID = app.descendants(matching: .any)[
            "merge.committed-card-id"
        ]
        let library = app.descendants(matching: .any)["screen.home.content"]
        let detailID = app.descendants(matching: .any)["screen.detail.card-id"]
        let paused = app.descendants(matching: .any)["merge.phase.paused"]
        let failed = app.descendants(matching: .any)["merge.phase.failed"]
        var lastStatus = "missing"

        while Date() < deadline {
            if detailID.exists {
                XCTFail(
                    "Merge commit opened Community detail instead of Library",
                    file: file,
                    line: line
                )
                return nil
            }
            if committedID.exists {
                let value = committedID.label.trimmingCharacters(
                    in: .whitespacesAndNewlines
                )
                let card = app.descendants(matching: .any)
                    .matching(NSPredicate(format: "identifier BEGINSWITH %@", "card.home.local-note:"))
                    .containing(NSPredicate(format: "label CONTAINS %@", bodyMarker)).firstMatch
                if !value.isEmpty,
                   value != sourceCardID,
                   library.exists,
                   card.exists,
                   card.isHittable {
                    return value
                }
            }
            if paused.exists {
                XCTFail("Merge commit paused before returning to Library", file: file, line: line)
                return nil
            }
            if failed.exists {
                XCTFail("Merge commit failed before returning to Library", file: file, line: line)
                return nil
            }
            let status = app.descendants(matching: .any)["merge.job.status"]
            if status.exists {
                lastStatus = status.label.trimmingCharacters(
                    in: .whitespacesAndNewlines
                )
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        }

        XCTFail(
            "Timed out waiting for committed Merge card in Library; last status: \(lastStatus)",
            file: file,
            line: line
        )
        return nil
    }

    private func waitForMergeCardsLoaded(timeout: TimeInterval = 30, file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(timeout)
        let loaded = app.descendants(matching: .any)["merge.cards.loaded"]
        let error = app.descendants(matching: .any)["merge.cards.error"]

        while Date() < deadline {
            if loaded.exists {
                return
            }
            if error.exists {
                XCTFail("Merge candidate cards failed to load: \(error.label)", file: file, line: line)
                return
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.5))
        }

        XCTFail("Timed out waiting for merge candidate cards to load", file: file, line: line)
    }

    @discardableResult
    private func waitForMergeSelectionReady(
        timeout: TimeInterval = 45,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> XCUIElement {
        let deadline = Date().addingTimeInterval(timeout)
        let search = app.descendants(matching: .any)["merge.search.input"]
        let paused = app.descendants(matching: .any)["merge.phase.paused"]
        let failed = app.descendants(matching: .any)["merge.phase.failed"]
        let retry = app.descendants(matching: .any)["merge.retry"]
        var retryCount = 0

        while Date() < deadline {
            if search.exists {
                return search
            }
            if paused.exists, retryCount < 3, retry.waitForExistence(timeout: 2) {
                retry.tap()
                retryCount += 1
                RunLoop.current.run(until: Date().addingTimeInterval(0.5))
                continue
            }
            if failed.exists {
                XCTFail(
                    "Merge failed before selection became ready",
                    file: file,
                    line: line
                )
                return search
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        }

        XCTFail(
            "Merge selection did not become ready after \(retryCount) retries",
            file: file,
            line: line
        )
        return search
    }

    private func waitForEditProfileAvatarUploadStatus(_ expectedStatus: String, timeout: TimeInterval = 30, file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(timeout)
        let status = app.descendants(matching: .any)["edit-profile.avatar-upload-status"]
        let error = app.descendants(matching: .any)["edit-profile.avatar-upload-error"]
        var lastStatus = "missing"

        while Date() < deadline {
            if status.exists {
                lastStatus = status.label.trimmingCharacters(in: .whitespacesAndNewlines)
                if lastStatus == expectedStatus {
                    return
                }
                if lastStatus == "failure" {
                    XCTFail("Avatar upload failed: \(error.label)", file: file, line: line)
                    return
                }
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        }

        XCTFail("Timed out waiting for avatar upload status \(expectedStatus); last status: \(lastStatus)", file: file, line: line)
    }

    private func selectFirstPhotoFromImagePicker(timeout: TimeInterval = 20, file: StaticString = #filePath, line: UInt = #line) throws {
        let deadline = Date().addingTimeInterval(timeout)
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let allowButtons = [
            "Allow Full Access",
            "Allow Access to All Photos",
            "Full Access",
            "Allow"
        ]

        while Date() < deadline {
            for title in allowButtons {
                if springboard.buttons[title].exists {
                    springboard.buttons[title].tap()
                    break
                }
                if app.buttons[title].exists {
                    app.buttons[title].tap()
                    break
                }
            }

            let firstCell = app.collectionViews.cells.element(boundBy: 0)
            if firstCell.exists && firstCell.isHittable {
                firstCell.tap()
                tapImagePickerConfirmationIfNeeded()
                if waitForImagePickerToDismiss(timeout: 3) {
                    return
                }
            }

            if isSystemImagePickerVisible() {
                for offset in [
                    CGVector(dx: 0.18, dy: 0.32),
                    CGVector(dx: 0.50, dy: 0.32),
                    CGVector(dx: 0.18, dy: 0.48),
                ] {
                    app.coordinate(withNormalizedOffset: offset).tap()
                    tapImagePickerConfirmationIfNeeded()
                    if waitForImagePickerToDismiss(timeout: 2) {
                        return
                    }
                }
            }

            RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        }

        throw XCTSkip("No selectable image was found in the simulator photo library; preload media before running photo-picker smoke")
    }

    private func waitForImagePickerToDismiss(timeout: TimeInterval) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if !isSystemImagePickerVisible() {
                return true
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
        return !isSystemImagePickerVisible()
    }

    private func isSystemImagePickerVisible() -> Bool {
        app.buttons["照片"].exists ||
        app.buttons["Photos"].exists ||
        app.buttons["精选集"].exists ||
        app.buttons["Collections"].exists ||
        app.staticTexts["私密访问照片"].exists ||
        app.staticTexts["Private Access to Photos"].exists
    }

    private func tapImagePickerConfirmationIfNeeded() {
        let confirmationTitles = [
            "Choose",
            "Use Photo",
            "Add",
            "Done",
            "选取",
            "使用照片",
            "添加",
            "完成"
        ]

        let deadline = Date().addingTimeInterval(2)
        while Date() < deadline {
            for title in confirmationTitles {
                let button = app.buttons[title]
                if button.exists && button.isHittable {
                    button.tap()
                    return
                }
            }
            if !isSystemImagePickerVisible() { return }
            RunLoop.current.run(until: Date().addingTimeInterval(0.2))
        }
    }

    private struct SmokeSession: Sendable {
        let token: String
        let actorId: String
        let email: String
        let username: String
    }

    private struct SmokeInterestResponse: Decodable {
        let data: SmokeInterestData
    }

    private struct SmokeInterestData: Decodable {
        let domains: [String]
        let interestSelectionCompleted: Bool

        enum CodingKeys: String, CodingKey {
            case domains
            case interestSelectionCompleted = "interest_selection_completed"
        }
    }

    private struct SmokeInterestOptionsResponse: Decodable {
        let data: SmokeInterestOptionsData
    }

    private struct SmokeInterestOptionsData: Decodable {
        let domains: [String]
    }

    private struct SmokeCardResponse: Decodable {
        let data: SmokeCardData

        struct SmokeCardData: Decodable {
            let id: String
            let title: String?
            let content: String
            let contentJSON: String?
            let documentVersionID: String?
            let syncToken: String?
            let isPublic: Bool
            let isPinned: Bool
            let tags: [String]
			let backgroundMediaRef: String?
            let backgroundRevision: Int64?
			let rate: Int
			let updatedAt: String

            enum CodingKeys: String, CodingKey {
                case id, title, content, tags, rate
                case contentJSON = "content_json"
                case documentVersionID = "note_document_version_id"
                case syncToken = "sync_token"
                case isPublic = "is_public"
                case isPinned = "is_pinned"
				case backgroundMediaRef = "background_media_ref"
                case backgroundRevision = "background_revision"
				case updatedAt = "updated_at"
			}
        }
    }

    private struct SmokeCardLinksResponse: Decodable {
        let data: SmokeCardLinksData

        struct SmokeCardLinksData: Decodable {
            let outgoingLinks: [SmokeCardLinkEdge]

            enum CodingKeys: String, CodingKey {
                case outgoingLinks = "outgoing_links"
            }
        }

        struct SmokeCardLinkEdge: Decodable {
            let sourceAssetID: String
            let targetAssetID: String

            enum CodingKeys: String, CodingKey {
                case sourceAssetID = "source_asset_id"
                case targetAssetID = "target_asset_id"
            }
        }
    }

    private struct SmokeCardListResponse: Decodable {
        let data: [SmokeCardListItem]

        struct SmokeCardListItem: Decodable {
            let id: String
            let content: String
        }
    }

    private struct SmokeTrashListResponse: Decodable {
        let data: [SmokeTrashCard]

        struct SmokeTrashCard: Decodable {
            let id: String
        }
    }

    private struct SmokeSharePreview: Decodable {
        let artifact: Artifact

        struct Artifact: Decodable {
            let id: String
        }
    }

    private struct SmokeReportResponse: Decodable {
        let data: SmokeReport
    }

    private struct SmokeReport: Decodable {
        let reportID: String
        let status: String

        enum CodingKeys: String, CodingKey {
            case reportID = "report_id"
            case status
        }
    }

    private struct SmokeMergeJobResponse: Decodable {
        let jobID: String
        let status: String
        let artifactID: String

        enum CodingKeys: String, CodingKey {
            case jobID = "jobId"
            case status
            case artifactID = "artifactId"
        }
    }

	private struct SmokeMergeArtifactResponse: Decodable {
		let artifactID: String
		let jobID: String
		let latestRevision: Int
		let latestHash: String
		let presentationHash: String
		let document: SmokeArtifactDocument
		let presentation: Presentation

        struct Presentation: Decodable {
            let tags: [String]
            let rate: Int
        }

        enum CodingKeys: String, CodingKey {
            case artifactID = "artifactId"
            case jobID = "jobId"
            case latestRevision
			case latestHash
			case document
			case presentationHash
			case presentation
		}
	}

	private struct SmokeArtifactDocument: Decodable {
		let schemaVersion: String
		let blocks: [SmokeStructuredBlock]
	}

	private struct SmokeBlockNoteDocument: Decodable {
		let schemaVersion: Int
		let editorKind: String
		let blocks: [SmokeStructuredBlock]

		enum CodingKeys: String, CodingKey {
			case schemaVersion = "schema_version"
			case editorKind = "editor_kind"
			case blocks
		}
	}

	private struct SmokeStructuredBlock: Decodable {
        struct ImageProps: Decodable { let mediaRef: String? }
        struct Inline: Decodable { let text: String? }
        let props: ImageProps?
        let content: [Inline]?
		let id: String
		let type: String
		let children: [SmokeStructuredBlock]?
	}

	private struct SmokeBlockStructure: Equatable {
		let id: String
		let type: String
		let children: [SmokeBlockStructure]
	}

	private func blockStructure(
		_ blocks: [SmokeStructuredBlock],
		projectingArtifactTypes: Bool
	) -> [SmokeBlockStructure] {
		let projectedTypes = [
			"paragraph": "paragraph",
			"heading": "heading",
			"bullet_list": "bulletListItem",
			"numbered_list": "numberedListItem",
			"checklist": "checkListItem",
			"quote": "quote",
			"code": "codeBlock",
			"divider": "paragraph",
			"image": "image",
		]

		return blocks.map { block in
			let type = projectingArtifactTypes
				? projectedTypes[block.type, default: "unsupported:\(block.type)"]
				: block.type
			return SmokeBlockStructure(
				id: block.id,
				type: type,
				children: blockStructure(
					block.children ?? [],
					projectingArtifactTypes: projectingArtifactTypes
				)
			)
		}
	}

    private struct AssetStatusResponse: Decodable {
        let data: [String: Bool]
    }

    private struct SmokeCreateConversationResponse: Decodable {
        let data: SmokeCreateConversationData

        struct SmokeCreateConversationData: Decodable {
            let id: String

            enum CodingKeys: String, CodingKey {
                case id = "conversation_id"
            }
        }
    }

    private struct SmokeMessagesResponse: Decodable {
        let data: SmokeMessagesData

        struct SmokeMessagesData: Decodable {
            let items: [SmokeMessage]
        }

        struct SmokeMessage: Decodable {
            let content: String
        }
    }

    private struct SmokeNotificationsResponse: Decodable {
        let data: [SmokeNotification]

        struct SmokeNotification: Decodable {
            let notificationId: String
            let sourceType: String
            let isRead: Bool
            let target: SmokeNotificationTarget?

            enum CodingKeys: String, CodingKey {
                case notificationId = "notification_id"
                case sourceType = "source_type"
                case isRead = "is_read"
                case target
            }
        }

        struct SmokeNotificationTarget: Decodable {
            let type: String
            let id: String
        }
    }

    private struct SmokeProfileResponse: Decodable {
        let data: SmokeProfile
    }

    private struct SmokePublicProfileResponse: Decodable {
        let data: SmokePublicProfile
    }

    private struct SmokePublicProfile: Decodable {
        let actorID: String
        let followerCount: Int
        let followingCount: Int
        let isFollowing: Bool

        enum CodingKeys: String, CodingKey {
            case actorID = "actor_id"
            case followerCount = "follower_count"
            case followingCount = "following_count"
            case isFollowing = "is_following"
        }
    }

    private struct SmokePrivacyResponse: Decodable {
        let data: SmokePrivacy
    }

    private struct SmokePrivacy: Decodable {
        let showEmail: Bool
        let showPhone: Bool
        let showLocation: Bool
        let showBirthday: Bool
        let allowFollow: Bool
        let showFollowLists: Bool

        enum CodingKeys: String, CodingKey {
            case showEmail = "show_email"
            case showPhone = "show_phone"
            case showLocation = "show_location"
            case showBirthday = "show_birthday"
            case allowFollow = "allow_follow"
            case showFollowLists = "show_follow_lists"
        }
    }

    private struct SmokeBlockedActorsResponse: Decodable {
        let data: SmokeBlockedActorsPage
    }

    private struct SmokeBlockedActorsPage: Decodable {
        let items: [SmokeBlockedActor]
    }

    private struct SmokeBlockedActor: Decodable {
        let actorID: String

        enum CodingKeys: String, CodingKey {
            case actorID = "actor_id"
        }
    }

    private struct SmokeProfile: Decodable {
        let username: String
        let avatarURL: String
        let backgroundURL: String
        let bio: String
        let city: String
        let birthday: String

        enum CodingKeys: String, CodingKey {
            case username
            case avatar
            case avatarURL = "avatar_url"
            case backgroundURL = "background_url"
            case bio
            case city
            case location
            case birthday
        }

        init(
            username: String,
            avatarURL: String,
            backgroundURL: String = "",
            bio: String,
            city: String,
            birthday: String
        ) {
            self.username = username
            self.avatarURL = avatarURL
            self.backgroundURL = backgroundURL
            self.bio = bio
            self.city = city
            self.birthday = birthday
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            username = (try? container.decode(String.self, forKey: .username)) ?? ""
            avatarURL = (try? container.decode(String.self, forKey: .avatarURL))
                ?? (try? container.decode(String.self, forKey: .avatar))
                ?? ""
            backgroundURL = (try? container.decode(String.self, forKey: .backgroundURL)) ?? ""
            bio = (try? container.decode(String.self, forKey: .bio)) ?? ""
            city = (try? container.decode(String.self, forKey: .city))
                ?? (try? container.decode(String.self, forKey: .location))
                ?? ""
            birthday = (try? container.decode(String.self, forKey: .birthday)) ?? ""
        }
    }

    private struct SmokeSparkActivityResponse: Decodable {
        let data: SmokeSparkActivity

        struct SmokeSparkActivity: Decodable {
            let activityID: String
            let parentActivityID: String?
            let rootActivityID: String
            let chainDepth: Int
            let sourceAssetID: String
            let groups: SmokeSparkGroups

            var orderedItems: [SmokeSparkItem] {
                [groups.related, groups.angles, groups.keywords]
                    .compactMap { $0 }
                    .flatMap(\.items)
            }

            var orderedAssetIDs: [String] {
                var seen = Set<String>()
                return orderedItems
                    .map(\.assetID)
                    .filter { seen.insert($0).inserted }
            }

            var bucketByAssetID: [String: String] {
                var result: [String: String] = [:]
                for item in orderedItems where result[item.assetID] == nil {
                    result[item.assetID] = item.bucket
                }
                return result
            }

            enum CodingKeys: String, CodingKey {
                case activityID = "activity_id"
                case parentActivityID = "parent_activity_id"
                case rootActivityID = "root_activity_id"
                case chainDepth = "chain_depth"
                case sourceAssetID = "source_asset_id"
                case groups
            }
        }

        struct SmokeSparkGroups: Decodable {
            let related: SmokeSparkBucket?
            let angles: SmokeSparkBucket?
            let keywords: SmokeSparkBucket?
        }

        struct SmokeSparkBucket: Decodable {
            let items: [SmokeSparkItem]
        }

        struct SmokeSparkItem: Decodable {
            let assetID: String
            let bucket: String

            enum CodingKeys: String, CodingKey {
                case assetID = "asset_id"
                case bucket
            }
        }
    }

    private struct SmokeDiscoveryPathResponse: Decodable {
        let data: SmokeDiscoveryPath

        struct SmokeDiscoveryPath: Decodable {
            let rootActivityID: String
            let path: [SmokeDiscoveryPathNode]

            enum CodingKeys: String, CodingKey {
                case rootActivityID = "root_activity_id"
                case path
            }
        }

        struct SmokeDiscoveryPathNode: Decodable {
            let assetID: String
            let depth: Int

            enum CodingKeys: String, CodingKey {
                case assetID = "asset_id"
                case depth
            }
        }
    }

    private struct SmokeSparkHistoryResponse: Decodable {
        let data: SmokeSparkHistory

        struct SmokeSparkHistory: Decodable {
            let total: Int
        }
    }

    private func requireSmokeNotificationId(file: StaticString = #filePath, line: UInt = #line) throws -> String {
        let notificationId = ProcessInfo.processInfo.environment["CHORAI_UI_TEST_NOTIFICATION_ID"] ?? "ntf_ios_ui_active"
        guard !notificationId.isEmpty else {
            throw XCTSkip("CHORAI_UI_TEST_NOTIFICATION_ID is required for notification UI smoke")
        }
        return notificationId
    }

    private struct LoginResponse: Decodable {
        let data: LoginData

        struct LoginData: Decodable {
            let token: String
            let user: LoginUser
        }

        struct LoginUser: Decodable {
            let id: String
            let email: String
            let username: String
        }
    }

    private struct SmokeOnboardingResponse: Decodable {
        let data: SmokeOnboardingSession
    }

    private struct SmokeOnboardingStatusResponse: Decodable {
        let data: SmokeOnboardingStatus
    }

    private struct SmokeOnboardingStatus: Decodable {
        let completed: Bool
        let needsOnboarding: Bool
        let latestSessionID: String?
        let activeSessionID: String?

        enum CodingKeys: String, CodingKey {
            case completed
            case needsOnboarding = "needs_onboarding"
            case latestSessionID = "latest_session_id"
            case activeSessionID = "active_session_id"
        }
    }

    private struct SmokeOnboardingSession: Decodable {
        let sessionID: String
        let flowVersion: Int
        let status: String
        let state: String

        enum CodingKeys: String, CodingKey {
            case sessionID = "session_id"
            case flowVersion = "flow_version"
            case status, state
        }
    }

    private struct SmokeVerifyTokenResponse: Decodable {
        let data: VerifyData

        struct VerifyData: Decodable {
            let user: VerifyUser
        }

        struct VerifyUser: Decodable {
            let id: String
        }
    }

    private func requireSmokeSession(file: StaticString = #filePath, line: UInt = #line) throws -> SmokeSession {
        if let cached = Self.cachedSmokeSession {
            return cached
        }
        let environment = ProcessInfo.processInfo.environment
        if let token = environment["CHORAI_UI_TEST_AUTH_TOKEN"], !token.isEmpty {
            return SmokeSession(
                token: token,
                actorId: environment["CHORAI_UI_TEST_ACTOR_ID"] ?? "",
                email: environment["CHORAI_UI_TEST_EMAIL"] ?? "ios-smoke-a-20260619@example.com",
                username: environment["CHORAI_UI_TEST_USERNAME"] ?? "iossmokea20260619"
            )
        }

        if let session = fetchLocalSmokeSession() {
            return session
        }

        XCTFail("Unable to authenticate against local Go backend", file: file, line: line)
        throw NSError(domain: "ArcNoteUITests", code: 1, userInfo: [NSLocalizedDescriptionKey: "Unable to authenticate against local Go backend"])
    }

    private func requireFreshSmokeSession(
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> SmokeSession {
        if let session = fetchFreshSmokeSession()
            ?? fetchLocalPhoneSmokeSession() {
            return session
        }
        XCTFail(
            "Unable to create a fresh local Go session",
            file: file,
            line: line
        )
        throw NSError(
            domain: "ArcNoteUITests",
            code: 1,
            userInfo: [NSLocalizedDescriptionKey: "Unable to create a fresh local Go session"]
        )
    }

    private func requireDisposableSmokeSession(
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> SmokeSession {
        let environment = ProcessInfo.processInfo.environment
        if let token = environment["CHORAI_UI_TEST_DISPOSABLE_AUTH_TOKEN"],
           let actorID = environment["CHORAI_UI_TEST_DISPOSABLE_ACTOR_ID"],
           !token.isEmpty,
           !actorID.isEmpty {
            return SmokeSession(
                token: token,
                actorId: actorID,
                email: environment["CHORAI_UI_TEST_DISPOSABLE_EMAIL"] ?? "",
                username: environment["CHORAI_UI_TEST_DISPOSABLE_USERNAME"]
                    ?? "notification-disposable"
            )
        }
        if let session = fetchLocalPhoneSmokeSession(
            phone: environment["CHORAI_UI_TEST_DISPOSABLE_PHONE"]
        ) {
            return session
        }
        XCTFail(
            "Unable to authenticate disposable local Go session",
            file: file,
            line: line
        )
        throw NSError(
            domain: "ArcNoteUITests",
            code: 1,
            userInfo: [
                NSLocalizedDescriptionKey:
                    "Unable to authenticate disposable local Go session"
            ]
        )
    }

    private func requireSecondarySmokeSession(
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> SmokeSession {
        let environment = ProcessInfo.processInfo.environment
        if let token = environment["CHORAI_UI_TEST_TARGET_AUTH_TOKEN"],
           let actorID = environment["CHORAI_UI_TEST_TARGET_ACTOR_ID"],
           !token.isEmpty,
           !actorID.isEmpty {
            return SmokeSession(
                token: token,
                actorId: actorID,
                email: environment["CHORAI_UI_TEST_TARGET_EMAIL"] ?? "",
                username: environment["CHORAI_UI_TEST_TARGET_USERNAME"]
                    ?? "notification-source"
            )
        }
        let email = environment["CHORAI_UI_TEST_TARGET_EMAIL"]
            ?? "ios-smoke-b-20260619@example.com"
        let password = environment["CHORAI_UI_TEST_TARGET_PASSWORD"]
            ?? "Password123"
        if let session = fetchSmokeSession(email: email, password: password) {
            return session
        }
        let phone = environment["CHORAI_UI_TEST_TARGET_PHONE"]
            ?? "+8613907111235"
        if let session = fetchLocalPhoneSmokeSession(phone: phone) {
            return session
        }
        XCTFail(
            "Unable to authenticate secondary local Go user",
            file: file,
            line: line
        )
        throw NSError(
            domain: "ArcNoteUITests",
            code: 1,
            userInfo: [
                NSLocalizedDescriptionKey:
                    "Unable to authenticate secondary local Go user"
            ]
        )
    }

    private func revokeSmokeSession(token: String) throws {
        let baseURL = UITestAPIConfiguration.baseURL
        guard let url = URL(string: "\(baseURL)/api/auth/logout") else {
            throw NSError(
                domain: "ArcNoteUITests",
                code: 12,
                userInfo: [NSLocalizedDescriptionKey: "Invalid Go logout URL"]
            )
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        _ = try sendRawRequest(request)
    }

    private func fetchSmokeInterestOptions(token: String) throws -> [String] {
        let response: SmokeInterestOptionsResponse = try sendAuthenticatedSmokeRequest(
            path: "/api/v1/profile/interests/options",
            token: token
        )
        return response.data.domains
    }

    private func fetchSmokeInterests(token: String) throws -> SmokeInterestData {
        let response: SmokeInterestResponse = try sendAuthenticatedSmokeRequest(
            path: "/api/v1/profile/interests",
            token: token
        )
        return response.data
    }

    @discardableResult
    private func saveSmokeInterests(
        _ domains: [String],
        token: String
    ) throws -> SmokeInterestData {
        let response: SmokeInterestResponse = try sendAuthenticatedSmokeRequest(
            path: "/api/v1/profile/interests",
            token: token,
            method: "PUT",
            body: ["domains": domains]
        )
        return response.data
    }

    private func sendAuthenticatedSmokeRequest<T: Decodable>(
        path: String,
        token: String,
        method: String = "GET",
        body: [String: Any]? = nil
    ) throws -> T {
        let baseURL = UITestAPIConfiguration.baseURL
        guard let url = URL(string: "\(baseURL)\(path)") else {
            throw NSError(
                domain: "ArcNoteUITests",
                code: 2,
                userInfo: [NSLocalizedDescriptionKey: "Invalid Go API URL"]
            )
        }
        var request = URLRequest(url: url)
        request.httpMethod = method
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(withJSONObject: body)
        }
        return try sendRequest(request, responseType: T.self)
    }

    private func restartSmokeOnboarding(
        token: String,
        flowVersion: Int
    ) throws -> SmokeOnboardingSession {
        let baseURL = UITestAPIConfiguration.baseURL
        guard let url = URL(string: "\(baseURL)/api/v1/onboarding/sessions") else {
            throw NSError(
                domain: "ArcNoteUITests",
                code: 16,
                userInfo: [NSLocalizedDescriptionKey: "Invalid onboarding start URL"]
            )
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "flow_version": flowVersion,
            "restart": true
        ])
        return try sendRequest(
            request,
            responseType: SmokeOnboardingResponse.self
        ).data
    }

    private func fetchCurrentSmokeOnboarding(
        token: String
    ) throws -> SmokeOnboardingSession {
        let baseURL = UITestAPIConfiguration.baseURL
        guard let url = URL(
            string: "\(baseURL)/api/v1/onboarding/sessions/current"
        ) else {
            throw NSError(
                domain: "ArcNoteUITests",
                code: 16,
                userInfo: [NSLocalizedDescriptionKey: "Invalid onboarding current URL"]
            )
        }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return try sendRequest(
            request,
            responseType: SmokeOnboardingResponse.self
        ).data
    }

    private func waitForSmokeOnboardingState(
        _ expected: String,
        token: String,
        timeout: TimeInterval,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let deadline = Date().addingTimeInterval(timeout)
        var lastState = "missing"
        var lastError: Error?

        while Date() < deadline {
            do {
                let session = try fetchCurrentSmokeOnboarding(token: token)
                lastState = session.state
                if lastState == expected { return }
            } catch {
                lastError = error
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        }

        XCTFail(
            "Go onboarding did not become \(expected); last state: "
                + "\(lastState), last error: \(String(describing: lastError))",
            file: file,
            line: line
        )
    }

    private func fetchSmokeOnboardingStatus(
        token: String
    ) throws -> SmokeOnboardingStatus {
        let baseURL = UITestAPIConfiguration.baseURL
        guard let url = URL(string: "\(baseURL)/api/v1/onboarding/status") else {
            throw NSError(
                domain: "ArcNoteUITests",
                code: 16,
                userInfo: [
                    NSLocalizedDescriptionKey: "Invalid onboarding status URL"
                ]
            )
        }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return try sendRequest(
            request,
            responseType: SmokeOnboardingStatusResponse.self
        ).data
    }

    private func verifySmokeToken(
        token: String
    ) throws -> SmokeVerifyTokenResponse.VerifyData {
        let baseURL = UITestAPIConfiguration.baseURL
        guard let url = URL(string: "\(baseURL)/api/auth/verify-token") else {
            throw NSError(
                domain: "ArcNoteUITests",
                code: 12,
                userInfo: [NSLocalizedDescriptionKey: "Invalid Go verify-token URL"]
            )
        }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return try sendRequest(
            request,
            responseType: SmokeVerifyTokenResponse.self
        ).data
    }

    private func assertSmokeTokenUnauthorized(
        _ token: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let baseURL = UITestAPIConfiguration.baseURL
        guard let url = URL(string: "\(baseURL)/api/auth/verify-token") else {
            throw NSError(
                domain: "ArcNoteUITests",
                code: 12,
                userInfo: [NSLocalizedDescriptionKey: "Invalid Go verify-token URL"]
            )
        }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        do {
            _ = try sendRawRequest(request)
            XCTFail("Go token remained valid after logout", file: file, line: line)
        } catch let error as NSError {
            XCTAssertEqual(error.code, 401, file: file, line: line)
        }
    }

    private func createPublicSmokeCard(token: String, searchToken: String) throws -> String {
        try createSmokeCard(token: token, searchToken: searchToken, isPublic: true)
    }

    private func createSmokeCard(
        token: String,
        searchToken: String,
        isPublic: Bool
    ) throws -> String {
        let baseURL = UITestAPIConfiguration.baseURL
        guard let url = URL(string: "\(baseURL)/api/cards") else {
            throw NSError(domain: "ArcNoteUITests", code: 2, userInfo: [NSLocalizedDescriptionKey: "Invalid Go API base URL"])
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(UUID().uuidString, forHTTPHeaderField: "Idempotency-Key")
        let text = "iOS typed search result navigation smoke \(searchToken)"
        let blocks: [[String: Any]] = [[
            "id": "blk_" + UUID().uuidString.replacingOccurrences(of: "-", with: ""),
            "type": "paragraph", "props": [:], "children": [],
            "content": [["type": "text", "text": text, "styles": [:]]]
        ]]
        let document = try JSONSerialization.data(withJSONObject: [
            "editor_kind": "blocknote", "schema_version": 1, "blocks": blocks
        ])
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "title": "iOS typed search UI \(searchToken)",
            "content": text,
            "content_json": try XCTUnwrap(String(data: document, encoding: .utf8)),
            "tags": ["ios-ui-smoke", searchToken],
            "is_public": isPublic
        ])

        let response = try sendRequest(request, responseType: SmokeCardResponse.self)
        return response.data.id
    }

    private func updateSmokeCardToMultiBlock(
        id: String,
        token: String,
        searchToken: String
    ) throws {
        let baseURL = UITestAPIConfiguration.baseURL
        guard let url = URL(string: "\(baseURL)/api/cards/\(id)") else {
            throw NSError(
                domain: "ArcNoteUITests",
                code: 41,
                userInfo: [
                    NSLocalizedDescriptionKey: "Invalid Go card update URL"
                ]
            )
        }
        let authoredBlocks = [
            "iOS multi-block merge source \(searchToken)",
            "The second authored block must remain in document order.",
            "The third authored block verifies the complete iOS-to-Go path."
        ]
        let blocks: [[String: Any]] = authoredBlocks.enumerated().map { index, text in
            [
                "children": [],
                "content": [[
                    "styles": [:],
                    "text": text,
                    "type": "text"
                ]],
                "id": "ios-merge-text-\(index + 1)",
                "props": [:],
                "type": "paragraph"
            ]
        }
        let documentData = try JSONSerialization.data(withJSONObject: [
            "blocks": blocks,
            "editor_kind": "blocknote",
            "schema_version": 1
        ])
        guard let document = String(data: documentData, encoding: .utf8) else {
            throw NSError(
                domain: "ArcNoteUITests",
                code: 42,
                userInfo: [
                    NSLocalizedDescriptionKey: "Unable to encode BlockNote fixture"
                ]
            )
        }

        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "title": "iOS multi-block merge UI \(searchToken)",
            "content": authoredBlocks.joined(separator: "\n"),
            "content_json": document,
            "tags": ["ios-ui-smoke", searchToken]
        ])
        _ = try sendRequest(request, responseType: SmokeCardResponse.self)
    }

    private func deleteSmokeCard(id: String, token: String) {
        let baseURL = UITestAPIConfiguration.baseURL
        guard let url = URL(string: "\(baseURL)/api/cards/\(id)") else {
            return
        }

        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let syncToken = try? fetchSmokeCard(id: id, token: token, sync: true).syncToken {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue(UUID().uuidString, forHTTPHeaderField: "Idempotency-Key")
            request.httpBody = try? JSONSerialization.data(withJSONObject: ["base_sync_token": syncToken])
        }
        _ = try? sendRawRequest(request)
    }

    private func restoreSmokeCard(id: String, token: String) throws {
        let baseline = try XCTUnwrap(fetchSmokeCard(id: id, token: token, sync: true).syncToken)
        let url = try XCTUnwrap(URL(string: "\(UITestAPIConfiguration.baseURL)/api/cards/trash/\(id)/restore"))
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(UUID().uuidString, forHTTPHeaderField: "Idempotency-Key")
        request.httpBody = try JSONSerialization.data(withJSONObject: ["base_sync_token": baseline])
        _ = try sendRawRequest(request)
    }

    private func permanentlyCleanUpSmokeCard(id: String, token: String) {
        deleteSmokeCard(id: id, token: token)
        let baseURL = UITestAPIConfiguration.baseURL
        guard let url = URL(string: "\(baseURL)/api/cards/trash/\(id)/permanent") else {
            return
        }
        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if let syncToken = try? fetchSmokeCard(id: id, token: token, sync: true).syncToken {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.setValue(UUID().uuidString, forHTTPHeaderField: "Idempotency-Key")
            request.httpBody = try? JSONSerialization.data(withJSONObject: ["base_sync_token": syncToken])
        }
        _ = try? sendRawRequest(request)
    }

    private func permanentlyCleanUpFlowFixtureCard(
        id: String,
        token: String
    ) throws {
        let baseURL = UITestAPIConfiguration.baseURL
        guard let cardURL = URL(string: "\(baseURL)/api/cards/\(id)") else {
            throw NSError(
                domain: "ArcNoteUITests",
                code: 33,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Invalid Flow fixture card URL for \(id)"
                ]
            )
        }
        guard let permanentURL = URL(
            string: "\(baseURL)/api/cards/trash/\(id)/permanent"
        ) else {
            throw NSError(
                domain: "ArcNoteUITests",
                code: 34,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Invalid Flow fixture permanent-delete URL for \(id)"
                ]
            )
        }

        var softDeleteRequest = URLRequest(url: cardURL)
        softDeleteRequest.httpMethod = "DELETE"
        softDeleteRequest.setValue(
            "Bearer \(token)",
            forHTTPHeaderField: "Authorization"
        )
        _ = try sendRawRequest(softDeleteRequest)

        var permanentDeleteRequest = URLRequest(url: permanentURL)
        permanentDeleteRequest.httpMethod = "DELETE"
        permanentDeleteRequest.setValue(
            "Bearer \(token)",
            forHTTPHeaderField: "Authorization"
        )
        _ = try sendRawRequest(permanentDeleteRequest)

        var verifyRequest = URLRequest(url: cardURL)
        verifyRequest.httpMethod = "GET"
        verifyRequest.setValue(
            "Bearer \(token)",
            forHTTPHeaderField: "Authorization"
        )
        do {
            _ = try sendRawRequest(verifyRequest)
            throw NSError(
                domain: "ArcNoteUITests",
                code: 35,
                userInfo: [
                    NSLocalizedDescriptionKey:
                        "Flow fixture card \(id) persisted after cleanup; "
                        + "expected HTTP 404"
                ]
            )
        } catch let error as NSError
        where error.domain == "ArcNoteUITests" && error.code == 404 {
            return
        }
    }

    private func waitForSmokeCardState(
        id: String,
        token: String,
        timeout: TimeInterval = 20,
        predicate: (SmokeCardResponse.SmokeCardData) -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let card = try? fetchSmokeCard(id: id, token: token), predicate(card) {
                return
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        }
        XCTFail("Go card state did not converge for \(id)", file: file, line: line)
    }

    private func waitForTrashCard(
        id: String,
        token: String,
        isPresent: Bool,
        timeout: TimeInterval = 20,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if let ids = try? fetchSmokeTrashCardIDs(token: token),
               ids.contains(id) == isPresent {
                return
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        }
        XCTFail(
            "Go trash state did not converge for \(id), expected present=\(isPresent)",
            file: file,
            line: line
        )
    }

    private func waitForTrashCardVisible(
        _ id: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        if app.descendants(matching: .any)["trash.card.\(id)"].waitForExistence(timeout: 20) {
            return
        }
        captureVisual("trash-card-not-visible")
        XCTFail("Newest Trash card \(id) was not visible on the first page", file: file, line: line)
    }

    private func waitForLocalTrashCard(
        containing marker: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> String {
        let row = app.descendants(matching: .any)
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "trash.card.local-note:"))
            .containing(NSPredicate(format: "label CONTAINS %@", marker)).firstMatch
        XCTAssertTrue(row.waitForExistence(timeout: 20), "Missing local Trash card", file: file, line: line)
        return String(row.identifier.dropFirst("trash.card.".count))
    }

    private func fetchSmokeTrashCardIDs(token: String) throws -> Set<String> {
        Set(try fetchSmokeTrashCardIDsInOrder(token: token))
    }

    private func fetchSmokeTrashCardIDsInOrder(token: String) throws -> [String] {
        let baseURL = UITestAPIConfiguration.baseURL
        guard let url = URL(string: "\(baseURL)/api/cards/trash?page=1&per_page=100") else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        let response = try sendRequest(request, responseType: SmokeTrashListResponse.self)
        return response.data.map(\.id)
    }

    private func fetchSmokeCard(
        id: String,
        token: String,
        sync: Bool = false
    ) throws -> SmokeCardResponse.SmokeCardData {
        let baseURL = UITestAPIConfiguration.baseURL
        guard let url = URL(string: "\(baseURL)/api/cards/\(id)" + (sync ? "?sync=1" : "")) else {
            throw NSError(
                domain: "ArcNoteUITests",
                code: 12,
                userInfo: [NSLocalizedDescriptionKey: "Invalid Go card URL"]
            )
        }

        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return try sendRequest(request, responseType: SmokeCardResponse.self).data
    }

    private func fetchSmokeCards(
        search: String,
        token: String
    ) throws -> [SmokeCardListResponse.SmokeCardListItem] {
        try fetchSmokeCardPage(
            page: 1,
            perPage: 100,
            search: search,
            token: token
        )
    }

    private func fetchSmokeCardPage(
        page: Int,
        perPage: Int,
        search: String? = nil,
        token: String
    ) throws -> [SmokeCardListResponse.SmokeCardListItem] {
        let baseURL = UITestAPIConfiguration.baseURL
        guard var components = URLComponents(string: "\(baseURL)/api/cards") else {
            throw NSError(
                domain: "ArcNoteUITests",
                code: 16,
                userInfo: [NSLocalizedDescriptionKey: "Invalid Go card list URL"]
            )
        }
        components.queryItems = [
            URLQueryItem(name: "page", value: String(page)),
            URLQueryItem(name: "per_page", value: String(perPage)),
        ]
        if let search, !search.isEmpty {
            components.queryItems?.append(
                URLQueryItem(name: "search", value: search)
            )
        }
        guard let url = components.url else {
            throw NSError(
                domain: "ArcNoteUITests",
                code: 17,
                userInfo: [NSLocalizedDescriptionKey: "Invalid Go card list query"]
            )
        }

        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return try sendRequest(
            request,
            responseType: SmokeCardListResponse.self
        ).data
    }

    private func fetchAllSmokeCardIDs(token: String) throws -> Set<String> {
        let pageSize = 100
        var page = 1
        var cardIDs: Set<String> = []

        while true {
            let cards = try fetchSmokeCardPage(
                page: page,
                perPage: pageSize,
                token: token
            )
            let countBeforePage = cardIDs.count
            cardIDs.formUnion(cards.map(\.id))
            if cards.count < pageSize {
                return cardIDs
            }
            guard cardIDs.count > countBeforePage else {
                throw NSError(
                    domain: "ArcNoteUITests",
                    code: 18,
                    userInfo: [
                        NSLocalizedDescriptionKey:
                            "Card pagination repeated page \(page)",
                    ]
                )
            }
            page += 1
        }
    }

    private func assertNoNewSmokeCardIDs(
        baseline: Set<String>,
        token: String,
        duration: TimeInterval,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws {
        let deadline = Date().addingTimeInterval(duration)
        repeat {
            let currentCardIDs = try fetchAllSmokeCardIDs(token: token)
            let createdCardIDs = currentCardIDs.subtracting(baseline)
            guard createdCardIDs.isEmpty else {
                XCTFail(
                    "Opening Card Actions created server card(s): \(createdCardIDs.sorted())",
                    file: file,
                    line: line
                )
                return
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        } while Date() < deadline
    }

    private func waitForSmokeCards(
        search: String,
        token: String,
        timeout: TimeInterval = 20,
        predicate: ([SmokeCardListResponse.SmokeCardListItem]) -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> [SmokeCardListResponse.SmokeCardListItem] {
        let deadline = Date().addingTimeInterval(timeout)
        var last: [SmokeCardListResponse.SmokeCardListItem] = []
        while Date() < deadline {
            if let cards = try? fetchSmokeCards(search: search, token: token) {
                last = cards
                if predicate(cards) {
                    return cards
                }
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.25))
        }
        XCTFail(
            "Go card list did not converge for search \(search)",
            file: file,
            line: line
        )
        return last
    }

    private func fetchSmokeCardLinks(
        id: String,
        token: String
    ) throws -> [SmokeCardLinksResponse.SmokeCardLinkEdge] {
        let baseURL = UITestAPIConfiguration.baseURL
        guard let url = URL(string: "\(baseURL)/api/cards/\(id)/links") else {
            throw NSError(
                domain: "ArcNoteUITests",
                code: 15,
                userInfo: [NSLocalizedDescriptionKey: "Invalid Go card links URL"]
            )
        }

        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return try sendRequest(
            request,
            responseType: SmokeCardLinksResponse.self
        ).data.outgoingLinks
    }

    private func fetchSmokeSharePreview(
        cardID: String,
        token: String
    ) throws -> SmokeSharePreview {
        let baseURL = UITestAPIConfiguration.baseURL
        guard var components = URLComponents(
            string: "\(baseURL)/api/cards/\(cardID)/share-preview"
        ) else {
            throw URLError(.badURL)
        }
        components.queryItems = [URLQueryItem(name: "template", value: "auto")]
        guard let url = components.url else { throw URLError(.badURL) }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return try sendRequest(
            request,
            responseType: SmokeSharePreview.self
        )
    }

    private func fetchSmokeReport(
        id: String,
        token: String
    ) throws -> SmokeReport {
        let baseURL = UITestAPIConfiguration.baseURL
        guard let url = URL(
            string: "\(baseURL)/api/content-reports/\(id)"
        ) else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return try sendRequest(
            request,
            responseType: SmokeReportResponse.self
        ).data
    }

    private func fetchSmokeMergeJob(
        jobID: String,
        token: String
    ) throws -> SmokeMergeJobResponse {
        let baseURL = UITestAPIConfiguration.baseURL
        guard let url = URL(
            string: "\(baseURL)/api/merge/jobs/\(jobID)"
        ) else {
            throw URLError(.badURL)
        }

        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return try sendRequest(
            request,
            responseType: SmokeMergeJobResponse.self
        )
    }

    private func fetchSmokeMergeArtifact(
        jobID: String,
        token: String
    ) throws -> SmokeMergeArtifactResponse {
        let baseURL = UITestAPIConfiguration.baseURL
        guard let url = URL(
            string: "\(baseURL)/api/merge/jobs/\(jobID)/artifact"
        ) else {
            throw URLError(.badURL)
        }

        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return try sendRequest(
            request,
            responseType: SmokeMergeArtifactResponse.self
        )
    }

    private func clearFavoriteLikeState(id: String, token: String) {
        let baseURL = UITestAPIConfiguration.baseURL
        for kind in ["favorites", "likes"] {
            guard let url = URL(string: "\(baseURL)/api/v1/actors/me/\(kind)/\(id)") else {
                continue
            }

            var request = URLRequest(url: url)
            request.httpMethod = "DELETE"
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            _ = try? sendRawRequest(request)
        }
    }

    private func setSmokeLikeStatus(
        _ liked: Bool,
        id: String,
        token: String
    ) throws {
        let baseURL = UITestAPIConfiguration.baseURL
        let path = liked
            ? "/api/v1/actors/me/likes"
            : "/api/v1/actors/me/likes/\(id)"
        guard let url = URL(string: "\(baseURL)\(path)") else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: url)
        request.httpMethod = liked ? "POST" : "DELETE"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        if liked {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONSerialization.data(
                withJSONObject: ["asset_id": id]
            )
        }
        _ = try sendRawRequest(request)
    }

    private func fetchAssetStatus(kind: String, id: String, token: String) throws -> Bool {
        let baseURL = UITestAPIConfiguration.baseURL
        guard let url = URL(string: "\(baseURL)/api/v1/actors/me/\(kind)/status") else {
            throw NSError(domain: "ArcNoteUITests", code: 5, userInfo: [NSLocalizedDescriptionKey: "Invalid Go asset status URL"])
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "asset_ids": [id]
        ])

        let response = try sendRequest(request, responseType: AssetStatusResponse.self)
        return response.data[id] ?? false
    }

    private func waitForAssetStatus(kind: String, id: String, token: String, expected: Bool, timeout: TimeInterval = 15, file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(timeout)
        var lastValue: Bool?
        var lastError: Error?

        while Date() < deadline {
            do {
                let value = try fetchAssetStatus(kind: kind, id: id, token: token)
                lastValue = value
                if value == expected {
                    return
                }
            } catch {
                lastError = error
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        }

        if let lastError {
            XCTFail("Timed out waiting for \(kind) status \(expected) for \(id); last error: \(lastError)", file: file, line: line)
        } else {
            XCTFail("Timed out waiting for \(kind) status \(expected) for \(id); last value: \(String(describing: lastValue))", file: file, line: line)
        }
    }

    private func createSmokeConversation(targetActorId: String, token: String) throws -> String {
        let baseURL = UITestAPIConfiguration.baseURL
        guard let url = URL(string: "\(baseURL)/api/chats/conversations") else {
            throw NSError(domain: "ArcNoteUITests", code: 6, userInfo: [NSLocalizedDescriptionKey: "Invalid Go chat conversation URL"])
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "participant_actor_id": targetActorId
        ])

        let response = try sendRequest(request, responseType: SmokeCreateConversationResponse.self)
        return response.data.id
    }

    private func fetchChatMessages(conversationId: String, token: String) throws -> [String] {
        let baseURL = UITestAPIConfiguration.baseURL
        guard var components = URLComponents(string: "\(baseURL)/api/chats/conversations/\(conversationId)/messages") else {
            throw NSError(domain: "ArcNoteUITests", code: 7, userInfo: [NSLocalizedDescriptionKey: "Invalid Go chat messages URL"])
        }
        components.queryItems = [
            URLQueryItem(name: "page", value: "1"),
            URLQueryItem(name: "per_page", value: "50")
        ]
        guard let url = components.url else {
            throw NSError(domain: "ArcNoteUITests", code: 8, userInfo: [NSLocalizedDescriptionKey: "Invalid encoded Go chat messages URL"])
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        let response = try sendRequest(request, responseType: SmokeMessagesResponse.self)
        return response.data.items.map(\.content)
    }

    private func fetchCurrentSmokeProfile(token: String) throws -> SmokeProfile {
        let baseURL = UITestAPIConfiguration.baseURL
        guard let url = URL(string: "\(baseURL)/api/v1/profile/me") else {
            throw NSError(domain: "ArcNoteUITests", code: 13, userInfo: [NSLocalizedDescriptionKey: "Invalid Go profile/me URL"])
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        return try sendRequest(request, responseType: SmokeProfileResponse.self).data
    }

    private func fetchSmokePublicProfile(
        actorID: String,
        token: String
    ) throws -> SmokePublicProfile {
        let baseURL = UITestAPIConfiguration.baseURL
        guard let url = URL(
            string: "\(baseURL)/api/v1/profile/\(actorID)"
        ) else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return try sendRequest(
            request,
            responseType: SmokePublicProfileResponse.self
        ).data
    }

    private func waitForSmokePublicProfile(
        actorID: String,
        token: String,
        isFollowing: Bool,
        timeout: TimeInterval = 20,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> SmokePublicProfile {
        let deadline = Date().addingTimeInterval(timeout)
        var last: SmokePublicProfile?
        var lastError: Error?
        while Date() < deadline {
            do {
                let profile = try fetchSmokePublicProfile(
                    actorID: actorID,
                    token: token
                )
                last = profile
                if profile.isFollowing == isFollowing {
                    return profile
                }
            } catch {
                lastError = error
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        }
        XCTFail(
            "Timed out waiting for follow=\(isFollowing); last=\(String(describing: last)), error=\(String(describing: lastError))",
            file: file,
            line: line
        )
        return last ?? SmokePublicProfile(
            actorID: actorID,
            followerCount: -1,
            followingCount: -1,
            isFollowing: !isFollowing
        )
    }

    private func setSmokeFollowing(
        actorID: String,
        token: String,
        following: Bool
    ) throws {
        let baseURL = UITestAPIConfiguration.baseURL
        guard let url = URL(
            string: "\(baseURL)/api/follows/\(actorID)"
        ) else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: url)
        request.httpMethod = following ? "POST" : "DELETE"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        _ = try sendRawRequest(request)
    }

    private func ensureSmokeFollowing(
        actorID: String,
        token: String,
        following: Bool
    ) throws {
        let current = try fetchSmokePublicProfile(
            actorID: actorID,
            token: token
        )
        guard current.isFollowing != following else { return }
        try setSmokeFollowing(
            actorID: actorID,
            token: token,
            following: following
        )
    }

    private func fetchSmokePrivacy(token: String) throws -> SmokePrivacy {
        let baseURL = UITestAPIConfiguration.baseURL
        guard let url = URL(
            string: "\(baseURL)/api/v1/profile/me/privacy"
        ) else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return try sendRequest(
            request,
            responseType: SmokePrivacyResponse.self
        ).data
    }

    private func setSmokePrivacy(
        token: String,
        showFollowLists: Bool
    ) throws {
        let baseURL = UITestAPIConfiguration.baseURL
        guard let url = URL(
            string: "\(baseURL)/api/v1/profile/me/privacy"
        ) else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "show_follow_lists": showFollowLists
        ])
        _ = try sendRawRequest(request)
    }

    private func waitForSmokePrivacy(
        token: String,
        showFollowLists: Bool,
        timeout: TimeInterval = 20,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let deadline = Date().addingTimeInterval(timeout)
        var last: SmokePrivacy?
        var lastError: Error?
        while Date() < deadline {
            do {
                let settings = try fetchSmokePrivacy(token: token)
                last = settings
                if settings.showFollowLists == showFollowLists {
                    return
                }
            } catch {
                lastError = error
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        }
        XCTFail(
            "Timed out waiting for show_follow_lists=\(showFollowLists); last=\(String(describing: last)), error=\(String(describing: lastError))",
            file: file,
            line: line
        )
    }

    private func setSmokeBlocked(
        actorID: String,
        token: String,
        blocked: Bool
    ) throws {
        let baseURL = UITestAPIConfiguration.baseURL
        guard let url = URL(
            string: "\(baseURL)/api/user-blocks/\(actorID)"
        ) else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: url)
        request.httpMethod = blocked ? "POST" : "DELETE"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        _ = try sendRawRequest(request)
    }

    private func fetchSmokeBlockedActors(
        token: String
    ) throws -> [SmokeBlockedActor] {
        let baseURL = UITestAPIConfiguration.baseURL
        guard let url = URL(
            string: "\(baseURL)/api/user-blocks?limit=50"
        ) else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return try sendRequest(
            request,
            responseType: SmokeBlockedActorsResponse.self
        ).data.items
    }

    private func waitForSmokeBlockedActor(
        actorID: String,
        token: String,
        blocked: Bool,
        timeout: TimeInterval = 20,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let deadline = Date().addingTimeInterval(timeout)
        var lastIDs: [String] = []
        var lastError: Error?
        while Date() < deadline {
            do {
                lastIDs = try fetchSmokeBlockedActors(token: token).map(\.actorID)
                if lastIDs.contains(actorID) == blocked {
                    return
                }
            } catch {
                lastError = error
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        }
        XCTFail(
            "Timed out waiting for blocked=\(blocked); ids=\(lastIDs), error=\(String(describing: lastError))",
            file: file,
            line: line
        )
    }

    private func updateCurrentSmokeProfile(
        token: String,
        username: String,
        avatarURL: String,
        bio: String,
        city: String,
        birthday: String,
        backgroundURL: String? = nil
    ) throws {
        let baseURL = UITestAPIConfiguration.baseURL
        guard let url = URL(string: "\(baseURL)/api/v1/profile/me") else {
            throw NSError(domain: "ArcNoteUITests", code: 14, userInfo: [NSLocalizedDescriptionKey: "Invalid Go profile/me URL"])
        }

        var request = URLRequest(url: url)
        request.httpMethod = "PUT"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        var body: [String: Any] = [
            "username": username,
            "avatar_url": avatarURL,
            "bio": bio,
            "city": city
        ]
        if !birthday.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            body["birthday"] = birthday
        }
        if let backgroundURL {
            body["background_url"] = backgroundURL
        }
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        _ = try sendRawRequest(request)
    }

    private func reusableRelativeAvatarURL(from rawURL: String) throws -> String {
        let candidate = rawURL
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard candidate.hasPrefix("/"),
              !candidate.hasPrefix("//"),
              candidate.count > 1 else {
            throw XCTSkip(
                "Pre-provision the smoke profile with a reusable backend-relative avatar URL"
            )
        }
        return candidate
    }

    private func waitForCurrentSmokeProfile(token: String, bio: String, city: String, timeout: TimeInterval = 15, file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(timeout)
        var lastProfile: SmokeProfile?
        var lastError: Error?

        while Date() < deadline {
            do {
                let profile = try fetchCurrentSmokeProfile(token: token)
                lastProfile = profile
                if profile.bio == bio && profile.city == city {
                    return
                }
            } catch {
                lastError = error
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        }

        if let lastError {
            XCTFail("Timed out waiting for Go profile/me update; last error: \(lastError)", file: file, line: line)
        } else {
            XCTFail("Timed out waiting for Go profile/me update; last profile: \(String(describing: lastProfile))", file: file, line: line)
        }
    }

    private func waitForCurrentSmokeProfileAvatarChanged(token: String, previousAvatarURL: String, timeout: TimeInterval = 30, file: StaticString = #filePath, line: UInt = #line) -> SmokeProfile {
        let deadline = Date().addingTimeInterval(timeout)
        var lastProfile: SmokeProfile?
        var lastError: Error?

        while Date() < deadline {
            do {
                let profile = try fetchCurrentSmokeProfile(token: token)
                lastProfile = profile
                if !profile.avatarURL.isEmpty && profile.avatarURL != previousAvatarURL {
                    return profile
                }
            } catch {
                lastError = error
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        }

        if let lastError {
            XCTFail("Timed out waiting for profile avatar URL change; last error: \(lastError)", file: file, line: line)
        } else {
            XCTFail("Timed out waiting for profile avatar URL change; previous: \(previousAvatarURL), last profile: \(String(describing: lastProfile))", file: file, line: line)
        }
        return lastProfile ?? SmokeProfile(username: "", avatarURL: "", bio: "", city: "", birthday: "")
    }

    private func waitForCurrentSmokeProfileBackgroundChanged(
        token: String,
        previousBackgroundURL: String,
        timeout: TimeInterval = 30,
        file: StaticString = #filePath,
        line: UInt = #line
    ) -> SmokeProfile {
        let deadline = Date().addingTimeInterval(timeout)
        var lastProfile: SmokeProfile?
        var lastError: Error?

        while Date() < deadline {
            do {
                let profile = try fetchCurrentSmokeProfile(token: token)
                lastProfile = profile
                if !profile.backgroundURL.isEmpty &&
                    profile.backgroundURL != previousBackgroundURL {
                    return profile
                }
            } catch {
                lastError = error
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        }

        if let lastError {
            XCTFail(
                "Timed out waiting for profile background URL change; last error: \(lastError)",
                file: file,
                line: line
            )
        } else {
            XCTFail(
                "Timed out waiting for profile background URL change; previous: \(previousBackgroundURL), last profile: \(String(describing: lastProfile))",
                file: file,
                line: line
            )
        }
        return lastProfile ?? SmokeProfile(
            username: "",
            avatarURL: "",
            bio: "",
            city: "",
            birthday: ""
        )
    }

    private func waitForChatMessage(conversationId: String, content: String, token: String, timeout: TimeInterval = 15, file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(timeout)
        var lastMessages: [String] = []
        var lastError: Error?

        while Date() < deadline {
            do {
                lastMessages = try fetchChatMessages(conversationId: conversationId, token: token)
                if lastMessages.contains(content) {
                    return
                }
            } catch {
                lastError = error
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        }

        if let lastError {
            XCTFail("Timed out waiting for chat message in Go list; last error: \(lastError)", file: file, line: line)
        } else {
            XCTFail("Timed out waiting for chat message in Go list; last messages: \(lastMessages)", file: file, line: line)
        }
    }

    private func fetchNotificationReadState(notificationId: String, token: String) throws -> Bool? {
        try fetchSmokeNotifications(token: token).first(where: {
            $0.notificationId == notificationId
        })?.isRead
    }

    private func fetchSmokeNotifications(
        token: String
    ) throws -> [SmokeNotificationsResponse.SmokeNotification] {
        let baseURL = UITestAPIConfiguration.baseURL
        guard var components = URLComponents(string: "\(baseURL)/api/notifications") else {
            throw NSError(domain: "ArcNoteUITests", code: 10, userInfo: [NSLocalizedDescriptionKey: "Invalid Go notifications URL"])
        }
        components.queryItems = [
            URLQueryItem(name: "page", value: "1"),
            URLQueryItem(name: "per_page", value: "100")
        ]
        guard let url = components.url else {
            throw NSError(domain: "ArcNoteUITests", code: 11, userInfo: [NSLocalizedDescriptionKey: "Invalid encoded Go notifications URL"])
        }

        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")

        let response = try sendRequest(request, responseType: SmokeNotificationsResponse.self)
        return response.data
    }

    private func notificationIDs(
        sourceType: String,
        targetID: String,
        token: String
    ) throws -> Set<String> {
        Set(try fetchSmokeNotifications(token: token).filter {
            $0.sourceType.uppercased() == sourceType &&
                $0.target?.id == targetID
        }.map(\.notificationId))
    }

    private func waitForSmokeNotification(
        sourceType: String,
        targetID: String,
        excluding: Set<String>,
        token: String,
        timeout: TimeInterval = 20,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> SmokeNotificationsResponse.SmokeNotification {
        let deadline = Date().addingTimeInterval(timeout)
        var last: [SmokeNotificationsResponse.SmokeNotification] = []
        var lastError: Error?
        while Date() < deadline {
            do {
                last = try fetchSmokeNotifications(token: token)
                if let match = last.first(where: {
                    !excluding.contains($0.notificationId) &&
                        $0.sourceType.uppercased() == sourceType &&
                        $0.target?.id == targetID &&
                        $0.target?.type.uppercased() == (
                            sourceType == "FOLLOW" ? "ACTOR" : "ASSET"
                        ) && !$0.isRead
                }) {
                    return match
                }
            } catch {
                lastError = error
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        }
        XCTFail(
            "Timed out waiting for \(sourceType) notification target \(targetID); last=\(last.map(\.notificationId)), error=\(String(describing: lastError))",
            file: file,
            line: line
        )
        throw lastError ?? NSError(
            domain: "ArcNoteUITests",
            code: 31,
            userInfo: [NSLocalizedDescriptionKey: "Missing projected notification"]
        )
    }

    private func createSmokeComment(
        cardID: String,
        body: String,
        token: String
    ) throws {
        let baseURL = UITestAPIConfiguration.baseURL
        guard let url = URL(
            string: "\(baseURL)/api/cards/\(cardID)/comments"
        ) else {
            throw URLError(.badURL)
        }
        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(
            withJSONObject: ["body": body]
        )
        _ = try sendRawRequest(request)
    }

    private func openNotificationInbox(notificationID: String) {
        launchAuthenticatedApp()
        waitFor("tab.flow", timeout: 20)
        // The toolbar identifier is also exposed by its accessibility container.
        // Target the actual button and wait for the launch transition to settle.
        let sidebar = waitForButton("side-menu.open", timeout: 20)
        let ready = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "hittable == true"),
            object: sidebar
        )
        XCTAssertEqual(XCTWaiter.wait(for: [ready], timeout: 20), .completed)
        sidebar.tap()
        tapButton("side-menu.notification")
        waitFor("notification.row.\(notificationID)", timeout: 30)
    }


    private func fetchSparkActivity(
        activityID: String,
        token: String
    ) throws -> SmokeSparkActivityResponse.SmokeSparkActivity {
        let baseURL = UITestAPIConfiguration.baseURL
        guard let url = URL(
            string: "\(baseURL)/api/v1/spark/activities/\(activityID)/results"
        ) else {
            throw NSError(
                domain: "ArcNoteUITests",
                code: 12,
                userInfo: [NSLocalizedDescriptionKey: "Invalid Go Spark activity URL"]
            )
        }

        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return try sendRequest(
            request,
            responseType: SmokeSparkActivityResponse.self
        ).data
    }

    private func fetchSparkHistoryTotal(
        cardID: String,
        token: String
    ) throws -> Int {
        let baseURL = UITestAPIConfiguration.baseURL
        guard var components = URLComponents(
            string: "\(baseURL)/api/v1/assets/\(cardID)/spark/history"
        ) else {
            throw NSError(
                domain: "ArcNoteUITests",
                code: 14,
                userInfo: [NSLocalizedDescriptionKey: "Invalid Spark history URL"]
            )
        }
        components.queryItems = [
            URLQueryItem(name: "offset", value: "0"),
            URLQueryItem(name: "limit", value: "100")
        ]
        guard let url = components.url else {
            throw NSError(
                domain: "ArcNoteUITests",
                code: 15,
                userInfo: [NSLocalizedDescriptionKey: "Invalid Spark history query"]
            )
        }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return try sendRequest(
            request,
            responseType: SmokeSparkHistoryResponse.self
        ).data.total
    }

    private func deleteFavorite(id: String, token: String) {
        let baseURL = UITestAPIConfiguration.baseURL
        guard let url = URL(
            string: "\(baseURL)/api/v1/actors/me/favorites/\(id)"
        ) else { return }
        var request = URLRequest(url: url)
        request.httpMethod = "DELETE"
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        _ = try? sendRawRequest(request)
    }

    private func fetchDiscoveryRoot(
        assetID: String,
        token: String
    ) throws -> String {
        try fetchDiscoveryPath(assetID: assetID, token: token).rootActivityID
    }

    private func fetchDiscoveryPath(
        assetID: String,
        token: String
    ) throws -> SmokeDiscoveryPathResponse.SmokeDiscoveryPath {
        let baseURL = UITestAPIConfiguration.baseURL
        guard let url = URL(
            string: "\(baseURL)/api/v1/actors/me/favorites/\(assetID)/discovery-path"
        ) else {
            throw NSError(
                domain: "ArcNoteUITests",
                code: 13,
                userInfo: [NSLocalizedDescriptionKey: "Invalid discovery path URL"]
            )
        }
        var request = URLRequest(url: url)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        return try sendRequest(
            request,
            responseType: SmokeDiscoveryPathResponse.self
        ).data
    }

    private func waitForDiscoveryPath(
        assetID: String,
        token: String,
        timeout: TimeInterval = 15,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> SmokeDiscoveryPathResponse.SmokeDiscoveryPath {
        let deadline = Date().addingTimeInterval(timeout)
        var lastError: Error?
        while Date() < deadline {
            do {
                return try fetchDiscoveryPath(assetID: assetID, token: token)
            } catch {
                lastError = error
                RunLoop.current.run(until: Date().addingTimeInterval(0.25))
            }
        }
        XCTFail(
            "Timed out waiting for discovery path: \(lastError?.localizedDescription ?? "unknown")",
            file: file,
            line: line
        )
        throw lastError ?? NSError(
            domain: "ArcNoteUITests",
            code: 14,
            userInfo: [NSLocalizedDescriptionKey: "Discovery path timed out"]
        )
    }

    private func waitForDiscoveryRoot(
        assetID: String,
        token: String,
        timeout: TimeInterval = 15,
        file: StaticString = #filePath,
        line: UInt = #line
    ) throws -> String {
        let deadline = Date().addingTimeInterval(timeout)
        var lastRoot = ""
        var lastError: Error?
        while Date() < deadline {
            do {
                lastRoot = try fetchDiscoveryRoot(assetID: assetID, token: token)
                if !lastRoot.isEmpty { return lastRoot }
            } catch {
                lastError = error
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.3))
        }
        if let lastError {
            XCTFail(
                "Timed out waiting for discovery path; last error: \(lastError)",
                file: file,
                line: line
            )
        } else {
            XCTFail("Timed out waiting for discovery path", file: file, line: line)
        }
        return lastRoot
    }

    private func waitForNotificationReadState(notificationId: String, token: String, expected: Bool, timeout: TimeInterval = 15, file: StaticString = #filePath, line: UInt = #line) {
        let deadline = Date().addingTimeInterval(timeout)
        var lastValue: Bool?
        var lastError: Error?

        while Date() < deadline {
            do {
                lastValue = try fetchNotificationReadState(notificationId: notificationId, token: token)
                if lastValue == expected {
                    return
                }
            } catch {
                lastError = error
            }
            RunLoop.current.run(until: Date().addingTimeInterval(0.4))
        }

        if let lastError {
            XCTFail("Timed out waiting for notification read state \(expected); last error: \(lastError)", file: file, line: line)
        } else {
            XCTFail("Timed out waiting for notification read state \(expected); last value: \(String(describing: lastValue))", file: file, line: line)
        }
    }

    private func waitForMissing(_ identifier: String, timeout: TimeInterval = 10, file: StaticString = #filePath, line: UInt = #line) {
        let element = app.descendants(matching: .any)[identifier]
        let predicate = NSPredicate(format: "exists == false")
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        let result = XCTWaiter.wait(for: [expectation], timeout: timeout)
        XCTAssertEqual(result, .completed, "Identifier still exists: \(identifier)", file: file, line: line)
    }

    private func fetchLocalSmokeSession() -> SmokeSession? {
        if let cachedSession = Self.cachedSmokeSession {
            return cachedSession
        }

        let result = fetchFreshSmokeSession() ?? fetchLocalPhoneSmokeSession()
        Self.cachedSmokeSession = result
        return result
    }

    private func fetchFreshSmokeSession() -> SmokeSession? {
        let environment = ProcessInfo.processInfo.environment
        let email = environment["CHORAI_UI_TEST_EMAIL"] ?? "ios-smoke-a-20260619@example.com"
        let password = environment["CHORAI_UI_TEST_PASSWORD"] ?? "Password123"
        return fetchSmokeSession(email: email, password: password)
    }

    private func fetchSmokeSession(
        email: String,
        password: String,
        baseURL: String? = nil
    ) -> SmokeSession? {
        let environment = ProcessInfo.processInfo.environment
        let resolvedBaseURL = baseURL
            ?? UITestAPIConfiguration.baseURL(in: environment)
        guard let url = URL(string: "\(resolvedBaseURL)/api/auth/login") else {
            return nil
        }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try? JSONSerialization.data(withJSONObject: [
            "email": email,
            "password": password
        ])

        let semaphore = DispatchSemaphore(value: 0)
        let result = OSAllocatedUnfairLock(initialState: SmokeSession?.none)

        URLSession.shared.dataTask(with: request) { data, _, _ in
            defer { semaphore.signal() }
            guard let data = data,
                  let response = try? JSONDecoder().decode(LoginResponse.self, from: data) else {
                return
            }

            result.withLock {
                $0 = SmokeSession(
                    token: response.data.token,
                    actorId: response.data.user.id,
                    email: response.data.user.email,
                    username: response.data.user.username
                )
            }
        }.resume()

        _ = semaphore.wait(timeout: .now() + 10)
        return result.withLock { $0 }
    }

    private func fetchLocalPhoneSmokeSession(
        phone phoneOverride: String? = nil
    ) -> SmokeSession? {
        let environment = ProcessInfo.processInfo.environment
        let baseURL = UITestAPIConfiguration.baseURL(in: environment)
        let phone = phoneOverride
            ?? environment["CHORAI_UI_TEST_PHONE"]
            ?? "+8613907111234"
        let password = environment["CHORAI_UI_TEST_PASSWORD"]
            ?? "Password123"

        func request(path: String, body: [String: String]) -> SmokeSession? {
            guard let url = URL(string: "\(baseURL)\(path)") else {
                return nil
            }
            var request = URLRequest(url: url)
            request.httpMethod = "POST"
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try? JSONSerialization.data(withJSONObject: body)

            let semaphore = DispatchSemaphore(value: 0)
            let result = OSAllocatedUnfairLock(initialState: SmokeSession?.none)
            URLSession.shared.dataTask(with: request) { data, _, _ in
                defer { semaphore.signal() }
                guard let data,
                      let response = try? JSONDecoder().decode(
                          LoginResponse.self,
                          from: data
                      ) else {
                    return
                }
                result.withLock {
                    $0 = SmokeSession(
                        token: response.data.token,
                        actorId: response.data.user.id,
                        email: response.data.user.email,
                        username: response.data.user.username
                    )
                }
            }.resume()
            _ = semaphore.wait(timeout: .now() + 10)
            return result.withLock { $0 }
        }

        if let session = request(
            path: "/api/auth/login",
            body: [
                "credential_type": "phone",
                "phone": phone,
                "password": password
            ]
        ) {
            return session
        }

        var registrationBody = [
            "phone": phone,
            "password": password,
        ]
        if let accessCode = environment["CHORAI_UI_TEST_ACCESS_CODE"],
           !accessCode.isEmpty {
            registrationBody["access_code"] = accessCode
            registrationBody["idempotency_key"] = environment[
                "CHORAI_UI_TEST_ACCESS_IDEMPOTENCY_KEY"
            ] ?? "ios-phone-register-\(phone.filter(\.isNumber))"
        } else {
            registrationBody["invite_code"] = environment[
                "CHORAI_UI_TEST_INVITE_CODE"
            ] ?? "LOCAL-OK"
        }

        return request(
            path: "/api/auth/phone/register",
            body: registrationBody
        )
    }

    private func sendRequest<T: Decodable>(_ request: URLRequest, responseType: T.Type) throws -> T {
        let data = try sendRawRequest(request)
        return try JSONDecoder().decode(T.self, from: data)
    }

    private func sendRawRequest(_ request: URLRequest, timeout: TimeInterval = 15) throws -> Data {
        let semaphore = DispatchSemaphore(value: 0)
        let responseState = OSAllocatedUnfairLock(initialState: (
            data: Data?.none, response: URLResponse?.none, error: (any Error)?.none
        ))

        URLSession.shared.dataTask(with: request) { data, response, error in
            responseState.withLock { $0 = (data, response, error) }
            semaphore.signal()
        }.resume()

        if semaphore.wait(timeout: .now() + timeout) == .timedOut {
            throw NSError(domain: "ArcNoteUITests", code: 3, userInfo: [NSLocalizedDescriptionKey: "Timed out waiting for Go API response"])
        }

        let received = responseState.withLock { $0 }
        if let responseError = received.error {
            throw responseError
        }

        guard let httpResponse = received.response as? HTTPURLResponse else {
            throw NSError(domain: "ArcNoteUITests", code: 4, userInfo: [NSLocalizedDescriptionKey: "Missing HTTP response"])
        }

        let data = received.data ?? Data()
        guard (200..<300).contains(httpResponse.statusCode) else {
            let body = String(data: data, encoding: .utf8) ?? ""
            throw NSError(
                domain: "ArcNoteUITests",
                code: httpResponse.statusCode,
                userInfo: [NSLocalizedDescriptionKey: "Go API returned \(httpResponse.statusCode): \(body)"]
            )
        }

        return data
    }

}
