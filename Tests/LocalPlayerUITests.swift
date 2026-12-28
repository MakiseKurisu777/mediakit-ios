import UIKit
import XCTest

@MainActor
final class LocalPlayerUITests: XCTestCase {

    // MARK: - Helpers

    private func any(_ id: String, _ app: XCUIApplication) -> XCUIElement {
        app.descendants(matching: .any).matching(identifier: id).firstMatch
    }

    private func launchApp() -> XCUIApplication {
        continueAfterFailure = false
        XCUIDevice.shared.orientation = .portrait
        let app = XCUIApplication()
        app.launchEnvironment["MEDIAKIT_UI_TEST_KEEP_HUD"] = "1"
        app.launchEnvironment["MEDIAKIT_UI_TEST_HOLD_ITEM"] = "1"
        app.launch()
        XCTAssertTrue(app.navigationBars["下载"].waitForExistence(timeout: 15), "未进入下载首页")
        return app
    }

    private func capture(_ name: String) {
        let attachment = XCTAttachment(screenshot: XCUIScreen.main.screenshot())
        attachment.name = name
        attachment.lifetime = .keepAlways
        add(attachment)
    }

    private func alive(_ el: XCUIElement) -> Bool {
        guard el.exists else { return false }
        let f = el.frame
        guard f.width > 2, f.height > 2, f.minX.isFinite, f.minY.isFinite else { return false }
        return el.isHittable
    }

    private func labelContains(_ el: XCUIElement, _ needle: String, _ timeout: TimeInterval = 20) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if el.exists && el.label.contains(needle) { return true }
            usleep(200_000)
        }
        return el.exists && el.label.contains(needle)
    }

    private func probeValue(_ key: String, in label: String) -> String? {
        for part in label.components(separatedBy: "|") where part.hasPrefix(key + "=") {
            return String(part.dropFirst(key.count + 1))
        }
        return nil
    }

    private func waitProbe(_ key: String, equals expected: String, _ status: XCUIElement, timeout: TimeInterval = 20) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if status.exists, probeValue(key, in: status.label) == expected { return true }
            usleep(200_000)
        }
        return status.exists && probeValue(key, in: status.label) == expected
    }

    /// SwiftUI List 的 Switch 元素中心可能落在标题/空白区域，点右侧滑块并用 value 校验，失败则重试。
    private func setSwitch(_ toggle: XCUIElement, on: Bool, in app: XCUIApplication) -> Bool {
        let want = on ? "1" : "0"
        for attempt in 0..<3 {
            if (toggle.value as? String) == want { return true }
            if !toggle.exists { return false }
            let dx: CGFloat = attempt == 0 ? 0.92 : (attempt == 1 ? 0.82 : 0.5)
            toggle.coordinate(withNormalizedOffset: CGVector(dx: dx, dy: 0.5)).tap()
            usleep(700_000)
        }
        return (toggle.value as? String) == want
    }

    private func parseT(_ status: XCUIElement) -> Double {
        guard let s = probeValue("t", in: status.label) else { return -1 }
        return Double(s) ?? -1
    }

    private func scrollToHittable(_ el: XCUIElement, in app: XCUIApplication, maxUp: Int = 20, maxDown: Int = 8) -> Bool {
        for _ in 0..<maxUp {
            if alive(el) { return waitForStableHittable(el, stableFor: 0.5) }
            app.swipeUp(velocity: .slow)
            usleep(300_000)
        }
        for _ in 0..<maxDown {
            if alive(el) { return waitForStableHittable(el, stableFor: 0.5) }
            app.swipeDown(velocity: .slow)
            usleep(300_000)
        }
        return alive(el) && waitForStableHittable(el, stableFor: 0.5)
    }

    private func ensureDownloadsRoot(_ app: XCUIApplication) {
        let tab = app.tabBars.firstMatch.buttons["下载"].firstMatch.exists ? app.tabBars.firstMatch.buttons["下载"].firstMatch : app.buttons["下载"].firstMatch
        if alive(tab) { tab.tap() }
        for _ in 0..<4 where !app.navigationBars["下载"].exists {
            let back = app.navigationBars.firstMatch.buttons.firstMatch
            if alive(back) { back.tap() }
            _ = app.navigationBars["下载"].waitForExistence(timeout: 3)
        }
        XCTAssertTrue(app.navigationBars["下载"].waitForExistence(timeout: 6))
    }

    private func ensureHUD(_ app: XCUIApplication) -> XCUIElement {
        let ref = any("universal.playPause", app)
        for _ in 0..<4 {
            if alive(ref) { return ref }
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.42)).tap()
            usleep(500_000)
        }
        return ref
    }

    @discardableResult
    private func tapOrFail(_ id: String, in app: XCUIApplication, timeout: TimeInterval = 8) -> Bool {
        let el = any(id, app)
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if alive(el) {
                el.tap()
                return true
            }
            usleep(200_000)
        }
        return false
    }

    @discardableResult
    private func tapHUD(_ id: String, in app: XCUIApplication) -> Bool {
        let el = any(id, app)
        for _ in 0..<3 {
            _ = ensureHUD(app)
            if alive(el) {
                el.tap()
                return true
            }
            usleep(300_000)
        }
        return false
    }

    /// Opens a HUD-driven sheet and waits for its Done control; retries if a tap races a transition.
    @discardableResult
    private func openSheet(_ buttonID: String, doneID: String, in app: XCUIApplication, attempts: Int = 3) -> Bool {
        let done = any(doneID, app)
        for _ in 0..<attempts {
            if done.exists { return true }
            guard tapHUD(buttonID, in: app) else {
                usleep(300_000)
                continue
            }
            if done.waitForExistence(timeout: 4) { return true }
        }
        return done.exists
    }

    /// Taps the time-entry field until the software keyboard actually appears, then types digits via the
    /// on-screen keys. iOS 26 occasionally drops the first synthetic tap on a sheet TextField; retrying the
    /// tap (with slightly different hit points) is deterministic, whereas calling typeText unfocused aborts
    /// the whole test with "Neither element nor any descendant has keyboard focus".
    @discardableResult
    private func typeIntoSeekField(_ text: String, in app: XCUIApplication) -> Bool {
        let field = any("universal.seekField", app)
        let keyboard = app.keyboards.firstMatch
        for attempt in 0..<4 {
            if keyboard.exists { break }
            guard alive(field) else { return false }
            switch attempt {
            case 0: field.tap()
            case 1: field.coordinate(withNormalizedOffset: CGVector(dx: 0.35, dy: 0.5)).tap()
            case 2: field.doubleTap()
            default: field.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.5)).tap()
            }
            if keyboard.waitForExistence(timeout: 3) { break }
        }
        guard keyboard.exists else { return false }
        for ch in text {
            let key = app.keys[String(ch)]
            guard key.waitForExistence(timeout: 3) else { return false }
            key.tap()
        }
        return true
    }

    private func waitTimeNear(_ target: Double, status: XCUIElement, tolerance: Double = 1.5, timeout: TimeInterval = 12) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if abs(parseT(status) - target) <= tolerance { return true }
            usleep(200_000)
        }
        return abs(parseT(status) - target) <= tolerance
    }

    @discardableResult
    private func pausePlayback(_ status: XCUIElement, in app: XCUIApplication, timeout: TimeInterval = 12) -> Bool {
        if status.exists, probeValue("playing", in: status.label) == "0" { return true }
        guard tapHUD("universal.playPause", in: app) else { return false }
        return waitProbe("playing", equals: "0", status, timeout: timeout)
    }

    @discardableResult
    private func resumePlayback(_ status: XCUIElement, in app: XCUIApplication, timeout: TimeInterval = 12) -> Bool {
        if status.exists, probeValue("playing", in: status.label) == "1" { return true }
        guard tapHUD("universal.playPause", in: app) else { return false }
        return waitProbe("playing", equals: "1", status, timeout: timeout)
    }

    /// Drags the progress thumb from its current position to `fraction` (UISlider ignores plain taps on
    /// the track, so the gesture must start on the thumb and drag to the target).
    @discardableResult
    private func scrubSlider(to fraction: CGFloat, status: XCUIElement, in app: XCUIApplication) -> Double {
        let slider = any("universal.seekSlider", app)
        guard alive(slider) else { return parseT(status) }
        let dur = Double(probeValue("dur", in: status.label) ?? "") ?? 0
        let targetFrac = max(0.02, min(0.98, fraction))
        for attempt in 0..<3 {
            let cur = parseT(status)
            let curFrac: CGFloat = dur > 0 ? CGFloat(max(0.02, min(0.98, cur / dur))) : 0.02
            slider.coordinate(withNormalizedOffset: CGVector(dx: curFrac, dy: 0.5))
                .press(forDuration: 0.05, thenDragTo: slider.coordinate(withNormalizedOffset: CGVector(dx: targetFrac, dy: 0.5)))
            usleep(800_000)
            let now = parseT(status)
            if dur <= 0 || abs(now / dur - Double(targetFrac)) < 0.12 || attempt == 2 { return now }
            usleep(300_000)
        }
        return parseT(status)
    }

    /// Pause first, then jump to a fixed fraction so subtitle cues and probe values stay deterministic
    /// on slow simulators (playback time stops advancing while UI queries run).
    private func freezeAtFraction(_ fraction: CGFloat, status: XCUIElement, in app: XCUIApplication) {
        if probeValue("playing", in: status.label) == "1" {
            _ = pausePlayback(status, in: app)
        }
        _ = scrubSlider(to: fraction, status: status, in: app)
        _ = waitProbe("playing", equals: "0", status, timeout: 6)
    }

    private func tapAnyButton(title: String, in app: XCUIApplication, timeout: TimeInterval = 8) -> Bool {
        let pred = NSPredicate { _, _ in
            let cands = [app.buttons[title].firstMatch, app.sheets.buttons[title].firstMatch, app.collectionViews.buttons[title].firstMatch]
            return cands.contains { self.alive($0) }
        }
        if XCTWaiter.wait(for: [XCTNSPredicateExpectation(predicate: pred, object: nil)], timeout: timeout) != .completed {
            return false
        }
        for cand in [app.sheets.buttons[title].firstMatch, app.buttons[title].firstMatch, app.collectionViews.buttons[title].firstMatch] where alive(cand) {
            cand.tap()
            return true
        }
        return false
    }

    private func closeAllSheetsIfOpen(_ app: XCUIApplication) {
        let doneIDs = ["universal.subtitleDone", "universal.audioDone", "universal.speedDone", "universal.moreDone",
                       "universal.chaptersDone", "universal.playlistDone", "universal.aspectDone", "universal.sleepDone",
                       "universal.dualDone", "universal.delayDone", "universal.detailsDone"]
        for _ in 0..<3 {
            var closedOne = false
            for id in doneIDs {
                let b = any(id, app)
                if alive(b) {
                    b.tap()
                    usleep(500_000)
                    closedOne = true
                    break
                }
            }
            if !closedOne { return }
        }
    }

    private func closeUniversalPlayer(_ app: XCUIApplication) {
        closeAllSheetsIfOpen(app)
        if any("universal.unlock", app).exists {
            let u = any("universal.unlock", app)
            if alive(u) { u.tap() }
        }
        for _ in 0..<3 {
            if tapHUD("universal.close", in: app) {
                usleep(800_000)
                if !any("universal.statusProbe", app).exists { return }
            }
        }
    }

    private func openUniversalVideo(_ title: String, folder: String? = nil, in app: XCUIApplication) {
        ensureDownloadsRoot(app)
        if let folder {
            let f = any("folder.\(folder)", app)
            XCTAssertTrue(f.waitForExistence(timeout: 5), "根页没有文件夹 \(folder)")
            _ = scrollToHittable(f, in: app, maxUp: 4, maxDown: 0)
            XCTAssertTrue(alive(f))
            f.tap()
            XCTAssertTrue(app.navigationBars[folder].waitForExistence(timeout: 5))
        }
        let txt = app.staticTexts[title].firstMatch
        XCTAssertTrue(scrollToHittable(txt, in: app), "列表中找不到视频 \(title)")
        txt.tap()
        XCTAssertTrue(any("universal.statusProbe", app).waitForExistence(timeout: 12), "点击 \(title) 未打开全能播放器")
    }

    private func revealInterpolationButton(_ id: String, in app: XCUIApplication, timeout: TimeInterval = 20) -> XCUIElement {
        let el = app.buttons[id].firstMatch
        let deadline = Date().addingTimeInterval(timeout)
        while Date() < deadline {
            if alive(el) { return el }
            // The interpolation player's overlay can be hidden while it prepares or after a tap toggled
            // it. Tap the video surface, then check immediately before another tap could hide it again.
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.42)).tap()
            if el.waitForExistence(timeout: 0.8), alive(el) { return el }
            usleep(400_000)
        }
        return el
    }

    /// Waits until an element stays hittable at the same frame for a moment, so taps don't race list deceleration.
    private func waitForStableHittable(_ el: XCUIElement, stableFor: TimeInterval = 0.8, timeout: TimeInterval = 6) -> Bool {
        let deadline = Date().addingTimeInterval(timeout)
        var lastFrame = CGRect.null
        var stableSince = Date()
        while Date() < deadline {
            if alive(el) {
                let f = el.frame
                if !lastFrame.isNull && abs(f.minX - lastFrame.minX) < 1 && abs(f.minY - lastFrame.minY) < 1 {
                    if Date().timeIntervalSince(stableSince) >= stableFor { return true }
                } else {
                    lastFrame = f
                    stableSince = Date()
                }
            } else {
                lastFrame = .null
            }
            usleep(200_000)
        }
        return alive(el)
    }

    private func openMoreSheetItem(_ moreButtonID: String, expectingDoneID: String, in app: XCUIApplication) -> Bool {
        guard tapHUD("universal.more", in: app) else { return false }
        XCTAssertTrue(any("universal.moreDone", app).waitForExistence(timeout: 6), "更多面板未打开")
        for _ in 0..<4 {
            let target = any(moreButtonID, app)
            if alive(target) {
                target.tap()
                if any(expectingDoneID, app).waitForExistence(timeout: 9) { return true }
            }
            // Scroll list inside More sheet to find deeper item
            app.swipeUp(velocity: .slow)
            usleep(350_000)
        }
        return false
    }

    // MARK: - Tests (all prefixed testUniversal so they run after all legacy tests alphabetically)

    func testUniversal01RootMkvDiscoveryPlaybackAndFFmpeg() {
        let app = launchApp()

        // 1. Root-level MKV placed directly in Documents/ (user's exact scenario) is discovered.
        let titleLabel = app.staticTexts["根目录视频"].firstMatch
        XCTAssertTrue(scrollToHittable(titleLabel, in: app), "放进 App 文件夹根目录的 MKV 未被识别显示")
        sleep(2) // allow async thumbnail extraction to finish for screenshot
        capture("Root-MKV-Recognized")
        // Re-check after the screenshot: a list still coasting from the scroll must not send the tap to the top row.
        XCTAssertTrue(scrollToHittable(titleLabel, in: app), "根目录视频行在点击前滚出可点区域")
        XCTAssertTrue(waitForStableHittable(titleLabel), "根目录视频行位置未稳定")
        titleLabel.tap()

        let status = any("universal.statusProbe", app)
        XCTAssertTrue(status.waitForExistence(timeout: 12), "MKV 点击后未进入全能播放器")
        XCTAssertTrue(labelContains(status, "phase=playing", 40), "MKV 未成功开始播放: \(status.label)")
        // Freeze playback so slow simulator queries cannot run the 25s clip into its end / next item.
        XCTAssertTrue(pausePlayback(status, in: app), "点击暂停未生效: \(status.label)")
        XCTAssertTrue(labelContains(status, "dur=25", 15), "MKV 时长探测异常（期望约25秒）: \(status.label)")
        XCTAssertTrue(labelContains(status, "size=960x540", 15), "MKV 分辨率探测异常（期望 960x540）: \(status.label)")
        XCTAssertTrue(labelContains(status, "chapters=0", 5), status.label)

        // 2. FFmpeg runtime isolation verdict must be healthy (proves engine uses AetherLib*, not colliding main static FFmpeg).
        let ff = any("universal.ffmpegProbe", app)
        XCTAssertTrue(labelContains(ff, "FFMPEG_OK", 20), "FFmpeg 符号隔离自检未通过: \(ff.label)")

        // 3. Layout sanity checks on HUD (no overlapping close/title, progress slider visible).
        XCTAssertTrue(ensureHUD(app).exists)
        let closeBtn = any("universal.close", app)
        let titleEl = any("universal.titleLabel", app)
        let slider = any("universal.seekSlider", app)
        XCTAssertTrue(alive(closeBtn))
        XCTAssertTrue(titleEl.exists && titleEl.frame.width > 20)
        XCTAssertFalse(closeBtn.frame.intersects(titleEl.frame), "关闭按钮与标题重叠")
        XCTAssertTrue(slider.exists && slider.frame.width > 120, "进度条不可用: \(slider.exists ? "\(slider.frame)" : "不存在")")
        capture("Universal-RootMKV-Playing-Portrait")

        // 4. Scrubbing works via progress slider.
        _ = ensureHUD(app)
        let beforeT = parseT(status)
        XCTAssertTrue(alive(slider), "进度条不可点击: \(status.label)")
        _ = scrubSlider(to: 0.72, status: status, in: app)
        let seekDeadline = Date().addingTimeInterval(15)
        var seeked = parseT(status)
        while Date() < seekDeadline {
            seeked = parseT(status)
            if seeked >= 15 && seeked > beforeT + 1 { break }
            usleep(200_000)
        }
        XCTAssertTrue(seeked >= 15 && seeked > beforeT + 1, "拖动进度条未生效 before=\(beforeT) after=\(seeked): \(status.label)")
        capture("Universal-RootMKV-AfterSeek")

        // 5. Rotate button works and returns without error.
        if tapHUD("universal.rotate", in: app) {
            sleep(2)
            XCTAssertTrue(labelContains(status, "dur=25", 12), "旋转后播放状态丢失: \(status.label)")
            capture("Universal-RootMKV-Landscape")
            // Restore portrait via rotate button or orientation override
            if tapHUD("universal.rotate", in: app) {
                sleep(1)
            } else {
                XCUIDevice.shared.orientation = .portrait
                sleep(1)
            }
        }
        XCUIDevice.shared.orientation = .portrait
        closeUniversalPlayer(app)
        XCTAssertTrue(app.navigationBars["下载"].waitForExistence(timeout: 8), "关闭全能播放器后未返回下载页")
    }

    func testUniversal02AnimeFolderAndSubtitleAudioTracks() {
        let app = launchApp()
        ensureDownloadsRoot(app)

        // 1. 番剧 folder and nested 第二季 folder both visible inside it.
        let animeFolder = any("folder.番剧", app)
        XCTAssertTrue(animeFolder.waitForExistence(timeout: 6))
        animeFolder.tap()
        XCTAssertTrue(app.navigationBars["番剧"].waitForExistence(timeout: 5))
        XCTAssertTrue(any("folder.第二季", app).waitForExistence(timeout: 5), "番剧内子文件夹 第二季 未显示")
        XCTAssertTrue(app.staticTexts["anime-ep01"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["anime-ep02"].exists)
        sleep(2)
        capture("Anime-Folder-List")

        // Enter 第二季 to verify nested scan finds 特别篇03 (then navigate back).
        let deepFolder = any("folder.第二季", app)
        deepFolder.tap()
        XCTAssertTrue(app.navigationBars["第二季"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.staticTexts["特别篇03"].waitForExistence(timeout: 5), "嵌套子目录 番剧/第二季 内的 MKV 未识别")
        capture("Deep-Folder-SecondSeason")
        app.navigationBars["第二季"].buttons.firstMatch.tap()
        XCTAssertTrue(app.navigationBars["番剧"].waitForExistence(timeout: 5))

        // 2. Open anime-ep01 -> external ASS (zh preferred) auto-loads and renders.
        app.staticTexts["anime-ep01"].tap()
        let status = any("universal.statusProbe", app)
        XCTAssertTrue(status.waitForExistence(timeout: 12))
        XCTAssertTrue(labelContains(status, "phase=playing", 40), "番剧 MKV 未播放: \(status.label)")

        // Lock playback to single-episode repeat and pause near the start so slow simulator queries
        // cannot run the 26s clip into its end while subtitle tracks are being probed.
        var repeatSet = false
        for _ in 0..<3 {
            _ = tapHUD("universal.repeatQuick", in: app)
            if waitProbe("repeat", equals: "single", status, timeout: 6) { repeatSet = true; break }
        }
        XCTAssertTrue(repeatSet, "循环模式切换未生效: \(status.label)")
        freezeAtFraction(0.15, status: status, in: app)

        XCTAssertTrue(labelContains(status, "chapters=2", 10), "内嵌章节未识别: \(status.label)")
        XCTAssertTrue(labelContains(status, "trackCountA=2", 10), "双音轨未识别: \(status.label)")

        // External zh-CN ASS is index 0 of sidecars -> track ID 100000.
        XCTAssertTrue(waitProbe("sub", equals: "100000", status, timeout: 25), "未自动优先选中外挂中文字幕: \(status.label)")
        let cue = any("universal.cueProbe", app)
        XCTAssertTrue(labelContains(cue, "外部简中字幕自动加载成功", 20), "外挂 ASS 字幕未渲染出文本: \(cue.label)")
        XCTAssertTrue(labelContains(any("universal.ffmpegProbe", app), "FFMPEG_OK", 15))

        // Verify real on-screen subtitle view renders with nonzero size.
        let renderedSubtitle = app.descendants(matching: .any).matching(NSPredicate(format: "label == %@", "外部简中字幕自动加载成功")).firstMatch
        XCTAssertTrue(renderedSubtitle.waitForExistence(timeout: 10), "画面上未找到渲染出的字幕控件")
        var subtitleFrameOK = false
        let frameDeadline = Date().addingTimeInterval(10)
        while Date() < frameDeadline {
            let f = renderedSubtitle.frame
            if f.width > 100 && f.height > 12 { subtitleFrameOK = true; break }
            usleep(300_000)
        }
        XCTAssertTrue(subtitleFrameOK, "字幕控件尺寸异常: \(renderedSubtitle.frame)")
        _ = ensureHUD(app)
        capture("Universal-ExternalASS-AutoPlaying")

        // 3. Subtitle panel lists all tracks (2 embedded + 2 external + off), switch to embedded ASS (id=3).
        XCTAssertTrue(openSheet("universal.subtitleButton", doneID: "universal.subtitleDone", in: app), "字幕面板未打开")
        for tid in ["3", "4", "100000", "100001"] {
            XCTAssertTrue(any("universal.subtitleTrack.\(tid)", app).waitForExistence(timeout: 5), "字幕面板缺少轨道 \(tid)")
        }
        XCTAssertTrue(any("universal.importSubtitle", app).exists, "缺少手动导入外挂字幕按钮")
        capture("Universal-SubtitlePanel-Tracks")

        _ = tapOrFail("universal.subtitleTrack.3", in: app)
        XCTAssertTrue(any("universal.subtitleDone", app).waitForExistence(timeout: 5))
        _ = tapOrFail("universal.subtitleDone", in: app)
        XCTAssertTrue(waitProbe("sub", equals: "3", status, timeout: 15), "切换到内封 ASS 轨 3 未生效: \(status.label)")
        XCTAssertTrue(labelContains(cue, "EMBEDDED_ASS_MARKER_内封绿字", 18), "内封 ASS 字幕未显示: \(cue.label)")

        // 4. Switch external Japanese ASS (100001).
        XCTAssertTrue(openSheet("universal.subtitleButton", doneID: "universal.subtitleDone", in: app), "字幕面板未打开")
        _ = tapOrFail("universal.subtitleTrack.100001", in: app)
        _ = tapOrFail("universal.subtitleDone", in: app)
        XCTAssertTrue(waitProbe("sub", equals: "100001", status, timeout: 15), "切换日文外挂轨未生效: \(status.label)")
        XCTAssertTrue(labelContains(cue, "外部日本語字幕テスト", 15), "日文外挂字幕未显示: \(cue.label)")

        // 5. Audio track switching between the two tracks (saved history may resume on either one).
        let audioBefore = probeValue("audio", in: status.label)
        let targetAudio = audioBefore == "2" ? "1" : "2"
        XCTAssertTrue(openSheet("universal.audioButton", doneID: "universal.audioDone", in: app), "音轨面板未打开")
        XCTAssertTrue(any("universal.audioTrack.1", app).exists && any("universal.audioTrack.2", app).exists, "音轨列表缺少两条音轨: \(status.label)")
        capture("Universal-AudioTracksPanel")
        _ = tapOrFail("universal.audioTrack.\(targetAudio)", in: app)
        _ = tapOrFail("universal.audioDone", in: app)
        XCTAssertTrue(waitProbe("audio", equals: targetAudio, status, timeout: 25), "切换音轨到 \(targetAudio) 未生效: \(status.label)")
        XCTAssertNotEqual(probeValue("audio", in: status.label), audioBefore, "音轨 ID 未发生变化")

        // Switch back to audio 1 and external zh subtitle 100000 for a clean screenshot with dual subtitles later.
        XCTAssertTrue(openSheet("universal.subtitleButton", doneID: "universal.subtitleDone", in: app), "字幕面板未打开")
        _ = tapOrFail("universal.subtitleTrack.100000", in: app)
        _ = tapOrFail("universal.subtitleDone", in: app)
        XCTAssertTrue(waitProbe("sub", equals: "100000", status, timeout: 20))

        closeUniversalPlayer(app)
        XCTAssertTrue(app.navigationBars["番剧"].waitForExistence(timeout: 8), "关闭后未停留在番剧文件夹页")
    }

    func testUniversal03DualSubtitleChaptersDelayAspectSpeedABAndBookmarks() {
        let app = launchApp()
        openUniversalVideo("anime-ep01", folder: "番剧", in: app)
        let status = any("universal.statusProbe", app)
        XCTAssertTrue(labelContains(status, "phase=playing", 40), status.label)
        XCTAssertTrue(tapHUD("universal.repeatQuick", in: app))
        XCTAssertTrue(waitProbe("repeat", equals: "single", status, timeout: 12))
        // Freeze playback near the start: both the external zh cue (0.3–24.8s) and the embedded
        // ASS cue (0.5–25.5s) overlap there, and paused time stops racing the slow simulator.
        freezeAtFraction(0.15, status: status, in: app)
        // Reopening may restore the previously picked subtitle track; explicitly pick external zh.
        if probeValue("sub", in: status.label) != "100000" {
            XCTAssertTrue(openSheet("universal.subtitleButton", doneID: "universal.subtitleDone", in: app), "字幕面板未打开")
            XCTAssertTrue(tapOrFail("universal.subtitleTrack.100000", in: app), "字幕面板缺少外挂简中轨道")
            _ = tapOrFail("universal.subtitleDone", in: app)
        }
        XCTAssertTrue(waitProbe("sub", equals: "100000", status, timeout: 15), "外挂简中字幕轨未激活: \(status.label)")
        let cue = any("universal.cueProbe", app)
        XCTAssertTrue(labelContains(cue, "外部简中字幕自动加载成功", 15), "外挂简中字幕未渲染: \(cue.label)")

        // 1. Dual subtitles: primary external zh (100000) + secondary embedded ASS (3) -> P[外部...]S[内封...] simultaneously!
        XCTAssertTrue(openMoreSheetItem("universal.moreDual", expectingDoneID: "universal.dualDone", in: app), "双字幕面板未从更多打开")
        let dualTarget = any("universal.dualTrack.3", app)
        XCTAssertTrue(dualTarget.waitForExistence(timeout: 5), "副字幕列表缺少内封 ASS 轨道 3")
        _ = tapOrFail("universal.dualTrack.3", in: app)
        _ = tapOrFail("universal.dualDone", in: app)
        XCTAssertTrue(waitProbe("sub2", equals: "3", status, timeout: 15), "副字幕轨未激活: \(status.label)")
        XCTAssertTrue(labelContains(cue, "外部简中字幕自动加载成功", 12), "主字幕丢失: \(cue.label)")
        XCTAssertTrue(labelContains(cue, "内封绿字", 15), "副字幕叠层未同步显示: \(cue.label)")
        _ = ensureHUD(app)
        capture("Universal-DualSubtitles-Rendered")
        closeAllSheetsIfOpen(app)
        usleep(400_000)

        // Clear secondary subtitle via Dual sheet off button (or leave on for further tests; leaving off keeps layout clean).
        if tapHUD("universal.more", in: app) {
            _ = any("universal.moreDone", app).waitForExistence(timeout: 5)
            if any("universal.moreDual", app).waitForExistence(timeout: 3) {
                any("universal.moreDual", app).tap()
                if any("universal.dualDone", app).waitForExistence(timeout: 6) {
                    _ = tapOrFail("universal.dual.off", in: app)
                    _ = tapOrFail("universal.dualDone", in: app)
                    _ = waitProbe("sub2", equals: "-1", status, timeout: 12)
                }
            }
        }
        closeAllSheetsIfOpen(app)

        // 2. Speed 1.5x -> verify rate=1.50 -> restore 1.0x.
        XCTAssertTrue(openMoreSheetItem("universal.moreSpeed", expectingDoneID: "universal.speedDone", in: app), "倍速面板未打开")
        tapOrFail("universal.speedPreset.4", in: app) // offset 4 = 1.5x
        capture("Universal-SpeedSheet")
        tapOrFail("universal.speedDone", in: app)
        XCTAssertTrue(waitProbe("rate", equals: "1.50", status, timeout: 12), "1.5x 倍速未生效: \(status.label)")
        XCTAssertTrue(tapHUD("universal.speedButton", in: app), "底部倍速快捷按钮不可用")
        XCTAssertTrue(any("universal.speedDone", app).waitForExistence(timeout: 5))
        tapOrFail("universal.speedPreset.2", in: app) // 1.0x
        tapOrFail("universal.speedDone", in: app)
        XCTAssertTrue(waitProbe("rate", equals: "1.00", status, timeout: 12), "恢复 1.0x 未生效")

        // 3. Aspect ratio fill + zoom 1.5x then restore fit & 1.0 zoom.
        XCTAssertTrue(openMoreSheetItem("universal.moreAspect", expectingDoneID: "universal.aspectDone", in: app), "画面比例面板未打开")
        _ = tapOrFail("universal.aspect.fill", in: app) // closes sheet automatically
        XCTAssertTrue(waitProbe("aspect", equals: "fill", status, timeout: 12), "铺满比例未生效: \(status.label)")
        sleep(1)
        capture("Universal-AspectFill")
        XCTAssertTrue(openMoreSheetItem("universal.moreAspect", expectingDoneID: "universal.aspectDone", in: app))
        tapOrFail("universal.zoomPreset.1.5", in: app)
        tapOrFail("universal.aspectDone", in: app)
        XCTAssertTrue(waitProbe("zoom", equals: "1.50", status, timeout: 12), "画面缩放未生效: \(status.label)")
        XCTAssertTrue(openMoreSheetItem("universal.moreAspect", expectingDoneID: "universal.aspectDone", in: app))
        tapOrFail("universal.zoomReset", in: app)
        tapOrFail("universal.aspect.fit", in: app)
        XCTAssertTrue(waitProbe("zoom", equals: "1.00", status, timeout: 12))
        XCTAssertTrue(waitProbe("aspect", equals: "fit", status, timeout: 12))

        // 4. Chapters + bookmark + precise jump via 章节/跳转 chip.
        XCTAssertTrue(tapHUD("universal.chapterChip", in: app), "章节跳转快捷芯片不可用")
        XCTAssertTrue(any("universal.chaptersDone", app).waitForExistence(timeout: 6))
        let addBookmark = any("universal.addBookmark", app)
        XCTAssertTrue(scrollToHittable(addBookmark, in: app, maxUp: 6, maxDown: 2), "章节面板缺少添加书签按钮")
        addBookmark.tap()
        let seekField = any("universal.seekField", app)
        XCTAssertTrue(scrollToHittable(seekField, in: app, maxUp: 6, maxDown: 6), "章节面板缺少精确跳转输入框")
        XCTAssertTrue(typeIntoSeekField("12", in: app), "精确跳转输入框未获得键盘焦点: \(status.label)")
        XCTAssertTrue(tapOrFail("universal.seekConfirm", in: app), "精确跳转确认按钮不可点击")
        XCTAssertTrue(waitTimeNear(12, status: status, tolerance: 1.5, timeout: 15), "精确跳转到 12 秒未生效: \(status.label)")
        XCTAssertTrue(waitProbe("bookmarks", equals: "1", status, timeout: 12), "添加书签未生效: \(status.label)")
        _ = ensureHUD(app)
        capture("Universal-AfterChapterJump")
        usleep(600_000)
        closeAllSheetsIfOpen(app)

        // 5. Subtitle & audio delay controls.
        XCTAssertTrue(openMoreSheetItem("universal.moreDelay", expectingDoneID: "universal.delayDone", in: app), "延迟面板未打开")
        tapOrFail("universal.subDelayPlus05", in: app)
        let subDelayValue = any("universal.subDelayValue", app)
        XCTAssertTrue(labelContains(subDelayValue, "+0.5", 4), "字幕延迟 +0.5 按钮增量异常: \(subDelayValue.label)")
        tapOrFail("universal.delayDone", in: app)
        XCTAssertTrue(waitProbe("subDelay", equals: "0.50", status, timeout: 12), "字幕延迟 +0.5 未生效: \(status.label)")
        XCTAssertTrue(openMoreSheetItem("universal.moreDelay", expectingDoneID: "universal.delayDone", in: app))
        tapOrFail("universal.subDelayReset", in: app)
        tapOrFail("universal.delayDone", in: app)
        XCTAssertTrue(waitProbe("subDelay", equals: "0.00", status, timeout: 12))

        // 6. A-B loop mark A -> mark B -> clear A-B.
        XCTAssertTrue(tapHUD("universal.more", in: app))
        XCTAssertTrue(any("universal.moreDone", app).waitForExistence(timeout: 6))
        let abButton = any("universal.moreAB", app)
        XCTAssertTrue(scrollToHittable(abButton, in: app, maxUp: 8, maxDown: 2), "更多面板内找不到 A-B 循环")
        abButton.tap()
        let clearAB = any("universal.clearAB", app)
        XCTAssertTrue(scrollToHittable(clearAB, in: app, maxUp: 4, maxDown: 2), "A 点标记未生效（清除按钮未出现）")
        sleep(2)
        abButton.tap()
        usleep(400_000)
        clearAB.tap()
        tapOrFail("universal.moreDone", in: app)
        XCTAssertTrue(waitProbe("ab", equals: "off", status, timeout: 12), "清除 A-B 未生效")

        // 7. Sleep timer 15 min -> cancel. Picking a duration auto-dismisses the sheet, so reopen it
        // to verify the countdown/status row and cancel button are actually shown.
        XCTAssertTrue(openMoreSheetItem("universal.moreSleep", expectingDoneID: "universal.sleepDone", in: app), "定时关闭面板未打开")
        XCTAssertTrue(tapOrFail("universal.sleep15", in: app), "15分钟定时选项不可点")
        usleep(600_000)
        XCTAssertTrue(openMoreSheetItem("universal.moreSleep", expectingDoneID: "universal.sleepDone", in: app), "定时关闭面板未重新打开")
        let sleepCancel = any("universal.sleepCancel", app)
        XCTAssertTrue(sleepCancel.waitForExistence(timeout: 5) && alive(sleepCancel), "设置 15 分钟定时后未显示倒计时状态/取消按钮")
        capture("Universal-SleepTimerActive")
        sleepCancel.tap()
        usleep(600_000)
        XCTAssertFalse(any("universal.sleepCancel", app).waitForExistence(timeout: 2), "取消定时后面板状态未清除")
        closeAllSheetsIfOpen(app)

        // 8. Stats overlay toggle -> screenshot -> turn back off.
        XCTAssertTrue(tapHUD("universal.more", in: app))
        XCTAssertTrue(any("universal.moreDone", app).waitForExistence(timeout: 6))
        let statsToggle = app.switches["universal.statsToggle"].firstMatch
        XCTAssertTrue(statsToggle.waitForExistence(timeout: 4))
        XCTAssertTrue(setSwitch(statsToggle, on: true, in: app), "统计浮层开关点击后未打开")
        any("universal.moreDone", app).tap()
        XCTAssertTrue(waitProbe("stats", equals: "1", status, timeout: 12), "统计浮层开启未生效")
        sleep(1)
        capture("Universal-StatsOverlay")

        XCTAssertTrue(tapHUD("universal.more", in: app))
        XCTAssertTrue(any("universal.moreDone", app).waitForExistence(timeout: 6))
        let statsToggleOff = app.switches["universal.statsToggle"].firstMatch
        XCTAssertTrue(statsToggleOff.waitForExistence(timeout: 4))
        XCTAssertTrue(setSwitch(statsToggleOff, on: false, in: app), "统计浮层开关点击后未关闭")
        _ = tapOrFail("universal.moreDone", in: app)
        XCTAssertTrue(waitProbe("stats", equals: "0", status, timeout: 12), "统计浮层关闭未生效")

        // 9. Media details & engine self-check sheet.
        XCTAssertTrue(openMoreSheetItem("universal.moreDetails", expectingDoneID: "universal.detailsDone", in: app), "媒体详情面板未打开")
        let ffDetail = any("universal.ffmpegDetailText", app)
        XCTAssertTrue(labelContains(ffDetail, "FFMPEG_OK", 15), "详情页 FFmpeg 隔离自检异常: \(ffDetail.label)")
        capture("Universal-MediaDetailsSheet")
        _ = tapOrFail("universal.detailsDone", in: app)

        closeUniversalPlayer(app)
        XCTAssertTrue(app.navigationBars["番剧"].waitForExistence(timeout: 8))
    }

    func testUniversal04GesturesLockPlaylistNextAndResumeMemory() {
        let app = launchApp()
        openUniversalVideo("anime-ep01", folder: "番剧", in: app)
        let status = any("universal.statusProbe", app)
        XCTAssertTrue(labelContains(status, "phase=playing", 40), status.label)
        XCTAssertTrue(tapHUD("universal.repeatQuick", in: app))
        XCTAssertTrue(waitProbe("repeat", equals: "single", status, timeout: 12))
        // Make playlist show 2 episodes count from 番剧 folder (anime-ep01 and anime-ep02 in same folder).
        XCTAssertTrue(waitProbe("count", equals: "2", status, timeout: 12), "同文件夹播放列表应含 2 集: \(status.label)")

        // 1. Pause immediately via HUD button so playback is frozen for the lock-screen steps.
        XCTAssertTrue(pausePlayback(status, in: app, timeout: 15), "点击暂停按钮未暂停: \(status.label)")

        // 2. Lock screen -> controls hidden -> unlock overlay works (while paused).
        XCTAssertTrue(tapHUD("universal.lock", in: app))
        XCTAssertTrue(waitProbe("lock", equals: "1", status, timeout: 12), "锁屏未生效: \(status.label)")
        sleep(1)
        capture("Universal-Locked")
        let unlock = any("universal.unlock", app)
        XCTAssertTrue(unlock.waitForExistence(timeout: 5) && alive(unlock), "解锁按钮不可见")
        unlock.tap()
        XCTAssertTrue(waitProbe("lock", equals: "0", status, timeout: 12), "解锁未生效")
        _ = ensureHUD(app)

        // 3. Play button resumes from the paused position.
        XCTAssertTrue(resumePlayback(status, in: app, timeout: 15), "点击播放按钮未继续播放: \(status.label)")

        // 4. Long-press temporary boost then release restores rate to 1.00 (must not get stuck at 2x).
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.42)).press(forDuration: 1.3)
        XCTAssertTrue(waitProbe("rate", equals: "1.00", status, timeout: 12), "长按松手后倍速未恢复 1.00: \(status.label)")

        // 5. Horizontal drag seek forward on screen.
        let tBeforePan = parseT(status)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.2, dy: 0.42))
            .press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.42)))
        usleep(800_000)
        _ = labelContains(status, "phase=", 2)
        if probeValue("index", in: status.label) == "0" {
            XCTAssertTrue(parseT(status) > 0, "滑动快进后时间状态异常: \(status.label)")
            print("Pan seek: before=\(tBeforePan) after=\(parseT(status))")
        }

        // 6. Freeze again before opening sheets so slow queries cannot finish ep01 mid-navigation.
        XCTAssertTrue(pausePlayback(status, in: app, timeout: 12), "暂停播放失败: \(status.label)")

        // 7. Playlist sheet: switch directly to episode 2 (anime-ep02) -> index becomes 1 and external SRT auto-loads.
        XCTAssertTrue(tapHUD("universal.more", in: app))
        XCTAssertTrue(any("universal.moreDone", app).waitForExistence(timeout: 6))
        let morePlaylist = any("universal.morePlaylist", app)
        for _ in 0..<4 where !alive(morePlaylist) {
            app.swipeUp(velocity: .slow); usleep(300_000)
        }
        XCTAssertTrue(alive(morePlaylist), "更多面板内找不到播放列表入口")
        morePlaylist.tap()
        XCTAssertTrue(any("universal.playlistDone", app).waitForExistence(timeout: 9), "剧集列表面板未打开")
        XCTAssertTrue(any("universal.playlistItem.0", app).exists && any("universal.playlistItem.1", app).exists, "播放列表未包含 2 集")
        capture("Universal-PlaylistSheet")
        _ = tapOrFail("universal.playlistItem.1", in: app) // closes sheet automatically
        XCTAssertTrue(waitProbe("index", equals: "1", status, timeout: 25), "选集切换到第 2 集未生效: \(status.label)")
        XCTAssertTrue(labelContains(status, "phase=playing", 35), "第 2 集未自动播放: \(status.label)")
        // Freeze episode 2 around 30% (~6s) so the 20s clip stays put while subtitle probes run.
        freezeAtFraction(0.30, status: status, in: app)
        // anime-ep02 has external sidecar anime-ep02.zh-CN.srt (index 0 -> id 100000) with text EP2_EXT_SRT_MARKER_第二集外挂字幕
        XCTAssertTrue(waitProbe("sub", equals: "100000", status, timeout: 20), "第 2 集外挂 SRT 未自动加载: \(status.label)")
        XCTAssertTrue(labelContains(any("universal.cueProbe", app), "EP2_EXT_SRT_MARKER_第二集外挂字幕", 20), "第 2 集外挂 SRT 文本未渲染: \(any("universal.cueProbe", app).label)")
        _ = ensureHUD(app)
        capture("Universal-Episode2-ExternalSRT")

        // 8. Resume briefly so progress is saved, then close.
        XCTAssertTrue(resumePlayback(status, in: app, timeout: 12), "第 2 集恢复播放失败: \(status.label)")
        usleep(2_500_000)
        closeUniversalPlayer(app)
        XCTAssertTrue(app.navigationBars["番剧"].waitForExistence(timeout: 8))
        sleep(1)

        // 9. Reopen 特别篇03 in deep folder (fresh item, no saved progress) — verify deep playback works cleanly after engine teardown.
        ensureDownloadsRoot(app)
        any("folder.番剧", app).tap()
        XCTAssertTrue(app.navigationBars["番剧"].waitForExistence(timeout: 5))
        any("folder.第二季", app).tap()
        XCTAssertTrue(app.navigationBars["第二季"].waitForExistence(timeout: 5))
        app.staticTexts["特别篇03"].tap()
        XCTAssertTrue(status.waitForExistence(timeout: 12))
        XCTAssertTrue(labelContains(status, "phase=playing", 40), "深层目录 MKV 二次播放失败（可能引擎释放异常）: \(status.label)")
        closeUniversalPlayer(app)
        XCTAssertTrue(app.navigationBars["第二季"].waitForExistence(timeout: 8))
    }

    func testUniversal05MP4DualEngineHandoffBothWays() {
        let app = launchApp()
        ensureDownloadsRoot(app)

        let archiveFolder = any("folder.Archive", app)
        XCTAssertTrue(archiveFolder.waitForExistence(timeout: 5))
        archiveFolder.tap()
        XCTAssertTrue(app.navigationBars["Archive"].waitForExistence(timeout: 5))
        let interviewA = app.staticTexts["Interview A"].firstMatch
        XCTAssertTrue(scrollToHittable(interviewA, in: app), "Archive 内找不到 Interview A.mp4")
        interviewA.tap()

        // Default MP4 playback must still use Interpolation player (补帧).
        let moreBtn = revealInterpolationButton("更多", in: app, timeout: 25)
        XCTAssertTrue(moreBtn.waitForExistence(timeout: 5), "MP4 默认未走补帧播放器（缺少「更多」按钮）")
        XCTAssertFalse(any("universal.statusProbe", app).exists, "MP4 默认不应打开全能播放器")
        XCTAssertTrue(app.buttons["关闭"].firstMatch.exists, "补帧播放器缺少「关闭」按钮")
        capture("MP4-Default-InterpolationPlayer")

        // Switch Interpolation -> Universal via 更多 menu.
        let moreAgain = revealInterpolationButton("更多", in: app, timeout: 8)
        XCTAssertTrue(alive(moreAgain), "补帧播放器「更多」按钮不可点击")
        moreAgain.tap()
        XCTAssertTrue(any("interp.sheetDone", app).waitForExistence(timeout: 8), "补帧播放器更多面板未打开")
        let switchUniversal = app.buttons["interp.switchUniversal"].firstMatch
        XCTAssertTrue(scrollToHittable(switchUniversal, in: app, maxUp: 8, maxDown: 2), "补帧播放器更多面板缺少切到全能播放器选项")
        switchUniversal.tap()
        let status = any("universal.statusProbe", app)
        XCTAssertTrue(status.waitForExistence(timeout: 12), "切换后未打开全能播放器")
        XCTAssertTrue(labelContains(status, "phase=playing", 40), "MP4 在全能播放器中未播放: \(status.label)")
        _ = ensureHUD(app)
        capture("MP4-Switched-To-Universal")

        // Switch Universal -> Interpolation via More sheet button (MP4 is AVPlayer-native so button must appear).
        XCTAssertTrue(tapHUD("universal.more", in: app))
        XCTAssertTrue(any("universal.moreDone", app).waitForExistence(timeout: 6))
        capture("Universal-MoreSheet-MP4")
        let toInterp = any("universal.switchInterpolation", app)
        XCTAssertTrue(scrollToHittable(toInterp, in: app, maxUp: 8, maxDown: 2), "全能播放器更多面板缺少「切换到补帧播放器」入口（MP4 应支持）")
        toInterp.tap()

        // Interpolation player reappears, and continues from near previous position.
        let backDeadline = Date().addingTimeInterval(15)
        while any("universal.statusProbe", app).exists && Date() < backDeadline { usleep(200_000) }
        XCTAssertFalse(any("universal.statusProbe", app).exists, "切回补帧后全能界面未关闭")
        let closeBtn = revealInterpolationButton("关闭", in: app, timeout: 20)
        XCTAssertTrue(closeBtn.waitForExistence(timeout: 5), "切回补帧播放器后未出现补帧界面")
        capture("MP4-Handed-Back-To-Interpolation")

        // Close Interpolation cleanly back to Archive navigation bar.
        let closeAgain = revealInterpolationButton("关闭", in: app, timeout: 8)
        XCTAssertTrue(alive(closeAgain), "切回补帧播放器后「关闭」按钮不可点击")
        closeAgain.tap()
        XCTAssertTrue(app.navigationBars["Archive"].waitForExistence(timeout: 8), "关闭播放器后未返回 Archive 目录")
    }

    func testUniversal05BInterpolationSubtitlesAndTools() {
        let app = launchApp()
        ensureDownloadsRoot(app)

        let archiveFolder = any("folder.Archive", app)
        XCTAssertTrue(archiveFolder.waitForExistence(timeout: 5))
        archiveFolder.tap()
        XCTAssertTrue(app.navigationBars["Archive"].waitForExistence(timeout: 5))
        let interviewA = app.staticTexts["Interview A"].firstMatch
        XCTAssertTrue(scrollToHittable(interviewA, in: app), "Archive 内找不到 Interview A.mp4")
        interviewA.tap()

        let moreBtn = revealInterpolationButton("更多", in: app, timeout: 25)
        XCTAssertTrue(moreBtn.waitForExistence(timeout: 5), "MP4 默认未走补帧播放器")

        // Subtitle sheet: auto-matched sidecar SRT appears and can be selected/adjusted.
        let subtitleBtn = revealInterpolationButton("字幕", in: app, timeout: 8)
        XCTAssertTrue(alive(subtitleBtn), "补帧播放器缺少字幕按钮")
        subtitleBtn.tap()
        XCTAssertTrue(any("interp.sheetDone", app).waitForExistence(timeout: 8), "字幕面板未打开")
        let extOption = app.buttons["interp.subtitleOption.ext-0"].firstMatch
        XCTAssertTrue(extOption.waitForExistence(timeout: 8), "补帧播放器未自动匹配同目录外挂字幕")
        extOption.tap()
        let plus = app.buttons["interp.subtitleDelayPlus"].firstMatch
        if alive(plus) {
            scrollToHittable(plus, in: app, maxUp: 4, maxDown: 2)
            plus.tap()
        }
        capture("Interpolation-SubtitleSheet")
        any("interp.sheetDone", app).tap()
        XCTAssertFalse(any("interp.sheetDone", app).waitForExistence(timeout: 2), "字幕面板未关闭")

        // More panel: aspect / A-B / sleep / bookmarks / screenshot / status exist and A-B works.
        let moreAgain = revealInterpolationButton("更多", in: app, timeout: 8)
        XCTAssertTrue(alive(moreAgain))
        moreAgain.tap()
        XCTAssertTrue(any("interp.sheetDone", app).waitForExistence(timeout: 8), "更多面板未打开")
        let ab = app.buttons["interp.abButton"].firstMatch
        XCTAssertTrue(scrollToHittable(ab, in: app, maxUp: 8, maxDown: 2), "补帧更多面板缺少 A-B 循环")
        ab.tap()
        let abClear = app.buttons["interp.abClear"].firstMatch
        XCTAssertTrue(scrollToHittable(abClear, in: app, maxUp: 4, maxDown: 2), "标记 A 点后未出现清除 A-B 按钮")
        capture("Interpolation-MoreSheet")
        any("interp.sheetDone", app).tap()

        // Switch to universal keeps the selected external subtitle reference.
        let moreThird = revealInterpolationButton("更多", in: app, timeout: 8)
        moreThird.tap()
        let switchUniversal = app.buttons["interp.switchUniversal"].firstMatch
        XCTAssertTrue(scrollToHittable(switchUniversal, in: app, maxUp: 10, maxDown: 2))
        switchUniversal.tap()
        XCTAssertTrue(any("universal.statusProbe", app).waitForExistence(timeout: 12), "补帧切全能失败")
        closeUniversalPlayer(app)
    }

    func testUniversal06PlayerSettingsSectionUI() {
        let app = launchApp()
        let settingsBtn = app.buttons["app.settings"].firstMatch
        XCTAssertTrue(settingsBtn.waitForExistence(timeout: 6))
        settingsBtn.tap()

        let picker = any("settings.defaultEngine", app)
        XCTAssertTrue(scrollToHittable(picker, in: app, maxUp: 24, maxDown: 8), "设置页缺少本地播放器「默认引擎」选项")
        let toggle = any("settings.autoLoadSubtitles", app)
        // SwiftUI Form rows are created lazily; keep scrolling until the switch itself is on screen.
        XCTAssertTrue(scrollToHittable(toggle, in: app, maxUp: 8, maxDown: 2), "设置页缺少自动加载外挂字幕开关")
        sleep(1)
        capture("Settings-LocalPlayer-Section")
        toggle.tap()
        usleep(300_000)
        toggle.tap()
        usleep(300_000)

        XCTAssertTrue(app.buttons["settings.done"].firstMatch.waitForExistence(timeout: 5))
        app.buttons["settings.done"].firstMatch.tap()
        XCTAssertTrue(app.navigationBars["下载"].waitForExistence(timeout: 6))
    }
}
