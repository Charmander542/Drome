import XCTest

/// Launches the podcast-mini fixture at AX5 and checks Now Playing plus mini
/// player controls stay on screen and can be tapped.
final class AccessibilityNowPlayingWalk: XCTestCase {
    private var app: XCUIApplication!

    override func setUpWithError() throws {
        continueAfterFailure = false
        app = XCUIApplication()
        app.launchArguments += [
            "-UITestPodcastMini",
            "-UIPreferredContentSizeCategoryName",
            "UICTContentSizeCategoryAccessibilityXXXL",
        ]
        app.launch()
    }

    func testAX5NowPlayingAndMiniPlayerControlsAreOnScreen() throws {
        let skip = app.buttons["drome.onboarding.skip"]
        if skip.waitForExistence(timeout: 4), skip.isHittable {
            skip.tap()
        }

        let showPodcast = app.buttons["drome.uitest.show-podcast"]
        if showPodcast.waitForExistence(timeout: 4), showPodcast.isHittable {
            showPodcast.tap()
        }

        let podcastPlay = element("drome.podcast.mini.play")
        assertHittableOnScreen(podcastPlay, named: "Podcast mini play")

        let open = element("drome.podcast.mini.open")
        assertHittableOnScreen(open, named: "Podcast mini open")
        open.tap()

        let podcastNowPlaying = app.descendants(matching: .any)["drome.podcast.nowplaying.screen"]
        XCTAssertTrue(podcastNowPlaying.waitForExistence(timeout: 6), "Podcast Now Playing missing")
        assertHittableOnScreen(
            element("drome.podcast.nowplaying.play"),
            named: "Podcast Now Playing play")
        assertHittableOnScreen(
            element("drome.podcast.nowplaying.output"),
            named: "Podcast Now Playing output")

        dismissNowPlaying(podcastNowPlaying)

        let showMusic = app.buttons["drome.uitest.show-music"]
        XCTAssertTrue(showMusic.waitForExistence(timeout: 4), "Music chrome switch missing")
        if showMusic.isHittable {
            showMusic.tap()
        }

        assertHittableOnScreen(element("drome.music.mini.play"), named: "Music mini play")

        let musicOpen = element("drome.music.mini.open")
        assertHittableOnScreen(musicOpen, named: "Music mini open")
        musicOpen.tap()

        let musicNowPlaying = app.descendants(matching: .any)["drome.nowplaying.screen"]
        XCTAssertTrue(musicNowPlaying.waitForExistence(timeout: 6), "Music Now Playing missing")
        assertHittableOnScreen(
            element("drome.nowplaying.transport.play"),
            named: "Music Now Playing play")
        assertHittableOnScreen(
            element("drome.nowplaying.shuffle"),
            named: "Music Now Playing shuffle")
        assertHittableOnScreen(
            element("drome.nowplaying.repeat"),
            named: "Music Now Playing repeat")
    }

    private func element(_ identifier: String) -> XCUIElement {
        app.descendants(matching: .any)[identifier]
    }

    /// Accessibility Now Playing only dismisses from the top chrome, so a
    /// center swipe would scroll the pane instead.
    private func dismissNowPlaying(_ screen: XCUIElement) {
        let start = screen.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.08))
        let end = screen.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.72))
        start.press(forDuration: 0.05, thenDragTo: end)
    }

    private func assertHittableOnScreen(
        _ element: XCUIElement,
        named name: String,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        XCTAssertTrue(
            element.waitForExistence(timeout: 8),
            "\(name) missing",
            file: file,
            line: line)
        XCTAssertTrue(element.isHittable, "\(name) is not hittable", file: file, line: line)
        let frame = element.frame
        let window = app.windows.firstMatch.frame
        XCTAssertFalse(frame.isEmpty, "\(name) has an empty frame", file: file, line: line)
        XCTAssertGreaterThanOrEqual(frame.minX, window.minX - 1, "\(name) is off the left edge", file: file, line: line)
        XCTAssertLessThanOrEqual(frame.maxX, window.maxX + 1, "\(name) is off the right edge", file: file, line: line)
        XCTAssertGreaterThanOrEqual(frame.minY, window.minY - 1, "\(name) is off the top edge", file: file, line: line)
        XCTAssertLessThanOrEqual(frame.maxY, window.maxY + 1, "\(name) is off the bottom edge", file: file, line: line)
    }
}
