import XCTest
import UIKit
import Vision

final class LyricsReadingUITests: XCTestCase {
    override func setUpWithError() throws {
        continueAfterFailure = false
    }

    func testHistoryPreviewDisconnectScrollSyncReopenAndClear() {
        let app = XCUIApplication()
        app.launchArguments = ["--history-reading-ui-test"]
        app.launch()
        func row(_ id: Int) -> XCUIElement {
            app.staticTexts.matching(NSPredicate(format: "label CONTAINS %@", "Fixture #\(id).")).firstMatch
        }
        func waitForRemoval(_ element: XCUIElement) {
            let gone = XCTNSPredicateExpectation(predicate: NSPredicate(format: "exists == false"), object: element)
            XCTAssertEqual(XCTWaiter.wait(for: [gone], timeout: 5), .completed)
        }
        XCTAssertTrue(row(30).waitForExistence(timeout: 8))
        app.buttons["Drop"].tap()
        waitForRemoval(row(30))
        app.buttons["Sync"].tap()
        XCTAssertTrue(app.staticTexts["Done 1"].waitForExistence(timeout: 6))
        let anchor = row(2)
        for _ in 0..<10 {
            if anchor.exists && anchor.isHittable { break }
            app.swipeUp()
        }
        XCTAssertTrue(anchor.isHittable)
        let y = anchor.frame.midY
        app.buttons["Sync"].tap()
        XCTAssertTrue(app.staticTexts["Done 2"].waitForExistence(timeout: 6))
        XCTAssertTrue(anchor.isHittable)
        XCTAssertEqual(anchor.frame.midY, y, accuracy: 12)
        app.buttons["Open"].tap()
        XCTAssertTrue(row(31).waitForExistence(timeout: 6))
        app.buttons["Clear"].tap()
        waitForRemoval(row(31))
        app.buttons["Open"].tap()
        XCTAssertFalse(row(31).waitForExistence(timeout: 2))
    }

    private func launch(_ arguments: [String] = []) -> XCUIApplication {
        let app = XCUIApplication()
        app.launchArguments = ["--lyrics-reading-ui-test", "-lyricsDisplayMode", "originalTranslationRomanization"] + arguments
        app.launch()
        return app
    }

    private func dragLyrics(_ list: XCUIElement, in app: XCUIApplication, down: Bool = false) {
        // Large type nests two scroll views. Keep both touch points inside the
        // visible portion of the inner list so the outer page cannot own the swipe.
        let visible = list.frame.intersection(app.frame)
        XCTAssertGreaterThan(visible.height, 50)
        let origin = app.coordinate(withNormalizedOffset: .zero)
        let start = origin.withOffset(CGVector(dx: visible.midX, dy: visible.minY + visible.height * (down ? 0.25 : 0.75)))
        let end = origin.withOffset(CGVector(dx: visible.midX, dy: visible.minY + visible.height * (down ? 0.75 : 0.25)))
        start.press(forDuration: 0.05, thenDragTo: end, withVelocity: .slow, thenHoldForDuration: 0.12)
    }

    // Simulate an incoming data update via one short press. These controls
    // exist only in the fixture. Production controls still receive normal taps.
    private func sendFixtureUpdate(_ name: String, in app: XCUIApplication) {
        let control = app.buttons["fixture.\(name)"]
        XCTAssertTrue(control.isHittable)
        control.press(forDuration: 0.1)
    }

    func testFollowCentersAdjacentPlaybackAndSlidingWindowAtUnchangedArrayIndex() {
        for argument in ["--sliding-window", "--adjacent-playback"] {
            let app = launch([argument])
            let list = app.scrollViews["fullLyrics.list"]
            XCTAssertTrue(list.waitForExistence(timeout: 5))
            if argument == "--adjacent-playback" {
                sendFixtureUpdate("fill", in: app)
                XCTAssertEqual(app.buttons["fixture.fill"].value as? String, "ready")
                let original = app.buttons["fullLyrics.line.22"]
                XCTAssertTrue(original.waitForExistence(timeout: 3))
                XCTAssertTrue(original.isSelected)
                XCTAssertEqual(original.frame.midY, list.frame.midY, accuracy: 12)
            }
            for next in 23...26 {
                sendFixtureUpdate("advance", in: app)
                XCTAssertEqual(app.buttons["fixture.advance"].value as? String, String(next))
                let row = app.buttons["fullLyrics.line.\(next)"]
                XCTAssertTrue(row.waitForExistence(timeout: 3))
                XCTAssertTrue(row.isSelected)
                XCTAssertTrue(row.isHittable)
                XCTAssertEqual(row.frame.midY, list.frame.midY, accuracy: 12)
                XCTAssertFalse(app.buttons["fullLyrics.returnToCurrent"].exists)
            }
            XCTAssertEqual(app.staticTexts["fixture.seeks"].label, "0")
            attach(app, "lyrics-follow" + argument)
            app.terminate()
        }
    }

    func testBrowsingSurvivesPlaybackAndWindowExpansionThenReturnsAndChangesTrack() throws {
        let app = launch()
        let list = app.scrollViews["fullLyrics.list"]
        XCTAssertTrue(list.waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["fullLyrics.line.22"].isSelected, "A nonzero window must highlight the array position for line 22")
        XCTAssertEqual(app.buttons["fullLyrics.line.22"].frame.midY, list.frame.midY, accuracy: 12)
        dragLyrics(list, in: app)
        let resume = app.buttons["fullLyrics.returnToCurrent"]
        XCTAssertTrue(resume.waitForExistence(timeout: 3))
        let viewport = list.frame
        let row = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'fullLyrics.line.'"))
            .allElementsBoundByIndex.first {
                // A clipped row can remain hittable in the accessibility tree.
                // Measure a complete visible row as the actual reading anchor.
                $0.isHittable && $0.frame.minY >= viewport.minY && $0.frame.maxY <= viewport.maxY
            }
        XCTAssertNotNil(row)
        guard let row else { return }
        let identifier = row.identifier
        let lineNumber = try XCTUnwrap(identifier.split(separator: ".").last)
        let renderedOriginal = "Lyric line \(lineNumber)"
        let readingY = row.frame.minY
        attach(app, "lyrics-before-fill")
        try assertRendered(renderedOriginal, in: app)
        print("Reading anchor before fill: \(identifier) y=\(readingY), viewport=\(viewport)")
        sendFixtureUpdate("fill", in: app)
        XCTAssertEqual(app.buttons["fixture.fill"].value as? String, "ready")
        attach(app, "lyrics-immediate-after-fill")
        print("Reading anchor after fill: \(app.buttons[identifier].frame)")
        XCTAssertTrue(app.buttons["fullLyrics.line.22"].isSelected)
        XCTAssertTrue(resume.exists)
        XCTAssertTrue(app.buttons[identifier].isHittable, "The nonzero window row must remain visible after full lyrics arrive")
        XCTAssertEqual(app.buttons[identifier].frame.minY, readingY, accuracy: 12, "Expanding the same document must preserve the reading anchor")
        try assertRendered(renderedOriginal, in: app)
        try assertRendered("Translation \(lineNumber)", in: app)
        attach(app, "lyrics-rendered-after-fill")
        sendFixtureUpdate("advance", in: app)
        XCTAssertEqual(app.buttons["fixture.advance"].value as? String, "32")
        XCTAssertTrue(resume.exists)
        XCTAssertTrue(app.buttons[identifier].isHittable, "Playback must not take over browsing")
        resume.tap()
        XCTAssertFalse(resume.exists)
        XCTAssertTrue(app.buttons["fullLyrics.line.32"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["fullLyrics.line.32"].isHittable)
        XCTAssertEqual(app.buttons["fullLyrics.line.32"].frame.midY, list.frame.midY, accuracy: 12)
        sendFixtureUpdate("advance", in: app)
        XCTAssertEqual(app.buttons["fixture.advance"].value as? String, "42")
        let target = app.buttons["fullLyrics.line.42"]
        let reached = target.waitForExistence(timeout: 3)
        attach(app, "lyrics-follow-second-jump")
        XCTAssertTrue(reached)
        XCTAssertTrue(target.isHittable)
        XCTAssertTrue(target.isSelected)
        XCTAssertEqual(target.frame.midY, list.frame.midY, accuracy: 12)
        dragLyrics(list, in: app, down: true)
        XCTAssertTrue(resume.waitForExistence(timeout: 3))
        sendFixtureUpdate("track", in: app)
        XCTAssertFalse(resume.exists)
        XCTAssertTrue(app.buttons["fullLyrics.line.3"].waitForExistence(timeout: 3))
        XCTAssertTrue(app.buttons["fullLyrics.line.3"].isHittable)
        XCTAssertEqual(app.staticTexts["fixture.seeks"].label, "0")
        attach(app, "lyrics-real-browse-return-track")
    }

    func testDragReleaseDoesNotSeekAndOrdinaryTapSeeksOnce() {
        let app = launch()
        let list = app.scrollViews["fullLyrics.list"]
        XCTAssertTrue(list.waitForExistence(timeout: 5))
        dragLyrics(list, in: app)
        XCTAssertTrue(app.buttons["fullLyrics.returnToCurrent"].waitForExistence(timeout: 3))
        XCTAssertEqual(app.staticTexts["fixture.seeks"].label, "0")
        let row = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'fullLyrics.line.'"))
            .allElementsBoundByIndex.first { $0.isHittable }
        XCTAssertNotNil(row)
        row?.tap()
        XCTAssertEqual(app.staticTexts["fixture.seeks"].label, "1")
        attach(app, "lyrics-real-single-seek")
    }

    func testSecondaryRetryAndProgressKeepBrowsingAnchorAndNeverSeek() throws {
        for (language, expected) in [("zh-Hans", "重试翻译"), ("en", "Retry Translation")] {
            let app = launch(["--secondary-status","-appLanguage",language])
            let retry = app.buttons["fullLyrics.retry.translation"]
            XCTAssertTrue(retry.waitForExistence(timeout: 5))
            XCTAssertTrue(retry.isHittable)
            XCTAssertEqual(retry.label,expected)
            XCTAssertGreaterThanOrEqual(retry.frame.height,44)
            XCTAssertFalse(app.buttons["fullLyrics.retry.romanization"].exists)
            attach(app, "lyrics-retry-\(language)")
            retry.tap()
            let first = app.staticTexts.matching(NSPredicate(format:"label CONTAINS '12/120'")).firstMatch
            XCTAssertTrue(first.waitForExistence(timeout:3))
            XCTAssertFalse(retry.exists)
            let list = app.scrollViews["fullLyrics.list"]
            dragLyrics(list, in:app)
            let resume = app.buttons["fullLyrics.returnToCurrent"]
            XCTAssertTrue(resume.waitForExistence(timeout:3))
            let viewport = list.frame
            let anchor = try XCTUnwrap(app.buttons.matching(NSPredicate(format:"identifier BEGINSWITH 'fullLyrics.line.'"))
                .allElementsBoundByIndex.first {
                    $0.isHittable && $0.frame.minY >= viewport.minY && $0.frame.maxY <= viewport.maxY
                })
            let id = anchor.identifier
            let previous = anchor.frame.minY
            sendFixtureUpdate("advance", in: app)
            let next = app.staticTexts.matching(NSPredicate(format:"label CONTAINS '24/120'")).firstMatch
            XCTAssertTrue(next.waitForExistence(timeout:3))
            XCTAssertTrue(resume.exists)
            XCTAssertEqual(app.buttons[id].frame.minY,previous,accuracy:3)
            XCTAssertEqual(app.staticTexts["fixture.seeks"].label,"0")
            attach(app, "lyrics-progress-\(language)")
            app.terminate()
        }
    }

    func testEnglishDisplayModesAreFullyRenderedAndDoNotSeek() throws {
        let app = launch(["--secondary-status", "-appLanguage", "en"])
        let retry = app.buttons["fullLyrics.retry.translation"]
        XCTAssertTrue(retry.waitForExistence(timeout: 5))
        // A segmented picker can expose the full accessibility label even if
        // its visible label has been truncated. Check the pixels as well.
        try assertRendered("Romanization", in: app)
        let modes = ["original", "originalTranslation", "originalRomanization", "originalTranslationRomanization"]
        let buttons = modes.map { app.buttons["fullLyrics.mode." + $0] }
        let labels = ["Original", "Translation", "Romanization", "All"]
        let font = UIFont.systemFont(ofSize: 15, weight: .medium) // .subheadline at the fixture's .large size
        for (i, button) in buttons.enumerated() {
            XCTAssertTrue(button.isHittable, labels[i])
            XCTAssertEqual(button.label, labels[i])
            XCTAssertGreaterThanOrEqual(button.frame.width, 44)
            XCTAssertGreaterThanOrEqual(button.frame.height, 44)
            let labelWidth = (labels[i] as NSString).size(withAttributes: [.font: font]).width
            XCTAssertGreaterThanOrEqual(button.frame.width, labelWidth + 6, labels[i])
            if i > 0 { XCTAssertGreaterThanOrEqual(button.frame.minX, buttons[i-1].frame.maxX) }
        }
        XCTAssertTrue(buttons[3].isSelected)
        for i in [2, 1, 0, 3] {
            buttons[i].tap()
            XCTAssertTrue(buttons[i].isSelected, labels[i])
            XCTAssertEqual(buttons.filter { $0.isSelected }.count, 1)
            XCTAssertEqual(retry.exists, i == 1 || i == 3)
            XCTAssertEqual(app.staticTexts["fixture.seeks"].label, "0")
            if i == 2 { attach(app, "lyrics-romanization-en") }
        }
    }

    func testNarrowAndLargerTypeMenusStillSelectRomanization() {
        for (flag, name) in [("--large-type", "large"), ("--narrow-lyrics", "narrow")] {
            let app = launch([flag, "--secondary-status", "-appLanguage", "en"])
            let control = app.buttons["fullLyrics.displayMode"]
            XCTAssertTrue(control.waitForExistence(timeout: 5))
            XCTAssertTrue(control.isHittable)
            XCTAssertGreaterThanOrEqual(control.frame.height, 44)
            XCTAssertTrue(app.buttons["fullLyrics.retry.translation"].exists)
            control.tap()
            let option = app.buttons["Romanization"].firstMatch
            XCTAssertTrue(option.waitForExistence(timeout: 3))
            option.tap()
            XCTAssertTrue(app.buttons["fullLyrics.retry.translation"].waitForNonExistence(timeout: 3))
            XCTAssertEqual(control.value as? String, "Romanization")
            XCTAssertEqual(app.staticTexts["fixture.seeks"].label, "0")
            attach(app, "lyrics-\(name)-romanization-en")
            app.terminate()
        }
    }

    func testStatisticsExplanationRendersInChineseAndEnglish() {
        for (language, expected) in [("zh-Hans", "30 秒"), ("en", "30 seconds")] {
            let app = launch(["--statistics", "-appLanguage", language])
            let explanation = app.staticTexts["playbackStats.explanation"]
            XCTAssertTrue(explanation.waitForExistence(timeout: 5))
            if !explanation.isHittable { app.scrollViews.firstMatch.swipeUp() }
            XCTAssertTrue(explanation.isHittable)
            XCTAssertTrue(explanation.label.contains(expected), explanation.label)
            attach(app, "statistics-\(language)")
            app.terminate()
        }
    }

    func testAccessibilitySizeInnerLyricsCanBrowseAndReturn() {
        let app = launch(["--large-type", "--long-lines"])
        let list = app.scrollViews["fullLyrics.list"]
        XCTAssertTrue(list.waitForExistence(timeout: 5))
        XCTAssertTrue(list.isHittable)
        dragLyrics(list, in: app)
        let resume = app.buttons["fullLyrics.returnToCurrent"]
        XCTAssertTrue(resume.waitForExistence(timeout: 3), "The inner lyric gesture must enter browsing")
        let page = app.scrollViews["fullLyrics.page"]
        if !resume.isHittable || !page.frame.intersection(app.frame).contains(resume.frame) {
            // Start outside the inner list to move the surrounding compact page.
            let start = page.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.85))
            let end = page.coordinate(withNormalizedOffset: CGVector(dx: 0.01, dy: 0.25))
            start.press(forDuration: 0.05, thenDragTo: end)
        }
        XCTAssertTrue(resume.isHittable, "Return must remain reachable at accessibility text sizes")
        XCTAssertGreaterThanOrEqual(resume.frame.height, 44)
        resume.tap()
        // Observe the completed SwiftUI render after the animated return.
        XCTAssertTrue(resume.waitForNonExistence(timeout: 3))
        XCTAssertEqual(app.staticTexts["fixture.seeks"].label, "0")
        attach(app, "lyrics-accessibility-real-inner-drag-return")
    }

    private func attach(_ app: XCUIApplication, _ name: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func assertRendered(_ text: String, in app: XCUIApplication) throws {
        let image = try XCTUnwrap(app.screenshot().image.cgImage)
        let request = VNRecognizeTextRequest()
        request.recognitionLevel = .accurate
        request.usesLanguageCorrection = false
        request.recognitionLanguages = ["en-US"]
        try VNImageRequestHandler(cgImage: image, options: [:]).perform([request])
        let visibleText = (request.results ?? []).compactMap { $0.topCandidates(1).first?.string }
        func normalized(_ value: String) -> String {
            value.lowercased().filter { $0.isLetter || $0.isNumber }
        }
        XCTAssertTrue(visibleText.contains { normalized($0).contains(normalized(text)) },
                      "The screenshot must actually render \(text); recognized: \(visibleText)")
    }
}
