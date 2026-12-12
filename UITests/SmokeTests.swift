import XCTest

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

    /// One line for the workflow log (written to /tmp/hr-shots/summary.txt, printed with the screenshots).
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
        let app = XCUIApplication()
        app.launch()
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        func applyAuto() {
            let auto = app.buttons["Auto"]
            XCTAssertTrue(tapFirst([auto]))
            sleep(1)
            XCTAssertTrue(tapFirst([auto]))  // once centred, tap again to enable Auto
            sleep(1)
        }
        func saveEdit() {
            let done = app.buttons["editor.done"]
            XCTAssertTrue(done.isEnabled)
            done.tap()
            _ = tapFirst(["Modify", "Allow", "Ändern"].map { springboard.buttons[$0] }, timeout: 4)
            XCTAssertTrue(app.buttons["viewer.edit"].waitForExistence(timeout: 15), "Saving should return to the viewer")
        }

        _ = tapFirst(["Allow Full Access", "Allow Access to All Photos", "Allow"].map { springboard.buttons[$0] }, timeout: 15)
        sleep(2)
        shot("1-setup")
        _ = tapFirst([app.buttons["Not now"], app.buttons["Not Now"]], timeout: 10)
        sleep(5)
        shot("2-library")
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
            let edit = app.buttons["viewer.edit"]
            XCTAssertTrue(edit.waitForExistence(timeout: 8), "Viewer must offer Edit")
            if edit.exists {
                edit.tap()
                XCTAssertTrue(app.images["editor.ready"].waitForExistence(timeout: 15), "Local photo must render in Edit")
                sleep(1)
                shot("5-editor")
                applyAuto()
                shot("5a-auto")
                saveEdit()
                shot("5c-saved")
            }
            app.swipeDown(velocity: .fast)
            usleep(150_000)
            shot("6-closing")
            sleep(2)
            shot("7-back")
        }
        // A scroll toward older photos should reveal the scale controls. A short reverse drag
        // should leave them in place until we actually reach the newest end.
        let years = app.buttons["scale.years"]
        XCTAssertTrue(app.buttons["tabs.collections"].waitForExistence(timeout: 5))
        app.swipeDown()
        XCTAssertTrue(years.waitForExistence(timeout: 6))
        sleep(1)
        shot("7a-scrolled")
        app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.65))
            .press(forDuration: 0.1, thenDragTo: app.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.54)), withVelocity: .slow, thenHoldForDuration: 0.3)
        sleep(1)
        shot("7b-reverse")
        XCTAssertTrue(years.exists)
        if years.exists {
            years.tap()
            sleep(2)
            shot("8-years")
            XCTAssertTrue(tapFirst([app.buttons["scale.months"]]))
            sleep(1)
            shot("8a-months")
            XCTAssertTrue(tapFirst([app.buttons["scale.all"]]))
            sleep(1)
            if app.buttons["scale.all"].exists { app.buttons["scale.all"].tap() }
            XCTAssertTrue(app.buttons["tabs.collections"].waitForExistence(timeout: 6))
            shot("8b-newest")
        }

        // On-device analysis of the sample photos (labels, Live Text, faces, picture vectors), then People
        let analysis = waitForAnalysis(timeout: 300)

        // On-device search: the seeded receipt is found by the text in it, and under Receipts
        if tapFirst([app.buttons["tabs.search"], app.buttons["Search"], app.buttons["Suche"], app.buttons["Suchen"]], timeout: 5) {
            sleep(2)
            let field = app.searchFields.firstMatch.exists ? app.searchFields.firstMatch : app.textFields.firstMatch
            if field.waitForExistence(timeout: 5) {
                field.tap()
                _ = tapFirst([app.buttons["Continue"]], timeout: 2)   // keyboard tip
                field.typeText("grand total")
                sleep(12)   // the sentence model loads on the first search (CPU-only simulator)
                shot("9-search-text")
                field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: 12))
                field.typeText("receipt")
                sleep(8)
                shot("9b-search-receipt")
            }
        }

        // People: start again (Collections loads People once per launch) and open the person found in the faces
        app.terminate()
        app.launch()
        _ = tapFirst([app.buttons["Not now"], app.buttons["Not Now"]], timeout: 4)
        var collections = tapFirst([app.buttons["tabs.collections"]] + labelled(app.buttons, ["Collections", "Sammlungen"]), timeout: 8)
        if !collections {
            // away from the newest photos the tabs fold into the round Library button (bottom left)
            app.coordinate(withNormalizedOffset: CGVector(dx: 0.12, dy: 0.94)).tap()
            collections = tapFirst(labelled(app.buttons, ["Collections", "Sammlungen"]), timeout: 4)
        }
        XCTAssertTrue(collections)
        note("collections tab: \(collections ? "opened" : "not found")")
        sleep(3)
        shot("10-collections")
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
        note("people in the analysis: \(people), person tile on screen: \(tile != nil ? "yes" : "no")")
        if let tile {
            tile.tap()
            sleep(4)   // the person's photos and their face picture
            shot("11-person")
        } else if tapFirst(labelled(app.buttons, ["People", "Personen"]), timeout: 2) {
            // the section header opens all People
            sleep(3)
            shot("11-people-all")
        }

        // A cached cloud file, never imported into PhotoKit, exercises a different code path
        // from the grid photo. A successful local edit alone cannot cover it.
        func launchViewer(_ sample: String) {
            app.terminate()
            app.launchEnvironment["HR_VIEWER_SAMPLE"] = sample
            app.launch()
        }
        launchViewer("video")
        XCTAssertTrue(app.buttons["video.playback"].waitForExistence(timeout: 10), "Portrait movie should open in the video viewer")
        shot("12-portrait-video")
        sleep(3)
        shot("12a-playback")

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
        launchViewer("cloud")
        XCTAssertTrue(tapFirst([app.buttons["viewer.share"]], timeout: 10))
        sleep(3)
        shot("15-cloud-share")
        // Don't send anything. Check the actual exported file while the activity sheet owns it.
        let folder = URL(fileURLWithPath: "/tmp/hr-share")
        let urls = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: nil)
        let file = (urls?.allObjects as? [URL])?.first { $0.lastPathComponent == "Screenshot.png" }
        let shared = try Data(contentsOf: XCTUnwrap(file))
        let original = try Data(contentsOf: URL(fileURLWithPath: "/tmp/hr-tall.png"))
        XCTAssertEqual(shared, original, "Default sharing must preserve every byte of the Drime file")
        note("Drime fixture shared byte-for-byte")
    }
}
