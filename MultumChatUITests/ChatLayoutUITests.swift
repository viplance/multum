import XCTest

@MainActor
final class ChatLayoutUITests: XCTestCase {
    func testReactionFailurePreservesComposerAndSidebarTopLayout() throws {
        let app = XCUIApplication()
        app.launchArguments = ["--demo", "--ui-test-simulate-reaction-error"]
        app.launch()

        let window = app.windows.firstMatch
        XCTAssertTrue(window.waitForExistence(timeout: 15), "Main window should appear")

        // Select a chat in the sidebar (Google Chat demo chat or first chat)
        let googleChatCell = app.staticTexts["Maya Lin (Google Chat)"].firstMatch
        if googleChatCell.waitForExistence(timeout: 5) {
            googleChatCell.click()
        } else {
            let firstCell = app.outlines.firstMatch.cells.firstMatch
            XCTAssertTrue(firstCell.waitForExistence(timeout: 5))
            firstCell.click()
        }

        let composer = app.textViews["composerTextField"].exists
            ? app.textViews["composerTextField"]
            : app.textFields["composerTextField"]
        XCTAssertTrue(composer.waitForExistence(timeout: 5), "Composer input should exist before reaction")

        let sendButton = app.buttons["composerSendButton"]
        XCTAssertTrue(sendButton.waitForExistence(timeout: 5), "Send button should exist before reaction")

        let windowFrame = window.frame
        XCTAssertTrue(windowFrame.contains(composer.frame), "Composer \(composer.frame) must be inside window \(windowFrame) before reaction")
        XCTAssertTrue(composer.isHittable, "Composer must be hittable before reaction")

        let filterBar = app.groups["sidebarFilterBar"].exists
            ? app.groups["sidebarFilterBar"]
            : app.buttons["All"]
        XCTAssertTrue(filterBar.waitForExistence(timeout: 5), "Filter bar should exist before reaction")

        let settingsButton = app.buttons["sidebarSettingsButton"]
        if settingsButton.exists {
            XCTAssertGreaterThanOrEqual(
                filterBar.frame.minY,
                settingsButton.frame.maxY - 2,
                "Filter bar \(filterBar.frame) should sit below Settings button \(settingsButton.frame)"
            )
        }

        // Right-click the last visible message bubble to trigger the reaction menu
        let scrollView = app.scrollViews.element(boundBy: app.scrollViews.count - 1)
        XCTAssertTrue(scrollView.exists)
        let clickPoint = scrollView.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.85))
        clickPoint.rightClick()

        let likeButton = app.buttons["👍"].firstMatch
        if likeButton.waitForExistence(timeout: 3) {
            likeButton.click()
        } else {
            // Fallback: trigger any visible menu item if emoji button is exposed as menuItem
            let menuItem = app.menuItems["👍"].firstMatch
            if menuItem.waitForExistence(timeout: 2) {
                menuItem.click()
            }
        }

        // Give SwiftUI / scroll animations time to settle
        Thread.sleep(forTimeInterval: 1.0)

        let postWindowFrame = window.frame
        XCTAssertTrue(composer.exists, "Composer must still exist after reaction")
        XCTAssertTrue(postWindowFrame.contains(composer.frame), "Composer \(composer.frame) must remain inside window \(postWindowFrame) after reaction")
        XCTAssertTrue(composer.isHittable, "Composer must remain hittable after reaction")
        XCTAssertTrue(sendButton.exists && postWindowFrame.contains(sendButton.frame), "Send button must remain inside window after reaction")
        XCTAssertTrue(filterBar.exists, "Filter bar must remain visible after reaction")
        if settingsButton.exists {
            XCTAssertGreaterThanOrEqual(
                filterBar.frame.minY,
                settingsButton.frame.maxY - 2,
                "Filter bar \(filterBar.frame) must not overlap Settings button \(settingsButton.frame) after reaction"
            )
        }
    }
}
