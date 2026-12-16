import XCTest

/// Queue sheet Close must be a real button. The path-based stack used to
/// draw the glass xmark and leave it out of the accessibility tree.
final class QueueSheetCloseWalk: XCTestCase {
    func testQueueCloseButtonAtLarge() throws {
        try assertQueueClose(contentSize: "UICTContentSizeCategoryL")
    }

    func testQueueCloseButtonAtXXLarge() throws {
        try assertQueueClose(contentSize: "UICTContentSizeCategoryXXL")
    }

    private func assertQueueClose(contentSize: String) throws {
        let app = XCUIApplication()
        app.launchArguments += [
            "-UITestPodcastMini",
            "-UIPreferredContentSizeCategoryName",
            contentSize,
        ]
        app.launch()

        let skip = app.buttons["drome.onboarding.skip"]
        if skip.waitForExistence(timeout: 4), skip.isHittable {
            skip.tap()
        }

        let showMusic = app.buttons["drome.uitest.show-music"]
        XCTAssertTrue(showMusic.waitForExistence(timeout: 6), "Music chrome switch missing")
        if showMusic.isHittable {
            showMusic.tap()
        }

        let open = app.descendants(matching: .any)["drome.music.mini.open"]
        XCTAssertTrue(open.waitForExistence(timeout: 6), "Music mini open missing")
        XCTAssertTrue(open.isHittable, "Music mini open is not hittable")
        open.tap()

        let nowPlaying = app.descendants(matching: .any)["drome.nowplaying.screen"]
        XCTAssertTrue(nowPlaying.waitForExistence(timeout: 6), "Now Playing missing")

        let queue = app.descendants(matching: .any)["drome.nowplaying.queue"]
        XCTAssertTrue(queue.waitForExistence(timeout: 6), "Queue button missing")
        if !queue.isHittable {
            nowPlaying.swipeUp()
        }
        XCTAssertTrue(queue.isHittable, "Queue button is not hittable")
        queue.tap()

        let screen = app.descendants(matching: .any)["drome.queue.screen"]
        XCTAssertTrue(screen.waitForExistence(timeout: 6), "Queue sheet missing")
        assertClose(app, stage: "opening detent")
        XCTAssertTrue(
            app.descendants(matching: .any)["drome.queue.clear"].exists,
            "Queue Clear identifier missing")

        let topBefore = screen.frame.minY
        let start = screen.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.2))
        let end = app.windows.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.08))
        start.press(forDuration: 0.1, thenDragTo: end)

        let expanded = app.descendants(matching: .any)["drome.queue.screen"]
        XCTAssertTrue(expanded.waitForExistence(timeout: 4), "Queue sheet missing after expand")
        XCTAssertLessThan(
            expanded.frame.minY,
            topBefore - 24,
            "Queue sheet did not expand (minY \(expanded.frame.minY), was \(topBefore))")
        assertClose(app, stage: "expanded")
    }

    private func assertClose(
        _ app: XCUIApplication,
        stage: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let close = app.buttons["drome.queue.close"]
        XCTAssertTrue(close.waitForExistence(timeout: 4), "\(stage): Close missing", file: file, line: line)
        XCTAssertEqual(close.label, "Close", "\(stage): accessibility label", file: file, line: line)
        XCTAssertTrue(close.isHittable, "\(stage): Close is not hittable", file: file, line: line)
        XCTAssertGreaterThanOrEqual(
            close.frame.width, 44,
            "\(stage): Close width \(close.frame.width)",
            file: file, line: line)
        XCTAssertGreaterThanOrEqual(
            close.frame.height, 44,
            "\(stage): Close height \(close.frame.height)",
            file: file, line: line)
    }
}
