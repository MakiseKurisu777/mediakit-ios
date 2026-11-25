import UIKit
import XCTest

@MainActor
final class MediaKitUITests: XCTestCase {
    func testSettingsFromAllTools() {
        continueAfterFailure = false
        let app = XCUIApplication()
        XCUIDevice.shared.orientation = .portrait
        app.launch()
        for (title, id) in [("下载", "downloads"), ("提取", "extract"), ("超分", "upscale")] {
            tool(title, id: id, in: app).tap()
            app.buttons["app.settings"].tap()
            let backup = item("settings.backups", in: app)
            XCTAssertTrue(backup.waitForExistence(timeout: 5))
            XCTAssertTrue(item("settings.resolver", in: app).exists)
            if id == "downloads" {
                backup.tap()
                XCTAssertTrue(app.buttons["backup.create"].waitForExistence(timeout: 5))
                XCTAssertTrue(app.buttons["backup.restore"].exists)
                XCTAssertTrue(app.buttons["backup.location"].exists)
                capture("BackupSettings", app)
                app.navigationBars["备份与恢复"].buttons.firstMatch.tap()
            }
            app.buttons["settings.done"].tap()
            XCTAssertTrue(tool(title, id: id, in: app).isSelected)
        }
    }

    func testNativePlaybackScrubbing() {
        continueAfterFailure = false
        let app = XCUIApplication()
        XCUIDevice.shared.orientation = .portrait
        app.launch()
        item("folder.Archive", in: app).tap()
        findMovie("Interview A", in: app).tap()
        let pause = app.buttons.matching(NSPredicate(format: "label CONTAINS[c] 'Pause' OR label CONTAINS '暂停'")).firstMatch
        if pause.waitForExistence(timeout: 4) { pause.tap() }
        capture("NativePlayer", app)
        let sliders = app.sliders.allElementsBoundByIndex.filter(\.isHittable)
        guard let position = sliders.max(by: { $0.frame.width < $1.frame.width }) else {
            XCTFail("The native playback scrubber was unavailable")
            return
        }
        let before = String(describing: position.value ?? "")
        position.coordinate(withNormalizedOffset: CGVector(dx: 0.18, dy: 0.5))
            .press(forDuration: 0.1, thenDragTo: position.coordinate(withNormalizedOffset: CGVector(dx: 0.75, dy: 0.5)))
        let changed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            String(describing: position.value ?? "") != before
        }, object: nil)
        XCTAssertEqual(XCTWaiter.wait(for: [changed], timeout: 3), .completed)
        XCTAssertTrue(position.exists)
        print("Native playback position after a single drag: \(before) → \(String(describing: position.value ?? ""))")
        capture("ScrubbedPlayer", app)
        let screen = app.frame
        let topLeadingButtons = app.buttons.allElementsBoundByIndex.filter {
            $0.isHittable && $0.frame.midX < screen.minX + screen.width * 0.25 &&
            $0.frame.midY < screen.minY + screen.height * 0.15
        }
        guard let close = topLeadingButtons.min(by: { $0.frame.midX < $1.frame.midX }) else {
            XCTFail("The native player close button was unavailable")
            return
        }
        close.tap()
        XCTAssertTrue(app.navigationBars["Archive"].waitForExistence(timeout: 5))
        XCTAssertTrue(findMovie("Interview A", in: app).isHittable)
    }

    func testBarSwitchingAndScrolling() {
        continueAfterFailure = false
        let app = XCUIApplication()
        XCUIDevice.shared.orientation = .portrait
        app.launch()

        let downloads = tool("下载", id: "downloads", in: app)
        let extract = tool("提取", id: "extract", in: app)
        let upscale = tool("超分", id: "upscale", in: app)
        XCTAssertTrue(downloads.waitForExistence(timeout: 12))
        XCTAssertTrue(downloads.isSelected)
        capture("Downloads", app)

        if UIDevice.current.userInterfaceIdiom == .phone {
            XCTAssertEqual(app.tabBars.firstMatch.buttons.count, 3)
            XCTAssertLessThan(downloads.frame.midX, extract.frame.midX)
            XCTAssertLessThan(extract.frame.midX, upscale.frame.midX)
            XCTAssertGreaterThan(downloads.frame.midY, app.frame.midY)
            if #available(iOS 26.0, *) {
                downloads.press(forDuration: 0.55, thenDragTo: extract,
                                withVelocity: .slow, thenHoldForDuration: 0.45)
                XCTAssertTrue(extract.isSelected)
                XCTAssertTrue(app.navigationBars["提取"].exists)
                capture("DraggedTab", app)
                downloads.tap()
            }
        }

        extract.tap()
        XCTAssertTrue(extract.isSelected)
        XCTAssertTrue(app.navigationBars["提取"].exists)
        upscale.tap()
        XCTAssertTrue(upscale.isSelected)
        XCTAssertTrue(app.navigationBars["超分"].exists)
        downloads.tap()
        XCTAssertTrue(downloads.isSelected)

        let search = app.textFields["downloads.search"]
        XCTAssertTrue(search.exists && search.isHittable, "Search must be visible at the top of Downloads")
        let expandedHeight = app.navigationBars["下载"].frame.height
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.50, dy: 0.76))
            .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.50, dy: 0.28)))
        let wasCollapsed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            app.navigationBars["下载"].frame.height < expandedHeight - 16 && !(search.exists && search.isHittable)
        }, object: nil)
        capture("Scrolled", app)
        XCTAssertEqual(XCTWaiter.wait(for: [wasCollapsed], timeout: 5), .completed)
    }

    func testBrowserAndBatchMove() {
        continueAfterFailure = false
        let app = XCUIApplication()
        XCUIDevice.shared.orientation = .portrait
        app.launch()

        app.buttons["downloads.add"].tap()
        app.buttons["新建文件夹"].tap()
        let alert = app.alerts["新建文件夹"]
        XCTAssertTrue(alert.waitForExistence(timeout: 4))
        alert.textFields.firstMatch.tap()
        alert.textFields.firstMatch.typeText("Clips")
        alert.buttons["新建"].tap()
        let clips = item("folder.Clips", in: app)
        XCTAssertTrue(clips.waitForExistence(timeout: 4))
        clips.tap()
        XCTAssertTrue(app.navigationBars["Clips"].waitForExistence(timeout: 4))
        XCTAssertTrue(app.staticTexts["文件夹是空的"].exists)

        let browser = app.buttons["downloads.browser"]
        browser.tap()
        let close = app.buttons["browser.close"]
        let address = app.buttons["browser.address"]
        XCTAssertTrue(close.waitForExistence(timeout: 6) && close.isHittable)
        let downloads = tool("下载", id: "downloads", in: app)
        XCTAssertFalse(downloads.exists && downloads.isHittable)
        XCTAssertTrue(address.isHittable)
        XCTAssertFalse(close.frame.intersects(address.frame))
        capture("Browser", app)
        address.tap()
        XCTAssertTrue(app.navigationBars["网页地址"].waitForExistence(timeout: 4))
        app.buttons["取消"].tap()
        close.tap()
        XCTAssertTrue(app.navigationBars["Clips"].waitForExistence(timeout: 4))
        app.navigationBars["Clips"].buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["下载"].waitForExistence(timeout: 4))

        app.buttons["downloads.select"].tap()
        let move = app.buttons["downloads.move"]
        XCTAssertTrue(move.exists && !move.isEnabled)
        findMovie("Interview A", in: app).tap()
        XCTAssertTrue(move.isEnabled)
        findMovie("Interview B", in: app).tap()
        XCTAssertTrue(move.label.contains("2"))
        capture("Selection", app)
        move.tap()
        app.buttons["move.folder.Archive"].tap()
        XCTAssertTrue(app.buttons["downloads.select"].waitForExistence(timeout: 5))
        XCTAssertFalse(app.staticTexts["Interview A"].exists)
        XCTAssertFalse(app.staticTexts["Interview B"].exists)

        item("folder.Archive", in: app).tap()
        XCTAssertTrue(app.navigationBars["Archive"].waitForExistence(timeout: 4))
        for title in ["Interview A", "Interview A (2)", "Interview B"] {
            XCTAssertTrue(app.staticTexts[title].waitForExistence(timeout: 4))
        }
        capture("Folder", app)
        tool("提取", id: "extract", in: app).tap()
        downloads.tap()
        XCTAssertTrue(app.navigationBars["Archive"].exists)
        app.navigationBars["Archive"].buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["下载"].waitForExistence(timeout: 4))
    }

    private func tool(_ title: String, id: String, in app: XCUIApplication) -> XCUIElement {
        if UIDevice.current.userInterfaceIdiom == .pad {
            return app.buttons["tool.\(id)"]
        }
        return app.tabBars.buttons[title]
    }

    private func item(_ identifier: String, in app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: identifier).firstMatch
    }

    private func findMovie(_ title: String, in app: XCUIApplication) -> XCUIElement {
        let label = app.staticTexts[title]
        XCTAssertTrue(label.waitForExistence(timeout: 4))
        return label
    }

    private func capture(_ name: String, _ app: XCUIApplication) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}
