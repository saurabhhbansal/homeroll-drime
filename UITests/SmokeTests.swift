import XCTest
import UIKit

/// Walks through the app like a person on a simulator with sample photos and saves screenshots to /tmp/hr-shots
/// (printed by the smoke-test workflow). No Drime account involved.
final class SmokeTests: XCTestCase {
    private let dir = "/tmp/hr-shots"
    /// Written by the app's analysis (DEBUG simulator builds): progress of the on-device analysis and People.
    private let statusFile = "/tmp/hr-analysis.json"
    private var summary: [String] = []

    private func shot(_ name: String) {
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try? XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: "\(dir)/\(name).png"))
    }

    /// Both colored end bands must remain visible. They should move away from the
    /// controls when fitted, reach the edges in full screen, and come back on tap.
    private func checkBands(_ name: String, full: Bool = false, video: Bool = false) throws {
        let img = try XCTUnwrap(UIImage(contentsOfFile: "\(dir)/\(name).png")?.cgImage)
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 100, height: 200, bitsPerComponent: 8, bytesPerRow: 400,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: 100, height: 200))
        let pixels = try XCTUnwrap(ctx.data).assumingMemoryBound(to: UInt8.self)
        let bands = (0..<200).filter { y in
            let i = 4 * (100 * y + 40)
            let r = pixels[i], g = pixels[i+1], b = pixels[i+2]
            return (r < 85 && g > 145 && b > 150) || (video && r > 180 && g > 85 && b < 110)
        }
        let lo = try XCTUnwrap(bands.first), hi = try XCTUnwrap(bands.last)
        note("\(name) visible end bands at \(lo)–\(hi) of 200")
        XCTAssertTrue(lo < 60 && hi > 140)
        XCTAssertTrue(full ? lo < 8 && hi > 191 : lo > 14 && hi < 185, "Unexpected media bounds in \(name)")
    }

    /// The photo itself is in the middle of the screen, not only the controls around an empty, dark area.
    private func checkPicture(_ name: String) throws {
        let img = try XCTUnwrap(UIImage(contentsOfFile: "\(dir)/\(name).png")?.cgImage)
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 100, height: 200, bitsPerComponent: 8, bytesPerRow: 400,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: 100, height: 200))
        let pixels = try XCTUnwrap(ctx.data).assumingMemoryBound(to: UInt8.self)
        var seen = 0
        for y in 60..<100 { for x in 20..<80 where max(pixels[4 * (100 * y + x)], pixels[4 * (100 * y + x) + 1]) > 110 { seen += 1 } }
        note("\(name): photo on \(seen * 100 / 2400) % of the middle")
        XCTAssertTrue(seen > 1200, "The photo is missing in \(name)")
    }

    /// One line for the workflow log (written to /tmp/hr-shots/summary.txt, printed with the screenshots).
    /// How different the brightness of a picture's points is (0: one grey area)
    private func spread(_ picture: UIImage) -> Double {
        guard let img = picture.cgImage, let ctx = CGContext(data: nil, width: 32, height: 32, bitsPerComponent: 8, bytesPerRow: 32,
                                                             space: CGColorSpaceCreateDeviceGray(), bitmapInfo: 0) else { return 0 }
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: 32, height: 32))
        guard let p = ctx.data?.bindMemory(to: UInt8.self, capacity: 1024) else { return 0 }
        // the upper half: without the name
        let v = (0..<512).map { Double(p[$0]) }, mean = v.reduce(0, +) / 512
        return (v.map { ($0 - mean) * ($0 - mean) }.reduce(0, +) / 512).squareRoot()
    }

    /// The screen in 12 × 26 greys: enough to tell the Home Screen from the app
    private func glance() -> [UInt8] {
        var grey = [UInt8](repeating: 0, count: 12 * 26)
        guard let image = XCUIScreen.main.screenshot().image.cgImage else { return grey }
        grey.withUnsafeMutableBytes { p in
            let c = CGContext(data: p.baseAddress, width: 12, height: 26, bitsPerComponent: 8, bytesPerRow: 12,
                              space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
            c?.interpolationQuality = .medium
            c?.draw(image, in: CGRect(x: 0, y: 0, width: 12, height: 26))
        }
        return grey
    }

    /// The first photos load every model of the analysis at once (up to 90 s on the simulator, which has only the CPU). The Mac
    /// is then so busy that iOS gives no screenshot within its 40 s, which ends the test wherever it is. It takes pictures only after
    /// that: the first face cut out by the app says that the models are there. Without one (no face sample) it goes on as before.
    private func waitForModels(timeout: TimeInterval) {
        let start = Date(), face = "\(dir)/face-crop-1.png"
        while !FileManager.default.fileExists(atPath: face), Date().timeIntervalSince(start) < timeout { usleep(500_000) }
        note("models of the analysis \(FileManager.default.fileExists(atPath: face) ? "loaded" : "NOT loaded") after \(Int(Date().timeIntervalSince(start))) s")
    }

    private func note(_ line: String) {
        summary.append(line)
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try? summary.joined(separator: "\n").write(toFile: "\(dir)/summary.txt", atomically: true, encoding: .utf8)
    }

    private func tapFirst(_ q: [XCUIElement], timeout: TimeInterval = 5) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if let e = q.first(where: { $0.exists && $0.isHittable }) { e.tap(); return true }
            usleep(250_000)
        }
        return false
    }

    /// Popover actions can exist without reporting hittable; tap their centre.
    private func tapChoice(_ q: [XCUIElement], timeout: TimeInterval = 5) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if let e = q.first(where: { $0.exists }) {
                e.firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap(); return true
            }
            usleep(250_000)
        }
        return false
    }

    /// Elements whose label contains one of the words (English UI, German as a fallback).
    private func labelled(_ query: XCUIElementQuery, _ words: [String]) -> [XCUIElement] {
        words.map { query.matching(NSPredicate(format: "label CONTAINS[c] %@", $0)).firstMatch }
    }

    private func status() -> [String: Any]? {
        guard let d = FileManager.default.contents(atPath: statusFile) else { return nil }
        return try? JSONSerialization.jsonObject(with: d) as? [String: Any]
    }

    /// Waits until the on-device analysis has nothing left to do (models load in ~30 s on the CPU-only simulator,
    /// then a few seconds per photo) – polling the app's progress instead of sleeping a fixed time.
    @discardableResult
    private func waitForAnalysis(timeout: TimeInterval) -> [String: Any]? {
        let start = Date()
        var last: [String: Any]?
        var idleSince: Date?
        while Date().timeIntervalSince(start) < timeout {
            if let s = status() {
                last = s
                let running = s["running"] as? Bool ?? true
                let due = s["due"] as? Int ?? 1
                let total = s["total"] as? Int ?? 0
                // done: nothing due and no run going on – seen twice 4 s apart (a new run may just be starting)
                if total > 0, due == 0, !running {
                    if let t = idleSince, Date().timeIntervalSince(t) >= 4 { break }
                    if idleSince == nil { idleSince = Date() }
                } else {
                    idleSince = nil
                }
            }
            sleep(2)
        }
        note("analysis after \(Int(Date().timeIntervalSince(start))) s: \(last.map { "\($0)" } ?? "no status file")")
        return last
    }

    func testWalkthrough() throws {
        try? FileManager.default.removeItem(atPath: statusFile)
        try? FileManager.default.removeItem(atPath: "\(dir)/face-crop-1.png")
        let app = XCUIApplication()
        app.launchEnvironment["HR_TEST_AI"] = "sample"      // the answer of the AI service comes from the app itself
        app.launch()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        func applyAuto() {
            let auto = app.buttons["Auto"]
            XCTAssertTrue(tapFirst([auto]))      // the first button and in the middle from the start, like in Photos
            sleep(1)
        }
        func saveEdit() {
            let done = app.buttons["editor.done"]
            XCTAssertTrue(done.isEnabled)
            done.tap()
            _ = tapFirst(["Modify", "Allow", "Ändern"].map { springboard.buttons[$0] }, timeout: 4)
            // the first photos are analysed meanwhile, which alone can take minutes on a slow test machine
            let start = Date()
            XCTAssertTrue(app.buttons["viewer.edit"].waitForExistence(timeout: 60), "Saving should return to the viewer")
            note("edit saved after \(Int(Date().timeIntervalSince(start))) s")
        }

        // On a cold boot SpringBoard may take over 15 s to populate the
        // permission sheet. Tapping the app meanwhile can dismiss it as denied.
        let access = ["Allow Full Access", "Allow Access to All Photos", "Allow"].map { springboard.buttons[$0] }
        #if targetEnvironment(simulator)
        let granted = tapFirst(access, timeout: 60)
        note("Photos permission prompt handled: \(granted)")
        #endif
        sleep(2)
        shot("1-setup")
        _ = tapFirst([app.buttons["Not now"], app.buttons["Not Now"]], timeout: 10)
        sleep(5)
        if app.staticTexts["No Photos Yet"].exists {
            guard app.staticTexts["No Photos Yet"].waitForNonExistence(timeout: 20) else {
                shot("2-missing-fixtures")
                XCTFail("The seeded library must be visible before beginning the walkthrough")
                return
            }
        }
        waitForModels(timeout: 150)
        shot("2-library")
        // Every visible tile gets its picture, also after the app sat in the background.
        let waitingTile = app.images["tile.loading"].firstMatch
        XCTAssertTrue(app.images["tile.sharp"].firstMatch.waitForExistence(timeout: 20), "The grid must show pictures")
        XCTAssertTrue(waitingTile.waitForNonExistence(timeout: 20), "A visible tile has no picture")
        XCUIDevice.shared.press(.home)
        sleep(3)
        let home = glance()
        // the workflow watches how long this takes and records what the app does if it is stuck
        FileManager.default.createFile(atPath: "\(dir)/returning", contents: nil)
        let left = Date()
        app.activate()
        try? FileManager.default.removeItem(atPath: "\(dir)/returning")
        note(String(format: "back from the Home Screen after %.1f s", Date().timeIntervalSince(left)))
        // On a slow Mac the app says it is there while the Home Screen still covers it: a tap would go nowhere.
        for _ in 0..<60 where zip(home, glance()).map({ abs(Int($0) - Int($1)) }).reduce(0, +) < home.count * 12 { usleep(500_000) }
        note(String(format: "and seen after %.1f s", Date().timeIntervalSince(left)))
        XCTAssertTrue(app.images["tile.sharp"].firstMatch.waitForExistence(timeout: 10))
        XCTAssertTrue(waitingTile.waitForNonExistence(timeout: 10), "A visible tile has no picture after returning")
        shot("2c-returned")
        let select = app.buttons["library.select"]
        XCTAssertTrue(tapFirst([select]))
        let cancel = app.buttons["library.cancel"]
        XCTAssertTrue(cancel.waitForExistence(timeout: 5))
        shot("2a-select")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.32)).tap()
        XCTAssertTrue(app.buttons["library.selectionCount"].waitForExistence(timeout: 5))
        shot("2a-selected")
        if tapFirst([app.buttons["More"]], timeout: 3) {
            sleep(1); shot("2a-selected-menu")
            XCTAssertTrue(app.buttons["Adjust Info"].exists, "The menu of a selection")
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.97)).tap(); sleep(1)
        }
        // only what is chosen, on a sheet; the check goes back
        app.buttons["library.selectionCount"].tap()
        XCTAssertTrue(app.buttons["selected.done"].waitForExistence(timeout: 5))
        sleep(1); shot("2a-show-selected")
        app.buttons["selected.done"].tap(); sleep(1)
        XCTAssertTrue(tapFirst([cancel]))
        XCTAssertTrue(select.waitForExistence(timeout: 5))
        shot("2b-cancel")
        do {
            // grid tiles are accessibility images, not cells: tap the middle tile of the second row
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.32)).tap()
            usleep(120_000)
            shot("3-opening")
            sleep(3)
            shot("4-viewer")
            // Info like Photos: swiping up raises it inline below the photo; ⓘ closes it again
            app.swipeUp()
            sleep(2)
            shot("4a-info")
            _ = tapFirst([app.buttons["Info"]], timeout: 3)
            sleep(1)
            let away = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.95))
            if tapFirst([app.buttons["viewer.more"]], timeout: 5) {
                XCTAssertTrue(app.buttons["Adjust Info"].waitForExistence(timeout: 4) && app.buttons["Start Slideshow"].exists, "Photos' rows stand in the menu itself")
                shot("4b-menu"); away.tap(); sleep(1)
            }
            let edit = app.buttons["viewer.edit"]
            XCTAssertTrue(edit.waitForExistence(timeout: 8), "Viewer must offer Edit")
            if edit.exists {
                edit.tap()
                XCTAssertTrue(app.images["editor.ready"].waitForExistence(timeout: 15), "Local photo must render in Edit")
                sleep(1)
                shot("5-editor")
                func menu() { XCTAssertTrue(tapFirst([app.buttons["editor.more"]])); sleep(1) }
                func look(_ name: String) {
                    menu()
                    XCTAssertTrue(tapFirst([app.buttons["Appearance"]], timeout: 4)); sleep(1)
                    XCTAssertTrue(tapFirst([app.buttons[name]], timeout: 4)); sleep(1)
                }
                menu(); shot("5-editor-menu"); away.tap(); sleep(1)
                look("Light"); shot("5-editor-light"); look("Dark"); shot("5-editor-dark")
                applyAuto()
                shot("5a-auto")
                XCTAssertTrue(app.buttons["editor.undo"].isEnabled, "One finished change is one undo step")
                // the row of round buttons is a dial: a tap brings one to the middle
                XCTAssertTrue(tapFirst([app.buttons["Exposure"]])); sleep(1)
                shot("5a-exposure")
                app.buttons["editor.mode.filter"].tap()
                sleep(1)
                shot("5b-filters-original")
                XCTAssertTrue(tapFirst([app.buttons["Vivid"]])); sleep(1)
                XCTAssertTrue(app.buttons["Vivid"].isSelected, "The filter in the middle is the chosen one")
                XCTAssertEqual(app.buttons["Vivid"].frame.midX, app.frame.midX, accuracy: 8, "The chosen filter comes to the middle")
                let wheel = app.buttons["Vivid"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                wheel.press(forDuration: 0.05, thenDragTo: wheel.withOffset(CGVector(dx: -110, dy: 0)), withVelocity: .slow, thenHoldForDuration: 0.1)
                sleep(1)
                XCTAssertFalse(app.buttons["Vivid"].isSelected, "A swipe chooses another filter")
                shot("5b-filters")
                try checkPicture("5b-filters")
                app.buttons["editor.mode.crop"].tap()
                XCTAssertTrue(app.images["editor.crop"].waitForExistence(timeout: 5), "Crop must show the whole photo in its frame")
                shot("5b-crop-start")
                XCTAssertTrue(tapFirst([app.buttons["editor.aspect"]])); sleep(1)
                XCTAssertTrue(tapFirst([app.buttons["editor.aspect.square"]])); sleep(1)
                shot("5b-crop-aspect")
                XCTAssertTrue(app.buttons["editor.aspect.square"].isSelected)
                app.buttons["editor.aspect"].tap(); sleep(1)
                app.buttons["editor.rotate"].tap()
                XCTAssertTrue(app.buttons["editor.reset"].waitForExistence(timeout: 3), "A turned photo can be reset")
                sleep(1)
                shot("5b-crop")
                try checkPicture("5b-crop")
                app.buttons["editor.reset"].tap()
                app.buttons["editor.mode.adjust"].tap()
                let photo = app.images["editor.ready"]
                XCTAssertTrue(photo.waitForExistence(timeout: 5), "Back from Crop the edited photo is shown")
                // Clean Up: mark, undo the mark, mark again, remove
                app.buttons["editor.mode.tools"].tap(); sleep(1)
                shot("5d-tools")
                let shape = photo.frame.width / max(1, photo.frame.height)
                app.buttons["editor.tool.clean"].tap(); sleep(1)
                shot("5d-clean")
                XCTAssertTrue(app.staticTexts.matching(NSPredicate(format: "label BEGINSWITH 'Tap what is highlighted'")).firstMatch.exists, "something in the way is suggested")
                let go = app.buttons["editor.clean.go"]
                XCTAssertFalse(go.exists, "Nothing to remove yet")
                func at(_ x: Double, _ y: Double) -> XCUICoordinate { photo.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y)) }
                at(0.3, 0.4).press(forDuration: 0.05, thenDragTo: at(0.6, 0.45), withVelocity: .slow, thenHoldForDuration: 0.1)
                sleep(1)
                XCTAssertEqual(photo.value as? String, "1 marked", "One finger marks")
                app.buttons["Undo"].firstMatch.tap(); sleep(1)
                XCTAssertFalse(go.exists, "Undo takes the mark back")
                at(0.3, 0.4).press(forDuration: 0.05, thenDragTo: at(0.6, 0.45), withVelocity: .slow, thenHoldForDuration: 0.1)
                at(0.5, 0.7).tap()
                sleep(3)
                shot("5d-marked")
                XCTAssertEqual(photo.value as? String, "2 marked", "A tap marks too")
                go.tap(); usleep(700_000)
                shot("5d-cleaning")
                let keep = app.buttons["editor.tool.done"]
                // the checkmark is there all the time, grey while it works
                let ends = Date().addingTimeInterval(40)
                while !(keep.exists && keep.isEnabled), Date() < ends { usleep(300_000) }
                XCTAssertTrue(keep.exists && keep.isEnabled, "The answer arrives")
                sleep(1)
                shot("5d-cleaned")
                XCTAssertFalse(app.alerts.firstMatch.exists, "Clean Up must not fail")
                XCTAssertFalse(go.exists, "The marks are used up")
                // the same on the iPhone itself, without a key: the menu, then a tap on the suggestion
                XCTAssertTrue(tapFirst([app.buttons["editor.clean.way"]]))
                XCTAssertTrue(app.buttons["On Device"].waitForExistence(timeout: 4) && app.buttons["High Quality"].exists, "three ways to choose from")
                sleep(1); shot("5d-ways")
                app.buttons["On Device"].tap(); sleep(1)
                XCTAssertFalse(app.buttons["editor.clean.describe"].exists, "the model on the iPhone only removes")
                at(0.82, 0.3).tap(); sleep(1)
                XCTAssertEqual(photo.value as? String, "1 marked", "A tap takes the suggestion")
                shot("5d-suggestion")
                go.tap(); usleep(300_000)
                shot("5d-cleaning-here")
                let over = Date().addingTimeInterval(90)
                while !(keep.exists && keep.isEnabled), Date() < over { usleep(300_000) }
                sleep(1); shot("5d-cleaned-here")
                XCTAssertFalse(app.alerts.firstMatch.exists, "Clean Up on the iPhone must not fail")
                XCTAssertTrue(keep.exists && keep.isEnabled && !go.exists, "removed on the iPhone")
                keep.tap(); sleep(1)
                // Extend: the right edge is pulled outwards, the new part is filled
                app.buttons["editor.tool.extend"].tap()
                let wide = app.images["editor.extend"]
                XCTAssertTrue(wide.waitForExistence(timeout: 10), "Extend shows the photo in its frame")
                sleep(1)
                let room = wide.frame, half = min(room.width - 104, (room.height - 124) * shape) / 2
                let edge = app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: room.midX + half, dy: room.midY))
                edge.press(forDuration: 0.1, thenDragTo: edge.withOffset(CGVector(dx: 45, dy: 0)), withVelocity: .slow, thenHoldForDuration: 0.3)
                sleep(2)
                shot("5e-extend")
                XCTAssertTrue(go.waitForExistence(timeout: 5), "A larger frame can be filled")
                go.tap()
                XCTAssertTrue(app.buttons["editor.tool.extend"].waitForExistence(timeout: 40), "The photo is larger now")
                XCTAssertTrue(photo.waitForExistence(timeout: 20), "The finished picture takes the place of the frame")
                sleep(1)
                shot("5e-extended")
                XCTAssertFalse(app.alerts.firstMatch.exists, "Extend must not fail")
                XCTAssertGreaterThan(photo.frame.width / max(1, photo.frame.height), shape * 1.05, "The photo has grown to the right")
                app.buttons["editor.tool.reframe"].tap()
                let tilt = app.images["editor.reframe"]
                XCTAssertTrue(tilt.waitForExistence(timeout: 10))
                sleep(1)
                tilt.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(forDuration: 0.1, thenDragTo: tilt.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.6)), withVelocity: .slow, thenHoldForDuration: 0.2)
                sleep(1)
                shot("5e-reframe")
                XCTAssertTrue(go.exists, "The new perspective can be applied")
                app.buttons["editor.tool.close"].tap(); sleep(1)
                app.buttons["editor.markup"].tap()
                XCTAssertTrue(app.buttons["markup.done"].waitForExistence(timeout: 8))
                sleep(2)
                shot("5f-markup")
                app.buttons["markup.done"].tap()
                XCTAssertTrue(app.buttons["markup.done"].waitForNonExistence(timeout: 5))
                sleep(1)
                saveEdit()
                shot("5c-saved")
                edit.tap()
                XCTAssertTrue(photo.waitForExistence(timeout: 15), "An item with an AI edit opens again")
                sleep(1)
                shot("5d-again")
                XCTAssertFalse(app.buttons["editor.done"].isEnabled, "Nothing changed yet")
                app.buttons["editor.cancel"].tap()
                XCTAssertTrue(edit.waitForExistence(timeout: 10))
                sleep(1)
            }
            app.swipeDown(velocity: .fast)
            usleep(150_000)
            shot("6-closing")
            sleep(2)
            shot("7-back")
        }
        // A scroll toward older photos should reveal the scale controls. A short reverse drag
        // should leave them in place until we actually reach the newest end.
        let tabs = app.buttons
        // The resting bar is the system tab bar (Library and Collections alike): find its buttons by id or title.
        // (an identifier on a SwiftUI Tab lands on its content, not on the bar button, so go by the title)
        func tab(_ id: String, _ title: String) -> XCUIElement {
            let bar = app.tabBars.buttons[title]
            if bar.exists { return bar }
            return tabs.matching(NSPredicate(format: "label == %@ AND NOT (identifier IN {'library.search', 'library.newest'})", title)).firstMatch
        }
        let collectionTab = tab("tabs.collections", "Collections")
        let scale = app.tabBars["library.scale"]
        let years = scale.buttons.element(boundBy: 0)
        XCTAssertTrue(collectionTab.waitForExistence(timeout: 5))
        let nativeSearch = tab("tabs.search", "Search")
        let searchCenter = nativeSearch.frame.midX
        let rowCenter = nativeSearch.frame.midY
        let searchButton = tabs["library.search"]
        let compactLibrary = app.buttons["library.newest"]
        XCTAssertFalse(scale.exists)
        XCTAssertFalse(searchButton.exists)
        app.swipeDown()
        XCTAssertTrue(years.waitForExistence(timeout: 6))
        sleep(1)
        shot("7a-scrolled")
        XCTAssertFalse(collectionTab.exists && collectionTab.isHittable, "The picker should replace the browsing tabs")
        XCTAssertTrue(searchButton.isHittable)
        XCTAssertTrue(compactLibrary.isHittable)
        XCTAssertEqual(searchButton.frame.midX, searchCenter, accuracy: 5)
        XCTAssertEqual(searchButton.frame.midY, rowCenter, accuracy: 5)
        XCTAssertEqual(scale.frame.midY, searchButton.frame.midY, accuracy: 3)
        XCTAssertEqual(compactLibrary.frame.midY, scale.frame.midY, accuracy: 3)
        XCTAssertLessThanOrEqual(compactLibrary.frame.maxX, scale.frame.minX)
        XCTAssertLessThanOrEqual(scale.frame.maxX, searchButton.frame.minX)
        XCTAssertFalse(app.buttons["Newest photos"].exists)
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.65))
            .press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.54)), withVelocity: .slow, thenHoldForDuration: 0.3)
        sleep(1)
        shot("7b-reverse")
        XCTAssertTrue(years.exists)
        if years.exists {
            years.tap()
            sleep(2)
            shot("8-years")
            XCTAssertTrue(years.isSelected)
            let months = scale.buttons.element(boundBy: 1)
            years.press(forDuration: 0.4, thenDragTo: months)
            sleep(1)
            XCTAssertTrue(months.isSelected, "Dragging across the segments should change scale")
            shot("8a-months")
            XCTAssertTrue(tapFirst([scale.buttons.element(boundBy: 2)]))
            sleep(1)
            XCTAssertTrue(tapFirst([compactLibrary]))
            XCTAssertTrue(collectionTab.waitForExistence(timeout: 6))
            XCTAssertFalse(scale.exists)
            XCTAssertFalse(compactLibrary.exists)
            shot("8b-newest")
            XCTAssertTrue(tapFirst([tab("tabs.library", "Library")]))
            XCTAssertTrue(collectionTab.exists)
            // "All" tapped while it is selected goes back to the newest photos
            app.swipeDown()
            XCTAssertTrue(years.waitForExistence(timeout: 6))
            sleep(1)
            XCTAssertTrue(tapFirst([scale.buttons.element(boundBy: 2)]))
            XCTAssertTrue(collectionTab.waitForExistence(timeout: 6), "Tapping All again should scroll to the newest photos")
            XCTAssertFalse(scale.exists)
        }

        // On-device analysis of the sample photos (labels, Live Text, faces, picture vectors), then People
        let analysis = waitForAnalysis(timeout: 300)

        // On-device search: the seeded receipt is found by the text in it, and under Receipts
        // Type directly. A second tap on Search or the field would hide a focus regression.
        XCTAssertTrue(tapFirst([tab("tabs.search", "Search")]))
        let field = app.searchFields.firstMatch
        _ = tapFirst([app.buttons["Continue"]], timeout: 2)
        XCTAssertTrue(field.waitForExistence(timeout: 8))
        shot("9a-search-open")
        if field.exists {
            field.typeText("grand total")
            sleep(12)
            shot("9-search-text")
            // The keyboard should still be there. Seen gone once, without a reason in the app: noted, so that it is known if it comes back.
            if field.value(forKey: "hasKeyboardFocus") as? Bool == false {
                print("::warning::NOTE: the search field lost the keyboard while the results came")
                field.tap(); sleep(1)
            }
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 11))
            field.typeText("receipt")
            sleep(8)
            shot("9b-search-receipt")
        }

        // Pin both protected albums so these checks do not depend on scroll position.
        app.terminate()
        app.launchArguments = ["-pinned", "hidden,trash,recentlySaved,favorites"]
        app.launchEnvironment["HR_TEST_AI"] = "key"      // no key yet; the check of a new one is answered by the app itself
        app.launchEnvironment["HR_TEST_ALBUM_AUTH"] = "manual"
        app.launchEnvironment["HR_TEST_TRASH"] = "sample"
        app.launchEnvironment["HR_AGENTS_DEMO"] = "1"
        app.launchEnvironment["HR_TEST_RESTORE"] = "1"   // what Restore Originals shows before the start
        app.launchEnvironment["HR_TEST_FACES"] = "1"     // somebody to review for a person
        app.launch()
        shot("9c-relaunched")   // the newest photos are there from the first frame (LaunchSnapshot)
        _ = tapFirst([app.buttons["Not now"], app.buttons["Not Now"]], timeout: 4)
        let collections = tapFirst([collectionTab], timeout: 8)
        XCTAssertTrue(collections)
        note("collections tab: \(collections ? "opened" : "not found")")
        sleep(3)
        shot("10-collections")
        // The account sheet counts the library: the seeded clip is its only video (Live Photo motion is none)
        if tapFirst([app.buttons["Account"]], timeout: 3) {
            let counts = app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Photos, '")).firstMatch
            XCTAssertTrue(counts.waitForExistence(timeout: 5))
            note("account counts: \(counts.label)")
            XCTAssertTrue(counts.label.hasSuffix(" 1 Video"), counts.label)
            shot("10-account")
            // one place for each subject, and an ⓘ that explains without changing anything
            func back() { _ = tapFirst([app.navigationBars.buttons["BackButton"], app.navigationBars.buttons.element(boundBy: 0)], timeout: 3); sleep(1) }
            let any = app.descendants(matching: .any)
            XCTAssertTrue(tapFirst([any["account.storage"].firstMatch], timeout: 3))
            let optimize = app.switches["optimize.auto"]
            XCTAssertTrue(optimize.waitForExistence(timeout: 5), "Storage must open")
            let was = optimize.value as? String
            shot("10-storage")
            XCTAssertTrue(tapFirst([app.buttons["info.optimize"]], timeout: 3))
            XCTAssertTrue(app.staticTexts["Asks you before anything is removed."].waitForExistence(timeout: 4), "The ⓘ must explain")
            sleep(1); shot("10-info")
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.95)).tap(); sleep(1)
            XCTAssertEqual(optimize.value as? String, was, "The ⓘ must not turn the switch")
            back()
            XCTAssertTrue(tapFirst([any["account.search"].firstMatch], timeout: 3))
            XCTAssertTrue(app.switches["search.enabled"].waitForExistence(timeout: 5)); shot("10-search-people")
            back()
            XCTAssertTrue(tapFirst([any["account.agents"].firstMatch], timeout: 3))
            XCTAssertTrue(any["agents.local"].firstMatch.waitForExistence(timeout: 5), "AI must open")
            shot("10-agents")
            XCTAssertTrue(tapFirst([any["agents.rights"].firstMatch], timeout: 3))
            XCTAssertTrue(app.switches["agents.allowChanges"].waitForExistence(timeout: 5)); shot("10-rights")
            back()
            if tapFirst([any["account.ai"].firstMatch], timeout: 3) {
                sleep(1)
                shot("10-ai")
                let field = app.secureTextFields["ai.key"], remove = app.buttons["ai.remove"]
                XCTAssertTrue(field.exists, "Without a key there is a field for one")
                // saving must leave the page as it was: no empty space where the keyboard stood, the other rows still there
                if field.exists {
                    let row = field.frame.midY
                    field.tap(); field.typeText("test-key-0123456789")
                    XCTAssertTrue(tapFirst([app.buttons["ai.save"]], timeout: 3))
                    XCTAssertTrue(remove.waitForExistence(timeout: 8), "The key must be kept")
                    sleep(1); shot("10-ai-saved")
                    XCTAssertFalse(app.keyboards.firstMatch.exists, "The keyboard must be gone")
                    XCTAssertTrue(remove.isHittable)
                    XCTAssertEqual(remove.frame.midY, row, accuracy: 3, "The rows must stay where they were")
                }
                // a server of one's own: address, model, no key
                if tapFirst([any["ai.service"].firstMatch], timeout: 3), tapFirst([app.buttons["Custom"]], timeout: 3) {
                    let address = app.textFields["ai.address"], model = app.textFields["ai.model.name"]
                    XCTAssertTrue(address.waitForExistence(timeout: 4), "Custom asks for an address")
                    if address.exists {
                        address.tap(); address.typeText("192.168.1.10:8080")
                        model.tap(); model.typeText("test-model")
                        XCTAssertTrue(tapFirst([app.buttons["ai.save"]], timeout: 3))
                        XCTAssertTrue(app.buttons["ai.server.remove"].waitForExistence(timeout: 8), "The server must be kept")
                        sleep(1); shot("10-ai-custom")
                        XCTAssertTrue(app.staticTexts["http://192.168.1.10:8080/v1"].exists, "The address is shown as it is used")
                    }
                } else { XCTFail("Custom must be among the services") }
                _ = tapFirst([app.navigationBars.buttons["BackButton"], app.navigationBars.buttons.element(boundBy: 0)], timeout: 3)
                sleep(1)
            }
            back()   // from AI
            // Restore Originals: the choices, and the notice that has to be accepted
            let restore = any["account.restore"].firstMatch
            for _ in 0..<4 where !(restore.exists && restore.isHittable) { app.swipeUp() }
            XCTAssertTrue(tapFirst([restore], timeout: 3))
            XCTAssertTrue(any["restore.own"].firstMatch.waitForExistence(timeout: 5), "Restore Originals must open"); shot("10-restore")
            let start = app.buttons["restore.start"]
            for _ in 0..<4 where !(start.exists && start.isHittable) { app.swipeUp() }
            XCTAssertTrue(tapFirst([start], timeout: 3))
            XCTAssertTrue(app.alerts["Restore Originals?"].waitForExistence(timeout: 4), "It must ask first"); shot("10-restore-notice")
            XCTAssertTrue(tapFirst([app.alerts.buttons["Cancel"]], timeout: 3))
            back()
            if !tapFirst([app.buttons["Close"]], timeout: 3) { app.swipeDown(velocity: .fast) }
            sleep(1)
        }
        // A pinned tile grows into its page; the tab tapped again brings the page back, with its tile in place
        let saved = app.buttons["pin.recentlySaved"]
        if tapFirst([saved], timeout: 3) {
            XCTAssertTrue(app.staticTexts["collection.count"].waitForExistence(timeout: 8), "A collection shows its count")
            shot("10b-collection")
            if tapFirst([app.buttons["collection.more"]], timeout: 3) {
                sleep(1); shot("10b-collection-menu")
                app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.8)).tap(); sleep(1)
            } else { XCTFail("A collection must have its menu") }
            XCTAssertTrue(tapFirst([collectionTab]))
            XCTAssertTrue(saved.waitForExistence(timeout: 5) && saved.isHittable, "The tab tapped again must return to Collections")
        }
        // pushed pages keep the system's back button: without it there is no swipe back either
        let back = [app.navigationBars.buttons["BackButton"], app.navigationBars.buttons.element(boundBy: 0)]
        // The page behind a section's title: cards as wide as the screen allows, not wider
        if tapFirst([app.buttons["section.memories"]]) {
            let card = app.buttons["memories.card"].firstMatch
            if card.waitForExistence(timeout: 6) {
                sleep(2)
                XCTAssertGreaterThanOrEqual(card.frame.minX, 8, "A memory's card stays on the screen")
                XCTAssertLessThanOrEqual(card.frame.maxX, app.frame.width - 8, "A memory's card stays on the screen")
            } else { note("Memories: no cards on the page") }
            shot("10a-memories")
            XCTAssertTrue(tapFirst(back))
            sleep(1)
        } else { XCTFail("Memories' title opens its page") }
        XCTAssertTrue(app.buttons["section.albums"].exists, "Albums has a page even without an album")
        XCTAssertTrue(app.buttons["section.trips"].waitForExistence(timeout: 10), "Trips shows the seeded day in Rome")
        XCTAssertTrue(app.descendants(matching: .any).matching(NSPredicate(format: "label CONTAINS 'Italy'")).firstMatch.exists, "A trip has its country's name")
        for page in ["albums", "recentDays", "trips"] where tapFirst([app.buttons["section.\(page)"]], timeout: 2) {
            sleep(2); shot("10a-\(page)")
            if page == "albums" {
                XCTAssertTrue(app.segmentedControls.buttons["Shared"].exists, "Personal, Shared, Activity")
                XCTAssertFalse(app.staticTexts["Folders in Drime"].exists, "Drime's folders are not among the albums")
                // every place on the switch works at the first tap, also between two names and at the edge
                let bar = app.segmentedControls.firstMatch, names = ["Personal", "Shared", "Activity"]
                for (x, y) in [(0.36, 0.5), (0.02, 0.5), (0.64, 0.5), (0.69, 0.5), (0.31, 0.5), (0.98, 0.5), (0.5, 0.06), (0.2, 0.94), (0.8, 0.06), (0.35, 0.94), (0.03, 0.2), (0.65, 0.9)] {
                    bar.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y)).tap(); usleep(700_000)
                    XCTAssertTrue(bar.buttons[names[Int(x * 3)]].isSelected, "\(names[Int(x * 3)]) after a tap at \(x), \(y)")
                }
                app.segmentedControls.buttons["Shared"].tap(); sleep(1); shot("10a-albums-shared")
                app.segmentedControls.buttons["Personal"].tap(); sleep(1)
                if tapFirst([app.buttons["albums.more"]], timeout: 3) { sleep(1); shot("10a-albums-menu"); app.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.9)).tap(); sleep(1) }
            }
            XCTAssertTrue(tapFirst(back)); sleep(1)
        }
        for key in ["hidden", "trash"] {
            let pin = app.buttons["pin.\(key)"]
            guard tapFirst([pin]) else { XCTFail("Missing private album \(key)"); continue }
            XCTAssertTrue(back[1].waitForExistence(timeout: 5))
            do {
                // each of them asks for itself: leaving the one before has locked them again
                let unlock = app.buttons["privateAlbum.unlock"]
                XCTAssertTrue(unlock.waitForExistence(timeout: 5), "\(key) must ask")
                XCTAssertFalse(app.descendants(matching: .any)["hidden.status"].exists)
                shot("10a-locked-\(key)")
                XCTAssertTrue(tapFirst([unlock]))
            }
            if key == "trash" {
                let tiles = app.buttons.matching(identifier: "trash.item")
                // The preview's glass button can surface by its label only.
                let recover = app.buttons.matching(NSPredicate(format: "identifier == 'trash.restore' OR label == 'Recover'")).firstMatch
                let confirm = [app.buttons["trash.confirm"].firstMatch, app.buttons["Recover to Drime"].firstMatch]
                guard tiles.firstMatch.waitForExistence(timeout: 12) else {
                    XCTFail("Missing Drime grid"); return
                }
                XCTAssertEqual(tiles.count, 2)
                XCTAssertFalse(recover.exists)
                XCTAssertFalse(app.staticTexts["trash.photos"].exists)
                // iOS 26 can present a button-anchored popover with no Cancel
                // row. Dismiss it the same way a user would, outside its bounds.
                func dismissConfirmation(_ choices: [XCUIElement]) {
                    let visible = choices.first { $0.exists }
                    XCTAssertNotNil(visible, "Confirmation must appear before cancellation")
                    if !tapFirst([app.buttons["Cancel"], app.buttons["Abbrechen"]], timeout: 0.6) {
                        app.coordinate(withNormalizedOffset: CGVector(dx: 0.15, dy: 0.55)).tap()
                    }
                    XCTAssertTrue(visible?.waitForNonExistence(timeout: 4) == true)
                }
                sleep(1)
                shot("10a-trash-grid")
                tiles.firstMatch.tap()
                XCTAssertTrue(recover.waitForExistence(timeout: 8))
                shot("10a-trash-preview")
                XCTAssertTrue(tapFirst([recover]))
                sleep(1)
                shot("10a-trash-confirm")
                dismissConfirmation(confirm)
                XCTAssertTrue(tapFirst([recover]))
                XCTAssertTrue(tapChoice(confirm))
                XCTAssertTrue(app.buttons["trash.select"].waitForExistence(timeout: 8))
                XCTAssertTrue(tapFirst([app.buttons["trash.select"]]))
                XCTAssertEqual(tiles.count, 1)
                XCTAssertTrue(tapFirst([tiles.firstMatch]))
                shot("10a-trash-selected")
                XCTAssertTrue(tapFirst([app.buttons["trash.more"]]))
                shot("10a-trash-menu")
                XCTAssertTrue(tapFirst([app.buttons["trash.delete"], app.buttons["Delete"]]))
                sleep(1)
                shot("10a-trash-delete-confirm")
                dismissConfirmation([app.buttons["trash.delete.confirm"], app.buttons["Delete Permanently from Drime"]])
                XCTAssertEqual(tiles.count, 1, "Cancelling must leave the selected item intact")
                XCTAssertTrue(tapFirst([app.buttons["trash.more"]]))
                XCTAssertTrue(tapFirst([recover, app.buttons["Recover"]]))
                XCTAssertTrue(tapChoice(confirm))
                XCTAssertTrue(app.descendants(matching: .any)["trash.drime"].waitForExistence(timeout: 8))
                XCTAssertFalse(tiles.firstMatch.exists)
            } else {
                XCTAssertTrue(app.descendants(matching: .any)["hidden.status"].waitForExistence(timeout: 8))
            }
            sleep(1)
            shot("10a-\(key)")
            if key == "hidden" {
                // at a finger's speed: a jump reaches a busy simulator as two or three touches only
                func swipeBack() {
                    app.coordinate(withNormalizedOffset: CGVector(dx: 0, dy: 0.5))
                        .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.9, dy: 0.5)),
                               withVelocity: 500, thenHoldForDuration: 0)
                }
                // iOS drops a swipe that begins while the main thread is blocked for 200 ms or more (measured, with and
                // without the zoom); a busy test machine does that. So one more try is allowed, and noted.
                swipeBack()
                sleep(1)
                if !(pin.waitForExistence(timeout: 5) && pin.isHittable) {
                    note("hidden: the first swipe back was dropped")
                    shot("10a-hidden-swiped")
                    swipeBack()
                    if !(pin.waitForExistence(timeout: 5) && pin.isHittable) {
                        XCTFail("hidden: the swipe from the edge must go back")
                        _ = tapFirst(back)
                    }
                }
            } else {
                XCTAssertTrue(tapFirst(back))
            }
            sleep(1)
            XCTAssertTrue(pin.waitForExistence(timeout: 5) && pin.isHittable, "\(key): back must return to Collections")
        }
        // scroll (in short, controlled steps) until a person's tile – or the empty People card – is on screen
        let people = (analysis?["people"] as? Int) ?? -1
        let tiles = labelled(app.buttons, ["Unnamed", "Unbenannt"])   // unnamed people show "Unnamed" on their tile
        let empty = labelled(app.staticTexts, ["No People Yet", "Noch keine Personen"])
        func onScreen(_ e: XCUIElement) -> Bool {
            e.exists && e.isHittable && e.frame.minY > app.frame.height * 0.12 && e.frame.maxY < app.frame.height * 0.8
        }
        var tile: XCUIElement?
        for step in 0..<9 {
            if let t = tiles.first(where: onScreen) { tile = t; break }
            if empty.contains(where: onScreen) { break }
            if step < 8 {
                app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.72))
                    .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.42)))
                sleep(1)
            }
        }
        shot("10b-people")
        let title = app.staticTexts["collections.title"]
        XCTAssertTrue(title.exists && title.frame.height > 30 && title.frame.minX < 40, "The large title stays while scrolling: \(title.exists ? title.frame : .zero)")
        if tile != nil, tapFirst([app.buttons["section.people"]]) {
            // all People: every tile carries its picture
            let first = app.buttons["people.tile"].firstMatch
            XCTAssertTrue(first.waitForExistence(timeout: 8), "The page of all people shows them")
            sleep(3)
            shot("11-people-all")
            XCTAssertTrue(app.navigationBars.staticTexts["People"].exists, "The page has its title in the bar")
            XCTAssertGreaterThan(spread(first.screenshot().image), 20, "A person's tile shows their picture")
            XCTAssertGreaterThan(first.frame.height, first.frame.width * 1.2, "Upright tiles")
            if tapFirst([app.buttons["people.edit"]]) {
                let choose = app.buttons["people.choose"].firstMatch
                XCTAssertTrue(choose.waitForExistence(timeout: 5)); choose.tap(); sleep(1)
                XCTAssertTrue(app.staticTexts["1 Person Selected"].exists)
                shot("11-people-edit")
                XCTAssertTrue(tapFirst([app.buttons["people.cancel"]])); sleep(1)
            }
            XCTAssertTrue(tapFirst(back))
            sleep(1)
        }
        note("people in the analysis: \(people), person tile on screen: \(tile != nil ? "yes" : "no")")
        if let tile {
            tile.tap()
            sleep(4)   // the person's photos and their face picture
            shot("11-person")
            note("person page header: \(app.staticTexts["collection.count"].exists ? "yes" : "no")")
            // Review More Photos: similar groups to tap, or the word that there are none
            if tapFirst([app.buttons["More"]], timeout: 5), tapFirst([app.buttons["Review More Photos"]], timeout: 5) {
                sleep(4); shot("11-person-review")
                XCTAssertTrue(app.navigationBars["Review More Photos"].exists, "The page to review opens")
                let none = app.buttons["None of These"], word = app.staticTexts["Nothing to Review"]
                XCTAssertTrue(none.waitForExistence(timeout: 8), "Suggestions")
                if none.exists {
                    let tile = app.scrollViews.buttons["Photo"].firstMatch
                    XCTAssertTrue(tile.isHittable && tile.frame.width > 80, "a face to tap: \(tile.frame)")
                    tile.tap(); sleep(1); shot("11-person-review-chosen")
                    XCTAssertTrue(app.buttons["review.add"].isEnabled, "what is tapped can be added")
                    tile.tap(); sleep(1); none.tap()
                }
                // it must be seen, not only be there
                XCTAssertTrue(word.waitForExistence(timeout: 8) && word.isHittable && word.frame.width > 80, "the page says that nothing is left: \(word.frame)")
                shot("11-person-review-empty")
                XCTAssertTrue(tapFirst([app.buttons["Cancel"]])); sleep(1)
            } else { XCTFail("Review More Photos is in a person's menu") }
        }

        // Featured Photos: the page shows many more than the row, which holds 12 at most
        for _ in 0..<3 where !app.staticTexts["collections.title"].exists { _ = tapFirst(back); sleep(1) }
        let featured = app.buttons["section.featured"]
        for _ in 0..<5 where !(featured.exists && onScreen(featured)) {
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.72))
                .press(forDuration: 0.05, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)))
            sleep(1)
        }
        XCTAssertTrue(tapFirst([featured]), "Featured Photos opens")
        let count = app.staticTexts["collection.count"]
        XCTAssertTrue(count.waitForExistence(timeout: 8))
        let shown = { Int(count.label.prefix { $0.isNumber }) ?? 0 }
        for _ in 0..<20 where shown() <= 12 { sleep(1) }
        shot("10c-featured")
        note("featured photos: \(count.label)")
        XCTAssertGreaterThan(shown(), 12, "The page shows more than the row: \(count.label)")
        XCTAssertTrue(tapFirst(back)); sleep(1)

        // A cached cloud file, never imported into PhotoKit, exercises a different code path
        // from the grid photo. A successful local edit alone cannot cover it.
        func launchViewer(_ sample: String) {
            app.terminate()
            app.launchEnvironment["HR_VIEWER_SAMPLE"] = sample
            app.launch()
        }
        // Sharing an album asks how; a new shared album opens its people page.
        // The first round on an iPhone set to German: the app stays English.
        let arguments = app.launchArguments
        for page in ["choose", "linked", "new", "clips", "space", "sync", "synced"] {
            app.terminate()
            app.launchArguments = arguments + (page == "choose" ? ["-AppleLanguages", "(de)", "-AppleLocale", "de_DE"] : [])
            app.launchEnvironment["HR_ALBUM_SHARE"] = page
            app.launch()
            switch page {
            case "new":
                let name = app.textFields.firstMatch
                XCTAssertTrue(name.waitForExistence(timeout: 15), "New Shared Album should open")
                name.tap(); name.typeText("Summer\n")
                XCTAssertTrue(app.textFields["E-mail address"].waitForExistence(timeout: 8), "after Create comes the page with the people")
                XCTAssertEqual(app.activityIndicators.count, 0, "nothing may keep turning")
                sleep(1); shot("11c-shared-album-made")
            case "space":
                // the plan as Drime sells it, the photos in it, everything else
                let bar = app.descendants(matching: .any)["drime.storage"].firstMatch
                XCTAssertTrue(bar.waitForExistence(timeout: 15), "the storage in Drime")
                for part in ["240 GB of 5 TB used", "Photos  80 GB", "Other  160 GB"] {
                    XCTAssertTrue(bar.label.replacingOccurrences(of: "\u{a0}", with: " ").contains(part), "\(part) in \(bar.label)")
                }
                sleep(1); shot("11e-drime-space")
            case "sync":
                // an iCloud Shared Album: everything is selected at first, what is left out …
                XCTAssertTrue(app.navigationBars["6 Selected"].waitForExistence(timeout: 20), "the review opens with everything selected")
                sleep(2); shot("11f-album-sync")
                app.buttons["albumSync.photo"].firstMatch.tap()
                XCTAssertTrue(app.navigationBars["5 Selected"].waitForExistence(timeout: 5), "a photo can be left out")
                sleep(1); shot("11g-album-sync-some")
                app.buttons["albumSync.go"].tap()
                // (somebody who left photos out is told about new ones, so iOS asks for that)
                let allow = XCUIApplication(bundleIdentifier: "com.apple.springboard").buttons["Allow"]
                if allow.waitForExistence(timeout: 4) { allow.tap() }
                XCTAssertTrue(app.navigationBars["5 Selected"].waitForNonExistence(timeout: 5), "the review closes")
            case "synced":
                // … is remembered
                XCTAssertTrue(app.navigationBars["5 Selected"].waitForExistence(timeout: 20), "a photo that was left out stays out")
            case "clips":
                // the clip of a Live Photo without its photo: no video of the library, on a page of its own
                XCTAssertTrue(app.staticTexts["Live Photo Clips"].firstMatch.waitForExistence(timeout: 15), "a clip should leave the library for its own page")
                XCTAssertTrue(app.buttons["collection.select"].waitForExistence(timeout: 5), "the clip should be listed")
                sleep(1); shot("11d-clips")
            default:
                let link = app.buttons["albumShare.link"]
                XCTAssertTrue(link.waitForExistence(timeout: 15), "an album should offer a link first")
                XCTAssertTrue(app.buttons["albumShare.people"].exists && app.buttons["albumShare.copies"].exists)
                sleep(1); shot("11a-share-album-\(page)")
                link.tap()
                XCTAssertTrue((page == "linked" ? app.staticTexts["https://dri.me/sample"] : app.buttons["albumShare.go"]).waitForExistence(timeout: 6))
                if page == "choose" { XCTAssertTrue(app.staticTexts["Allow Downloads"].exists && app.staticTexts.matching(NSPredicate(format: "label CONTAINS 'Link expires'")).count > 0 || app.buttons.matching(NSPredicate(format: "label CONTAINS 'Link expires'")).count > 0, "English also on a German iPhone") }
                sleep(1); shot("11b-share-link-\(page)")
            }
        }
        app.launchEnvironment["HR_ALBUM_SHARE"] = nil
        // Autoplay switched off: the video waits for the play button
        app.terminate()
        app.launchArguments = arguments + ["-lib.autoplay", "<false/>"]
        app.launchEnvironment["HR_VIEWER_SAMPLE"] = "video"
        app.launch()
        XCTAssertTrue(app.buttons["video.playback"].waitForExistence(timeout: 15))
        sleep(2)
        let waiting = app.buttons["video.playback"].label
        app.launchArguments = arguments
        launchViewer("video")
        XCTAssertTrue(app.buttons["video.playback"].waitForExistence(timeout: 10), "Portrait movie should open in the video viewer")
        usleep(400_000)
        shot("12-portrait-video")
        sleep(3)
        shot("12a-playback")
        let play = app.buttons["video.playback"], mute = app.buttons["video.mute"]
        let progress = app.sliders["video.progress"]
        guard play.isHittable, progress.waitForExistence(timeout: 6), mute.isEnabled else {
            XCTFail("Expected playback, progress and sound on the seeded movie"); return
        }
        let beforePlay = play.label
        XCTAssertNotEqual(waiting, beforePlay, "only with autoplay a video starts by itself")
        play.tap()
        XCTAssertNotEqual(play.label, beforePlay)
        let beforeMute = mute.label
        mute.tap()
        XCTAssertNotEqual(mute.label, beforeMute)
        let beforeSeek = progress.value as? String
        progress.coordinate(withNormalizedOffset: CGVector(dx: 0.72, dy: 0.5)).tap()
        sleep(1)
        XCTAssertNotEqual(progress.value as? String, beforeSeek)
        let paused = play.label
        let tappedPosition = progress.value as? String
        let from = progress.coordinate(withNormalizedOffset: CGVector(dx: 0.72, dy: 0.5))
        let to = progress.coordinate(withNormalizedOffset: CGVector(dx: 0.25, dy: 0.55))
        shot("12b-seek-sound")
        from.press(forDuration: 0.5, thenDragTo: to, withVelocity: .slow, thenHoldForDuration: 2.5)
        XCTAssertNotEqual(progress.value as? String, tappedPosition)
        XCTAssertEqual(play.label, paused, "Dragging a paused video must leave it paused")
        mute.tap()
        XCTAssertEqual(mute.label, beforeMute)
        play.tap()
        XCTAssertEqual(play.label, beforePlay)
        // A forward drag on a playing clip must advance beyond the release
        // position. The button label alone only proves the requested state.
        let forwardStart = progress.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5))
        let forwardEnd = progress.coordinate(withNormalizedOffset: CGVector(dx: 0.55, dy: 0.5))
        forwardStart.press(forDuration: 0.2, thenDragTo: forwardEnd, withVelocity: .fast, thenHoldForDuration: 0.1)
        sleep(1)
        let released = try XCTUnwrap(progress.value as? String)
        shot("12b-forward-release")
        sleep(2)
        let advanced = try XCTUnwrap(progress.value as? String)
        shot("12b-forward-playing")
        XCTAssertEqual(play.label, beforePlay, "A playing video must keep playing after a drag")
        XCTAssertNotEqual(advanced, released, "Playback stalled at the released position")
        note("Forward scrub positions \(released) then \(advanced)")
        let movie = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        movie.tap()
        XCTAssertTrue(play.waitForNonExistence(timeout: 5))
        shot("12c-fullscreen")
        movie.tap()
        XCTAssertTrue(play.waitForExistence(timeout: 5))
        // Captions: a simulator has no speech model, so it must say so and go off again
        let bubble = app.buttons["video.captions"]
        XCTAssertTrue(bubble.waitForExistence(timeout: 5), "A video with sound offers captions")
        bubble.tap(); sleep(1)
        shot("12d-captions")
        XCTAssertTrue(app.staticTexts["video.caption"].waitForExistence(timeout: 20), "Captions, or why there are none")
        // The video editor
        app.buttons["viewer.edit"].tap()
        let film = app.descendants(matching: .any)["editor.trim"]
        XCTAssertTrue(film.waitForExistence(timeout: 20), "The Video tab comes first")
        sleep(2)
        shot("12e-video-editor")
        let head = film.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.5))
        head.press(forDuration: 0.1, thenDragTo: film.coordinate(withNormalizedOffset: CGVector(dx: 0.6, dy: 0.5)), withVelocity: .slow, thenHoldForDuration: 0.1)
        film.coordinate(withNormalizedOffset: CGVector(dx: 0.985, dy: 0.5)).press(forDuration: 0.1, thenDragTo: film.coordinate(withNormalizedOffset: CGVector(dx: 0.7, dy: 0.5)), withVelocity: .slow, thenHoldForDuration: 0.1)
        sleep(1)
        shot("12e-video-trimmed")
        XCTAssertTrue(app.buttons["editor.done"].isEnabled, "A shorter video can be saved")
        XCTAssertTrue(tapFirst([app.buttons["editor.speed"]])); sleep(1)
        shot("12e-video-speed")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.97)).tap(); sleep(1)
        app.buttons["editor.mode.adjust"].tap(); sleep(2)
        shot("12e-video-adjust")
        XCTAssertTrue(app.buttons["editor.play"].exists, "Every tab can play the video")
        app.buttons["editor.mode.crop"].tap(); sleep(2)
        shot("12e-video-crop")
        app.buttons["editor.cancel"].tap()
        XCTAssertTrue(tapFirst([app.buttons["Discard Changes"]], timeout: 5))
        XCTAssertTrue(app.buttons["viewer.edit"].waitForExistence(timeout: 10), "Back in the viewer")

        launchViewer("cloud")
        let edit = app.buttons["viewer.edit"]
        XCTAssertTrue(edit.waitForExistence(timeout: 12))
        sleep(2)
        shot("13-cloud-fit")
        let center = app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        center.tap()
        XCTAssertTrue(edit.waitForNonExistence(timeout: 5))
        sleep(1)
        shot("13a-fullscreen")
        center.tap()
        XCTAssertTrue(edit.waitForExistence(timeout: 5))
        sleep(1)
        shot("13b-restored")
        let spatial = app.buttons["viewer.spatial"]
        XCTAssertTrue(spatial.waitForExistence(timeout: 5), "Photos offer a spatial scene")
        spatial.tap()
        shot("13c-spatial-making")
        sleep(4)
        shot("13d-spatial")
        note("Spatial scene on: \(spatial.isSelected)")
        if spatial.isSelected { spatial.tap(); sleep(1) }
        if edit.exists {
            edit.tap()
            XCTAssertTrue(app.images["editor.ready"].waitForExistence(timeout: 15), "Drime photo must render in Edit")
            sleep(1)
            shot("14-cloud-editor")
            applyAuto()
            saveEdit()
            sleep(1)
            shot("14a-saved-copy")
        }
        app.launchEnvironment["HR_SLOW_SHARE"] = "1"
        launchViewer("cloud")
        XCTAssertTrue(tapFirst([app.buttons["viewer.share"]], timeout: 12))
        // The original is in Drime only: the button opens a menu with "Save to Device"
        XCTAssertTrue(app.buttons["Save to Device"].waitForExistence(timeout: 5))
        XCTAssertTrue(app.buttons["Share Options…"].exists)
        sleep(1)
        shot("14c-share-menu")
        XCTAssertTrue(tapFirst([app.buttons["Share…"]]))
        let stop = app.buttons["share.cancel"]
        XCTAssertTrue(stop.waitForExistence(timeout: 8))
        sleep(1)
        shot("14b-share-progress")
        XCTAssertTrue(tapFirst([stop]))
        XCTAssertTrue(stop.waitForNonExistence(timeout: 8))
        XCTAssertTrue(edit.waitForExistence(timeout: 5))
        app.launchEnvironment["HR_SLOW_SHARE"] = nil
        launchViewer("cloud")
        XCTAssertTrue(tapFirst([app.buttons["viewer.share"]], timeout: 10))
        XCTAssertTrue(tapFirst([app.buttons["Share…"]]))
        // A cold simulator may take several seconds to start the system activity service.
        let action = app.descendants(matching: .any).matching(NSPredicate(format: "label IN %@", ["Copy", "Copy Photo", "Save Image", "Save to Files", "Kopieren"])).firstMatch
        let appeared = action.waitForExistence(timeout: 35)
        sleep(1)
        shot("15-cloud-share")
        note("Activity action detected: \(appeared)")
        // Don't send anything. Check the actual exported file while the activity sheet owns it.
        let folder = URL(fileURLWithPath: "/tmp/hr-share")
        let urls = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)
        let file = (urls?.allObjects as? [URL])?.first { $0.lastPathComponent == "Screenshot.png" }
        let shared = try Data(contentsOf: XCTUnwrap(file))
        let original = try Data(contentsOf: URL(fileURLWithPath: "/tmp/hr-tall.png"))
        XCTAssertEqual(shared, original, "Default sharing must preserve every byte of the Drime file")
        note("Drime fixture shared byte-for-byte")
        try checkBands("13-cloud-fit")
        try checkBands("13a-fullscreen", full: true)
        try checkBands("13b-restored")
        try checkBands("12-portrait-video", video: true)

        // The simulated Drime file is the only item in this viewer. Hide it through the
        // actual menu, restart, and find it through the protected album, never a deep link.
        launchViewer("cloud")
        let more = app.buttons["viewer.more"]
        guard tapFirst([more], timeout: 12),
              tapFirst([app.buttons["Hide"], app.buttons["Ausblenden"]]),
              tapFirst([app.buttons["Hide Photo"], app.buttons["Foto ausblenden"]]) else {
            XCTFail("Expected the Hide action for the synthetic Drime photo")
            return
        }
        XCTAssertTrue(more.waitForNonExistence(timeout: 12))
        XCTAssertTrue(select.waitForExistence(timeout: 10))
        // Photos are being analysed while Collections opens: Vision used up by both once froze the app here for good.
        app.launchEnvironment["HR_TEST_ANALYSIS"] = "busy"
        launchViewer("cloud")
        XCTAssertTrue(tapFirst([collectionTab], timeout: 12))
        XCTAssertTrue(tapFirst([app.buttons["pin.hidden"]], timeout: 10))
        let fixture = app.images["fixture.cloudPhoto"]
        if !app.buttons["privateAlbum.unlock"].waitForExistence(timeout: 8) {
            shot("16-not-opened")   // the app's log tells whether the page was opened ("collections: depth")
            XCTFail("Hidden must open from its pinned tile")
        }
        XCTAssertFalse(fixture.exists)
        XCTAssertTrue(tapFirst([app.buttons["privateAlbum.unlock"]]))
        XCTAssertTrue(fixture.waitForExistence(timeout: 10))
        sleep(1)
        shot("16-hidden-after-relaunch")
        // a photo opened and closed again: still open. The page left: locked, like in Photos.
        XCTAssertTrue(tapFirst([fixture], timeout: 8))
        XCTAssertTrue(more.waitForExistence(timeout: 8))
        XCTAssertTrue(tapFirst([app.buttons["viewer.back"]], timeout: 8))
        XCTAssertTrue(fixture.waitForExistence(timeout: 8), "Hidden stays open while its photos are looked at")
        XCTAssertFalse(app.buttons["privateAlbum.unlock"].exists)
        XCTAssertTrue(tapFirst([app.navigationBars.buttons["Collections"], app.navigationBars.buttons["BackButton"], app.navigationBars.buttons.firstMatch], timeout: 5))
        XCTAssertTrue(app.buttons["pin.hidden"].waitForExistence(timeout: 8))
        sleep(1)
        XCTAssertTrue(tapFirst([app.buttons["pin.hidden"]], timeout: 8))
        XCTAssertTrue(app.buttons["privateAlbum.unlock"].waitForExistence(timeout: 8), "Hidden asks every time it is opened")
        XCTAssertFalse(fixture.exists)
        shot("16b-locked-again")
        XCTAssertTrue(tapFirst([app.buttons["privateAlbum.unlock"]]))
        XCTAssertTrue(fixture.waitForExistence(timeout: 10))
        guard tapFirst([fixture], timeout: 8), tapFirst([more], timeout: 8),
              tapFirst([app.buttons["Unhide"], app.buttons["Einblenden"]]) else {
            XCTFail("Expected the same Drime photo and its Unhide action")
            return
        }
        XCTAssertTrue(app.descendants(matching: .any)["hidden.status"].waitForExistence(timeout: 10))
        shot("16a-unhidden")

        // Backup and Storage: the header, the review of a sample batch (it used to take the page down) and back again.
        app.launchEnvironment["HR_VIEWER_SAMPLE"] = nil
        app.launchEnvironment["HR_REVIEW_SAMPLE"] = "1"
        app.launchEnvironment["HR_FOLDERS_SAMPLE"] = "1"
        app.launchEnvironment["DRIME_OAUTH_CLIENT_ID"] = "smoke-test"   // shows "Sign in with Drime"; never tapped
        app.terminate()
        app.launch()
        XCTAssertTrue(tapFirst([collectionTab], timeout: 12))
        XCTAssertTrue(tapFirst([app.buttons["Account"], app.buttons["Konto"]], timeout: 10))
        XCTAssertTrue(tapFirst([app.descendants(matching: .any)["account.backup"].firstMatch], timeout: 8))
        let review = app.descendants(matching: .any)["optimize.review"].firstMatch
        XCTAssertTrue(app.navigationBars["Backup"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.buttons["drime.signin"].waitForExistence(timeout: 5), "Sign in with Drime must be offered")
        XCTAssertTrue(app.buttons["drime.token"].exists, "The access token stays as the second way")
        shot("17-backup")
        XCTAssertTrue(tapFirst([app.buttons["backup.folder"]], timeout: 5), "The backup folder can be chosen")
        XCTAssertTrue(app.descendants(matching: .any)["folders.workspace"].firstMatch.waitForExistence(timeout: 8), "The workspace comes first")
        shot("17-workspace")
        XCTAssertTrue(tapFirst([app.buttons["folder.Family Photos"]], timeout: 8))
        XCTAssertTrue(app.buttons["folders.use"].waitForExistence(timeout: 5))
        shot("17-folders")
        XCTAssertTrue(tapFirst([app.buttons["folder.2026"]], timeout: 5), "Folders open one after the other")
        XCTAssertTrue(app.buttons["folder.09"].waitForExistence(timeout: 5))
        XCTAssertTrue(tapFirst([app.buttons["Cancel"]], timeout: 5))
        XCTAssertTrue(tapFirst([app.navigationBars["Backup"].buttons.firstMatch], timeout: 4))
        XCTAssertTrue(tapFirst([app.descendants(matching: .any)["account.storage"].firstMatch], timeout: 8))
        if !review.waitForExistence(timeout: 3) || !review.isHittable { app.swipeUp() }
        XCTAssertTrue(tapFirst([review], timeout: 8))
        XCTAssertTrue(app.buttons["optimize.remove"].waitForExistence(timeout: 8), "The review must open")
        sleep(2)
        shot("17a-review")
        // this page's own bar: the first button of all bars is the "…" of Collections behind the sheet
        XCTAssertTrue(tapFirst([app.navigationBars["Free Up Space"].buttons.firstMatch]))
        XCTAssertTrue(review.waitForExistence(timeout: 8), "Storage must still be there")
    }
}
