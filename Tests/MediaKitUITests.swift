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
            app.buttons["app.settings"].firstMatch.tap()
            let backup = item("settings.backups", in: app)
            XCTAssertTrue(backup.waitForExistence(timeout: 5))
            XCTAssertTrue(item("settings.resolver", in: app).exists)
            if id == "downloads" {
                backup.tap()
                XCTAssertTrue(app.buttons["backup.create"].firstMatch.waitForExistence(timeout: 5))
                XCTAssertTrue(app.buttons["backup.restore"].firstMatch.exists)
                XCTAssertTrue(app.buttons["backup.location"].firstMatch.exists)
                capture("BackupSettings", app)
                app.navigationBars["备份与恢复"].buttons.firstMatch.tap()
            }
            app.buttons["settings.done"].firstMatch.tap()
            assertTabSelected(tool(title, id: id, in: app), title: title, in: app)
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
        // UISlider-style scrubbers only respond when the drag starts on the thumb, so start from the
        // current percentage reported in the slider's value instead of a fixed point on the track.
        func thumbFraction(_ raw: String) -> CGFloat {
            let digits = raw.filter { $0.isNumber || $0 == "." }
            let pct = Double(digits) ?? 0
            return CGFloat(max(0.02, min(0.9, pct / 100)))
        }
        var after = before
        var lastValue = before
        for attempt in 0..<2 {
            let target: CGFloat = attempt == 0 ? 0.72 : 0.55
            position.coordinate(withNormalizedOffset: CGVector(dx: thumbFraction(lastValue), dy: 0.5))
                .press(forDuration: 0.15, thenDragTo: position.coordinate(withNormalizedOffset: CGVector(dx: target, dy: 0.5)))
            let deadline = Date().addingTimeInterval(8)
            while Date() < deadline {
                after = String(describing: position.value ?? "")
                if after != before { break }
                usleep(250_000)
            }
            if after != before { break }
            lastValue = after
        }
        XCTAssertTrue(position.exists)
        XCTAssertNotEqual(after, before, "原生播放器拖动进度条后进度未变化: \(before)")
        print("Native playback position after a single drag: \(before) → \(after)")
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

    func testEmptyLinkActionsFocusInput() {
        let app = XCUIApplication()
        for (title, id, action) in [("提取", "extract", "解析"), ("GitHub", "github", "打开仓库")] {
            // Relaunch per tool: dismissing the keyboard on iOS 26 can minimize the tab bar, leaving
            // the next tab switch hitting a stale frame. A fresh launch keeps every iteration deterministic.
            app.terminate()
            app.launch()
            let tab = tool(title, id: id, in: app)
            XCTAssertTrue(tab.waitForExistence(timeout: 12), "找不到标签 \(title)")
            tab.tap()
            XCTAssertFalse(app.buttons["查看示例"].firstMatch.exists)
            let submit = app.buttons[action].firstMatch
            XCTAssertTrue(submit.waitForExistence(timeout: 8) && submit.isEnabled, "缺少可用按钮 \(action)")
            submit.tap()
            XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 6), "空链接点击 \(action) 未聚焦输入框")
            app.swipeDown()
        }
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
        assertTabSelected(downloads, title: "下载", in: app)
        capture("Downloads", app)

        if UIDevice.current.userInterfaceIdiom == .phone {
            XCTAssertEqual(app.tabBars.firstMatch.buttons.count, 4)
            XCTAssertFalse(app.tabBars.buttons["Ferry"].exists)
            XCTAssertLessThan(downloads.frame.midX, extract.frame.midX)
            XCTAssertLessThan(extract.frame.midX, upscale.frame.midX)
            XCTAssertGreaterThan(downloads.frame.midY, app.frame.midY)
            if #available(iOS 26.0, *) {
                downloads.press(forDuration: 0.55, thenDragTo: extract,
                                withVelocity: .slow, thenHoldForDuration: 0.45)
                assertTabSelected(extract, title: "提取", in: app)
                XCTAssertTrue(app.navigationBars["提取"].exists)
                capture("DraggedTab", app)
                downloads.tap()
            }
        }

        extract.tap()
        assertTabSelected(extract, title: "提取", in: app)
        XCTAssertTrue(app.navigationBars["提取"].exists)
        upscale.tap()
        assertTabSelected(upscale, title: "超分", in: app)
        XCTAssertTrue(app.navigationBars["超分"].exists)
        downloads.tap()
        assertTabSelected(downloads, title: "下载", in: app)

        let search = app.textFields["downloads.search"]
        XCTAssertTrue(search.exists && search.isHittable, "Search must be visible at the top of Downloads")
        let expandedHeight = app.navigationBars["下载"].frame.height
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.50, dy: 0.76))
            .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.50, dy: 0.28)))
        let wasCollapsed = XCTNSPredicateExpectation(predicate: NSPredicate { _, _ in
            app.navigationBars["下载"].frame.height < expandedHeight - 16
        }, object: nil)
        capture("Scrolled", app)
        XCTAssertTrue(search.isHittable)
        XCTAssertEqual(XCTWaiter.wait(for: [wasCollapsed], timeout: 5), .completed)
    }

    func testBrowserAndBatchMove() {
        continueAfterFailure = false
        let app = XCUIApplication()
        XCUIDevice.shared.orientation = .portrait
        app.launch()

        app.buttons["downloads.add"].firstMatch.tap()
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

        let browser = app.buttons["downloads.browser"].firstMatch
        browser.tap()
        let close = app.buttons["browser.close"].firstMatch
        let address = app.textFields["browser.address"]
        XCTAssertTrue(close.waitForExistence(timeout: 6) && close.isHittable)
        let downloads = tool("下载", id: "downloads", in: app)
        XCTAssertFalse(downloads.exists && downloads.isHittable)
        XCTAssertTrue(address.isHittable)
        XCTAssertFalse(close.frame.intersects(address.frame))
        capture("Browser", app)
        address.tap()
        XCTAssertTrue(app.keyboards.firstMatch.waitForExistence(timeout: 4))
        app.buttons["取消"].firstMatch.tap()
        close.tap()
        XCTAssertTrue(app.navigationBars["Clips"].waitForExistence(timeout: 5))
        for _ in 0..<3 where !app.navigationBars["下载"].exists {
            let back = app.navigationBars["Clips"].buttons.firstMatch
            if back.exists { back.tap() }
            _ = app.navigationBars["下载"].waitForExistence(timeout: 3)
        }
        XCTAssertTrue(app.navigationBars["下载"].waitForExistence(timeout: 4))

        app.buttons["downloads.select"].firstMatch.tap()
        let move = app.buttons["downloads.move"].firstMatch
        XCTAssertTrue(move.exists && !move.isEnabled)
        findMovie("Interview A", in: app).tap()
        XCTAssertTrue(move.isEnabled)
        findMovie("Interview B", in: app).tap()
        XCTAssertTrue(move.label.contains("2"))
        capture("Selection", app)
        move.tap()
        app.buttons["move.folder.Archive"].firstMatch.tap()
        XCTAssertTrue(app.buttons["downloads.select"].firstMatch.waitForExistence(timeout: 5))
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

    func testBrowserDownloadKeepsPageAndFollowsTabChanges() async throws {
        let fixture = URL(string: "http://127.0.0.1:8391/")!
        let request = URLRequest(url: fixture, timeoutInterval: 3)
        guard let (_, response) = try? await URLSession.shared.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else {
            throw XCTSkip("Start the local HLS demo fixture on port 8391 before running this test.")
        }
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launch()

        app.buttons["downloads.browser"].firstMatch.tap()
        let field = app.textFields["browser.address"]
        XCTAssertTrue(field.waitForExistence(timeout: 5))
        field.tap()
        field.typeText(fixture.absoluteString + "\n")

        let demoButton = app.webViews.buttons["TS 音画合一"]
        XCTAssertTrue(demoButton.waitForExistence(timeout: 12))
        if UIDevice.current.userInterfaceIdiom == .phone {
            app.navigationBars["浏览器"].swipeDown()
            XCTAssertTrue(app.buttons["downloads.browser"].firstMatch.waitForExistence(timeout: 5))
            app.buttons["downloads.browser"].firstMatch.tap()
            XCTAssertTrue(demoButton.waitForExistence(timeout: 5))
        }
        demoButton.tap()
        app.buttons["browser.candidates"].firstMatch.tap()
        let candidate = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", "index.m3u8")).firstMatch
        XCTAssertTrue(candidate.waitForExistence(timeout: 12))
        candidate.tap()

        let download = app.buttons["下载为 MP4"].firstMatch
        XCTAssertTrue(download.waitForExistence(timeout: 12))
        download.tap()
        let status = app.buttons["browser.downloadStatus"].firstMatch
        XCTAssertTrue(status.waitForExistence(timeout: 12))
        XCTAssertTrue(app.buttons["browser.close"].firstMatch.isHittable)
        XCTAssertTrue(demoButton.exists)

        let newTab = app.buttons["browser.newTab"].firstMatch
        if !newTab.isHittable { app.buttons["浏览器更多操作"].firstMatch.tap() }
        XCTAssertTrue(newTab.waitForExistence(timeout: 6))
        newTab.tap()
        XCTAssertTrue(app.staticTexts["打开视频网页"].waitForExistence(timeout: 6))
        XCTAssertTrue(status.exists)

        status.tap()
        XCTAssertTrue(app.navigationBars["浏览器下载"].waitForExistence(timeout: 6))
        XCTAssertTrue(app.staticTexts["已保存到视频库"].waitForExistence(timeout: 45))
        capture("BrowserDownload", app)
    }

    private func assertTabSelected(_ el: XCUIElement, title: String, in app: XCUIApplication,
                                   file: StaticString = #filePath, line: UInt = #line) {
        if el.isSelected { return }
        // iOS 26 / iPadOS 18 floating tab bars do not always expose the selected trait to XCUITest;
        // fall back to asserting that the tab's page is actually on screen.
        if app.navigationBars[title].waitForExistence(timeout: 3) { return }
        XCTFail("标签 \(title) 未被选中", file: file, line: line)
    }

    private func tool(_ title: String, id: String, in app: XCUIApplication) -> XCUIElement {
        let tab = app.tabBars.buttons[title].firstMatch
        return tab.exists || UIDevice.current.userInterfaceIdiom != .pad ? tab : app.buttons[title].firstMatch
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
