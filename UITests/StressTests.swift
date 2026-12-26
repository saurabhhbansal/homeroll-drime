import XCTest

/// Uses the app as nobody should: fast, interrupted, again and again and at random. The app reports about itself
/// (`StressReport`: memory, blocked main thread, objects left behind); a crash, a freeze, growing memory or a screen one cannot leave
/// is a failure. Runs on Macs of its own (`.github/workflows/smoke.yml`), sample photos only.
///
/// How often something is repeated: until every case of it has had its turn (`i % 3` …) and memory can be compared, not more. The
/// same build does not break by being asked a tenth time; every gesture costs one to three seconds on these Macs.
final class StressTests: XCTestCase {
    private let dir = "/tmp/hr-stress-shots"
    private let file = "/tmp/hr-stress.json"
    private var app: XCUIApplication!
    private let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
    private var pid = 0
    private var seen = 0
    /// Longer than this the main thread may not be blocked, in ms. The machines draw without a graphics card and share their
    /// processor with the analysis of the photos, so what takes 100 ms on an iPhone can take a second here.
    private let limit = 4000

    private struct Dice: RandomNumberGenerator {
        var s: UInt64
        mutating func next() -> UInt64 { s &+= 0x9E3779B97F4A7C15; var z = s; z = (z ^ (z >> 30)) &* 0xBF58476D1CE4E5B9; z = (z ^ (z >> 27)) &* 0x94D049BB133111EB; return z ^ (z >> 31) }
    }
    private var dice = Dice(s: 2026)
    private func some(_ r: ClosedRange<Double>) -> Double { Double.random(in: r, using: &dice) }
    private func chance(_ p: Double) -> Bool { some(0...1) < p }

    // MARK: Helpers

    override func setUp() {
        continueAfterFailure = false
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    }
    override func tearDown() {
        XCUIDevice.shared.orientation = .portrait
        if (testRun?.failureCount ?? 0) > 0 { shot("failed-\(name.filter { $0.isLetter })") }
    }
    private func shot(_ name: String) {
        try? XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: "\(dir)/\(name).png"))
    }
    private func note(_ s: String) {
        print("STRESS \(s)")
        let u = URL(fileURLWithPath: "\(dir)/summary.txt"), d = Data((s + "\n").utf8)
        if let h = try? FileHandle(forWritingTo: u) { h.seekToEndOfFile(); h.write(d); try? h.close() } else { try? d.write(to: u) }
    }
    private func launch(_ more: [String: String] = [:], _ arguments: [String] = []) {
        if app != nil { app.terminate() }
        try? FileManager.default.removeItem(atPath: file)
        app = XCUIApplication()
        app.launchEnvironment = ["HR_STRESS": "1", "HR_TEST_AI": "sample", "OS_ACTIVITY_DT_MODE": "NO",
                                 "HR_TEST_ALBUM_AUTH": "manual"] // else iOS' passcode screen lies over everything that follows
                                .merging(more) { $1 }
        // Analysing the sample photos keeps all three cores of the Mac busy (no Neural Engine: load 150 to 330). Touches got lost and
        // looking for a button took seconds. What the analysis does to the app is the walkthrough's to test (HR_TEST_ANALYSIS).
        app.launchArguments = (more["HR_TEST_HIDDEN"] == nil ? ["-analysis.enabled", "<false/>"] : []) + arguments
        app.launch()
        // The question for the photos can take half a minute to come on a busy Mac; once answered it never comes again.
        let allow = ["Allow Full Access", "Allow Access to All Photos"].map { springboard.buttons[$0] }
        for _ in 0..<(more["HR_TEST_HIDDEN"] == nil ? 12 : 4) where !app.images["tile.sharp"].firstMatch.exists { if tapFirst(allow, timeout: 5) { break } }
        _ = tapFirst([app.buttons["Not now"], app.buttons["Not Now"]], timeout: 5)
        let end = Date().addingTimeInterval(20)
        while report() == nil, Date() < end { usleep(300_000) }
        pid = report()?["pid"] as? Int ?? 0
        seen = 0
        XCTAssertGreaterThan(pid, 0, "The app reports about itself")
    }
    private func report() -> [String: Any]? {
        FileManager.default.contents(atPath: file).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
    }
    private func memory() -> Int { sleep(2); return report()?["memory"] as? Int ?? 0 }

    /// Still the same process, in front, and never blocked for long since the last look
    private func check(_ what: String, most limit: Int? = nil, line: UInt = #line) {
        let limit = limit ?? self.limit
        if app.state != .runningForeground { shot("gone-\(what.prefix(20))") }
        XCTAssertEqual(app.state, .runningForeground, "\(what): the app is gone", line: line)
        guard let r = report() else { return XCTFail("\(what): no report", line: line) }
        XCTAssertEqual(r["pid"] as? Int, pid, "\(what): the app was started again, so it had crashed", line: line)
        XCTAssertLessThan(Date().timeIntervalSince1970 - (r["at"] as? Double ?? 0), 15, "\(what): the app stands still", line: line)
        // "own": the main thread worked or waited. When it only wanted to run and the overloaded Mac gave it no processor, that is not the app's;
        // nor is "disk", the Mac reading in the simulator's own files. Both are in hangs.txt.
        let hangs = r["hangs"] as? [[String: Any]] ?? []
        let new: [(own: Int, words: String, all: [String: Any])] = hangs.dropFirst(seen).map { h in
            func n(_ k: String) -> Int { h[k] as? Int ?? -1 }
            let words = "of \(n("ms")), \(h["what"] as? String ?? ""), busy \(n("busy")), waited \(n("waited")), disk \(n("disk")), whole Mac stalled \(n("stalled"))"
            return (h["own"] as? Int ?? n("ms"), words, h)
        }
        seen = hangs.count
        for (own, words, h) in new where own > 1500 || (h["ms"] as? Int ?? 0) > limit {
            let stacks = (h["stacks"] as? [[String]] ?? []).map { $0.joined(separator: "\n  ") }.joined(separator: "\n --\n  ")
            let u = URL(fileURLWithPath: "\(dir)/hangs.txt"), d = Data("=== \(what): \(own) ms \(words)\n  \(stacks)\n".utf8)
            if let f = try? FileHandle(forWritingTo: u) { f.seekToEndOfFile(); f.write(d); try? f.close() } else { try? d.write(to: u) }
        }
        let worst = new.filter { !waitsForIOS($0.all) }.max { $0.own < $1.own }
        note("\(what): memory \(r["memory"] ?? "?") MB (most \(r["peak"] ?? "?")), \(new.count) hangs\(worst.map { ", longest \($0.0) ms (\($0.1))" } ?? ""), alive \(r["alive"] ?? [:])")
        XCTAssertLessThan(worst?.0 ?? 0, limit, "\(what): the app was frozen", line: line)
    }
    /// Repeated taps in a text field wait for iOS' own keyboard, which no app can shorten: in hangs.txt, but not counted.
    /// Only when nothing of the app called it. The share sheet asks iCloud Drive about the files when it opens, which the
    /// simulator answers after seconds the first time: not counted either.
    /// Nor is the simulator's compiler for the graphics of iOS itself: only if the main thread was there each time it was looked at, and nothing of the app called it.
    private func waitsForIOS(_ hang: [String: Any]) -> Bool {
        func ofApp(_ l: String) -> Bool { l.hasPrefix("Fotos.debug.dylib") && !l.contains("FotosApp") && !l.contains("Fotos0A3App") && !l.contains("__debug_main") }
        let main = (hang["stacks"] as? [[String]] ?? []).filter { $0.first != "another thread" }
        if !main.isEmpty, main.allSatisfy({ s in s.contains { $0.contains("MTLCompiler") } && !s.contains(where: ofApp) }) { return true }
        return (hang["stacks"] as? [[String]] ?? []).contains { stack in
            if stack.contains(where: { $0.contains("_UIActivityHelperActivityItemsIncludeICloudDriveURL") }) { return true }
            guard let k = stack.firstIndex(where: { $0.contains("-[UIKeyboardTaskQueue ") }) else { return false }
            return !stack[k...].contains { $0.hasPrefix("Fotos.debug.dylib") && !$0.contains("FotosApp") && !$0.contains("__debug_main") }
        }
    }
    /// Nothing of a closed screen may stay in memory. SwiftUI keeps the last one for a while.
    private func gone(_ kind: String, most: Int = 1, line: UInt = #line) {
        let end = Date().addingTimeInterval(12)
        var n = 0
        repeat { sleep(1); n = (report()?["alive"] as? [String: Int])?[kind] ?? 0 } while n > most && Date() < end
        XCTAssertLessThanOrEqual(n, most, "\(kind): \(n) stayed in memory", line: line)
    }

    @discardableResult
    private func tapFirst(_ q: [XCUIElement], timeout: TimeInterval = 5) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if let e = q.first(where: { $0.exists && $0.isHittable }) { e.tap(); return true }
            usleep(200_000)
        }
        return false
    }
    private func at(_ x: Double, _ y: Double) -> XCUICoordinate { app.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y)) }
    private func drag(_ a: (Double, Double), _ b: (Double, Double), _ v: XCUIGestureVelocity = .fast, hold: TimeInterval = 0) {
        at(a.0, a.1).press(forDuration: 0.03, thenDragTo: at(b.0, b.1), withVelocity: v, thenHoldForDuration: hold)
    }
    private func tab(_ title: String) -> XCUIElement { app.tabBars.buttons[title] }
    /// The middle of a button now, to tap it again later without looking it up: faster than a person can be
    private func spot(_ e: XCUIElement) -> XCUICoordinate {
        let f = e.frame
        return app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: f.midX, dy: f.midY))
    }
    private var back: [XCUIElement] { [app.navigationBars.buttons["BackButton"], app.navigationBars.buttons.element(boundBy: 0)] }

    // MARK: First start

    /// Runs before the others in every group (the names are sorted). On a Mac fresh from the box iOS builds its shaders and reads its
    /// libraries from the disk at the first use of everything, up to 25 s of it on the main thread, none of it the app's code: that hit
    /// whichever test came first. So everything is opened once here. A crash or a freeze beyond 30 s still fails, and the time is noted.
    func testAFirstStart() throws {
        openEditor(slow: 120)
        for mode in ["filter", "crop", "tools", "adjust"] { tapFirst([app.buttons["editor.mode.\(mode)"]], timeout: 8); sleep(2) }
        if tapFirst([app.buttons["editor.mode.tools"]], timeout: 8) {
            for t in ["clean", "extend", "reframe"] where tapFirst([app.buttons["editor.tool.\(t)"]], timeout: 8) {
                sleep(2); tapFirst([app.buttons["editor.tool.close"]], timeout: 8); sleep(1)
            }
        }
        check("first start: editor", most: 30_000)
        launch()
        XCTAssertTrue(app.images["tile.sharp"].firstMatch.waitForExistence(timeout: 60)); sleep(2)
        if tapFirst([tab("Collections")], timeout: 20) { sleep(3); drag((0.5, 0.7), (0.5, 0.3)); sleep(2) }
        tapFirst([app.buttons["tabs.search"], tab("Search")]); tapFirst([app.buttons["Continue"]], timeout: 2)
        let field = app.searchFields.firstMatch
        if field.waitForExistence(timeout: 8) { field.tap(); field.typeText("a"); sleep(2) }
        check("first start: library, collections, search", most: 30_000)
    }

    // MARK: Library

    func testLibrary() throws {
        launch()
        XCTAssertTrue(app.images["tile.sharp"].firstMatch.waitForExistence(timeout: 60))
        sleep(3)
        check("library open")
        for _ in 0..<6 { drag((0.5, 0.3), (0.5, 0.9)) }
        for _ in 0..<3 { drag((0.5, 0.3), (0.5, 0.9)); drag((0.5, 0.8), (0.5, 0.2)) }
        check("flinging through the library")
        XCTAssertTrue(app.images["tile.loading"].firstMatch.waitForNonExistence(timeout: 25), "every visible tile gets its picture")

        // Years, Months, All as fast as possible, also while the grid still moves
        let scale = app.tabBars["library.scale"]
        if !scale.exists { drag((0.5, 0.3), (0.5, 0.7)) }
        if scale.waitForExistence(timeout: 6) {
            let spots = (0..<3).map { spot(scale.buttons.element(boundBy: $0)) }
            for i in 0..<12 { spots[[0, 1, 0, 1][i % 4]].tap(); if chance(0.3) { drag((0.5, 0.5), (0.5, some(0.3...0.75))) } }
            sleep(1)
            check("Years, Months, All")
            shot("library-years")
            if scale.exists { scale.buttons.element(boundBy: 2).tap() }
            // among older photos: one chosen, the share sheet opened and closed, selecting ended. Only the time scale may be
            // there then, not the tab bar as well.
            sleep(1); drag((0.5, 0.3), (0.5, 0.75)); sleep(1)
            for round in 0..<2 where scale.waitForExistence(timeout: 5) {
                guard tapFirst([app.buttons["library.select"]]) else { XCTFail("Select is missing"); break }
                sleep(1); at(0.5, 0.4).tap()
                if round < 1, tapFirst([app.buttons["select.share"]]) {
                    let sheet = app.otherElements["ActivityListView"]
                    if sheet.waitForExistence(timeout: 20) {
                        sleep(1)
                        if !tapFirst([app.buttons["header.closeButton"], sheet.buttons["Close"]], timeout: 3) { at(0.5, 0.1).tap() }
                        XCTAssertTrue(sheet.waitForNonExistence(timeout: 10), "the share sheet closes")
                    } else { note("no share sheet seen") }
                }
                XCTAssertTrue(tapFirst([app.buttons["library.cancel"]], timeout: 10), "selecting can be ended"); sleep(2)
                shot("library-after-share-\(round)")
                XCTAssertTrue(scale.exists, "the time scale is back")
                XCTAssertFalse(tab("Collections").exists && tab("Collections").isHittable, "and the tab bar is not there as well")
            }
            check("sharing from the time scale")
        }
        for i in 0..<4 { app.pinch(withScale: i % 2 == 0 ? 2.5 : 0.4, velocity: i % 2 == 0 ? 6 : -6) }
        check("pinching")

        // selecting with a finger drawn across the grid, again and again
        for _ in 0..<2 {
            guard tapFirst([app.buttons["library.select"]]) else { XCTFail("Select is missing"); return }
            at(0.2, 0.35).press(forDuration: 0.1, thenDragTo: at(0.85, 0.36), withVelocity: .slow, thenHoldForDuration: 0)
            for _ in 0..<6 { at(some(0.1...0.9), some(0.3...0.7)).tap() }
            XCTAssertTrue(tapFirst([app.buttons["library.cancel"]]))
        }
        check("selecting")
        // The menu of a tile, closed again at once. Only one: while a menu is open iOS never says that it is idle, and XCTest waits its
        // full 60 s before and after every touch (six menus were 12 minutes).
        at(0.5, 0.45).press(forDuration: 0.8)
        at(0.95, 0.12).tap()
        // a press on a preview that is still closing opens its photo (as in Apple's app): back to the library then
        at(0.5, 0.02).tap() // closes a menu that is still open
        if app.buttons["viewer.edit"].waitForExistence(timeout: 4) {
            // the tap beside a tile's menu lies on "…" of a photo that opened: its menu covers the way back
            if app.buttons["Start Slideshow"].exists { at(0.5, 0.78).tap(); sleep(1) }
            XCTAssertTrue(tapFirst(back), "out of the photo again")
            XCTAssertTrue(app.buttons["viewer.edit"].waitForNonExistence(timeout: 8), "the photo has closed")
        }
        check("menus of tiles")
        // tabs, tapped before the last page has come
        XCTAssertTrue(tab("Collections").waitForExistence(timeout: 10) || tapFirst([app.buttons["library.newest"]]))
        XCTAssertTrue(tab("Collections").waitForExistence(timeout: 8))
        let library = spot(tab("Library")), collections = spot(tab("Collections"))
        for _ in 0..<8 { collections.tap(); library.tap() }
        check("changing tabs")
        // out of the app and back
        for _ in 0..<2 { XCUIDevice.shared.press(.home); usleep(500_000); app.activate() }
        XCTAssertTrue(app.wait(for: .runningForeground, timeout: 10)); sleep(1)
        check("leaving and returning")
        XCTAssertTrue(app.images["tile.sharp"].firstMatch.waitForExistence(timeout: 20))
        shot("library-end")
    }

    /// With one photo per row their heights are known only once the months are loaded: the Library still opens at the newest
    /// photo, with its tabs.
    func testOpensAtNewest() throws {
        for round in 0..<2 {
            launch([:], ["-lib.columns", "<integer>1</integer>"])
            XCTAssertTrue(app.images["tile.sharp"].firstMatch.waitForExistence(timeout: 60)); sleep(3)
            shot("newest-\(round)")
            XCTAssertTrue(tab("Collections").exists, "round \(round): opened at the newest photo, with the tabs")
            XCTAssertGreaterThan(app.images["tile.sharp"].firstMatch.frame.width, 300, "one photo per row")
        }
    }

    /// Among older photos the Library shows Library · Years/Months/All · Search. Ending a selection there must not bring iOS's
    /// tab bar back behind it, also after Collections was open (it then has a bar of its own to say something about).
    func testOneBarAfterSelecting() throws {
        launch()
        XCTAssertTrue(app.images["tile.sharp"].firstMatch.waitForExistence(timeout: 60)); sleep(3)
        XCTAssertTrue(tapFirst([tab("Collections")], timeout: 20)); sleep(3)
        XCTAssertTrue(tapFirst([tab("Library")], timeout: 20)); sleep(2)
        let scale = app.tabBars["library.scale"], system = tab("Collections")
        for round in 0..<2 {
            for _ in 0..<3 where !scale.exists { drag((0.5, 0.35), (0.5, 0.8)); sleep(1) }
            XCTAssertTrue(scale.waitForExistence(timeout: 6), "among older photos the time scale is there")
            XCTAssertFalse(system.exists, "round \(round): only the time scale before selecting")
            XCTAssertTrue(tapFirst([app.buttons["library.select"]]), "Select"); sleep(1)
            if round % 2 == 1 { at(0.5, 0.4).tap(); sleep(1) }
            XCTAssertTrue(tapFirst([app.buttons["library.cancel"]]), "Cancel"); sleep(2)
            shot("one-bar-\(round)")
            XCTAssertTrue(scale.exists, "round \(round): the time scale is back")
            XCTAssertFalse(system.exists, "round \(round): the tab bar is not behind it")
        }
    }

    // MARK: Viewer

    func testViewer() throws {
        launch()
        XCTAssertTrue(app.images["tile.sharp"].firstMatch.waitForExistence(timeout: 60))
        sleep(3)
        let edit = app.buttons["viewer.edit"], select = app.buttons["library.select"]
        /// Whatever state it is in: back to the grid
        func leave() {
            // The grid's buttons exist behind an open photo as well, but cannot be tapped there. Without its buttons a photo
            // is still open: a tap brings them back, a double tap makes a zoomed one small.
            // In the middle of a receipt these select its text instead (Live Text), again and again: then beside it.
            func grid() -> Bool { select.exists && select.isHittable }
            let ends = Date().addingTimeInterval(40)
            var tries = 0, pulls = 0
            while Date() < ends {
                usleep(700_000)
                if grid() { usleep(500_000); if grid() { return } }
                if edit.exists {
                    pulls += 1       // a pull only moves a zoomed photo
                    if pulls % 3 == 0 { at(0.9, 0.8).doubleTap() } else { drag((0.5, 0.45), (0.5, 0.95)) }
                } else if !grid() {
                    tries += 1
                    let spot = tries > 3 ? at(0.9, 0.8) : at(0.5, 0.45)
                    if tries % 3 == 0 { spot.doubleTap() } else { spot.tap() }
                }
            }
            shot("viewer-stuck")
            XCTFail("not back in the grid")
        }
        var first = 0
        for round in 0..<10 {
            at([0.17, 0.5, 0.83].randomElement(using: &dice)!, [0.32, 0.45, 0.58].randomElement(using: &dice)!).tap()
            switch round % 5 {
            case 0: usleep(100_000); drag((0.5, 0.5), (0.5, 0.95))                    // pulled away while it still flies in
            case 1: for _ in 0..<4 { drag((0.85, 0.5), (0.1, 0.5)) }                   // turning pages quickly
            case 2: at(0.5, 0.45).doubleTap(); drag((0.3, 0.4), (0.7, 0.6)); at(0.5, 0.45).doubleTap()
            case 3: drag((0.5, 0.45), (0.5, 0.65), .slow, hold: 0.2); drag((0.5, 0.7), (0.5, 0.3)); drag((0.5, 0.3), (0.5, 0.8))   // half pulled, info up and down
            default: drag((0.8, 0.5), (0.45, 0.5), .slow); at(0.5, 0.5).tap(); at(0.5, 0.5).tap()
            }
            leave()
            if round == 4 { first = memory() }
        }
        check("10 times into the viewer and back")
        let last = memory()
        XCTAssertLessThan(last - first, 250, "memory grows with every photo that was opened: \(first) → \(last) MB")
        // turned while photos change
        at(0.5, 0.45).tap()
        XCTAssertTrue(edit.waitForExistence(timeout: 10))
        for o in [UIDeviceOrientation.landscapeLeft, .portrait, .landscapeRight, .portrait, .landscapeLeft, .portrait] {
            XCUIDevice.shared.orientation = o
            drag((0.8, 0.5), (0.2, 0.5))
        }
        sleep(2)
        check("turning the iPhone")
        shot("viewer-end")
        for _ in 0..<10 { drag((0.9, 0.5), (0.1, 0.5)) }
        check("10 pages")
        leave()
        gone("VideoState")
    }

    // MARK: Editor

    /// A photo open in the editor, nothing changed yet
    private func openEditor(_ more: [String: String] = [:], slow: TimeInterval = 30) {
        launch(more)
        firstPicture(slow: slow); sleep(3)
        at(0.5, 0.32).tap()
        XCTAssertTrue(app.buttons["viewer.edit"].waitForExistence(timeout: 12)); sleep(1)
        intoEditor(slow: slow)
    }
    /// The library shows a photo. Slow or stuck? Right after the first "Allow" on a fresh simulator it was empty for more than a minute in
    /// 2 of 20 runs, and the second try hid it. It may take longer there, and is noted; one that stays empty fails this try.
    private func firstPicture(slow: TimeInterval, line: UInt = #line) {
        let picture = app.images["tile.sharp"].firstMatch, begin = Date()
        if !picture.waitForExistence(timeout: 60), slow > 60 {
            shot("library-empty")
            let came = picture.waitForExistence(timeout: slow)
            note("the library was empty for \(Int(Date().timeIntervalSince(begin))) s after the start\(came ? "" : " and stayed empty")")
        }
        XCTAssertTrue(picture.exists, "the library shows its photos", line: line)
    }
    /// Touches Edit until the editor is there. iOS drops a touch that begins while the main thread is blocked, as it is for seconds
    /// when a fresh simulator loads a library for the first time: one more is allowed, and noted.
    private func intoEditor(slow: TimeInterval = 30, line: UInt = #line) {
        let edit = app.buttons["viewer.edit"], open = app.buttons["editor.cancel"]
        edit.tap()
        if !open.waitForExistence(timeout: 15), edit.exists, edit.isHittable { note("the first touch on Edit was lost"); edit.tap() }
        let ready = app.images["editor.ready"], begin = Date()
        // Slow or stuck? The very first picture on a fresh simulator compiles all of Core Image while the Mac is still busy starting it.
        if !ready.waitForExistence(timeout: 30), slow > 30, ready.waitForExistence(timeout: slow - 30) { note("the first picture in the editor took \(Int(Date().timeIntervalSince(begin))) s") }
        XCTAssertTrue(ready.exists, "the editor shows the photo", line: line); sleep(1)
    }

    func testPhotoEditor() throws {
        launch()
        XCTAssertTrue(app.images["tile.sharp"].firstMatch.waitForExistence(timeout: 60))
        sleep(3)
        at(0.5, 0.32).tap()
        let edit = app.buttons["viewer.edit"], ready = app.images["editor.ready"], cancel = app.buttons["editor.cancel"], done = app.buttons["editor.done"]
        XCTAssertTrue(edit.waitForExistence(timeout: 12)); sleep(1)
        intoEditor()
        let away = spot(cancel)
        away.tap()
        XCTAssertTrue(edit.waitForExistence(timeout: 10)); sleep(1)
        let into = spot(edit)
        // in and out, also before the photo is there and while it still flies back
        var first = 0
        for i in 0..<7 {
            into.tap()
            if i % 3 == 0 { usleep(UInt32(some(0...900_000))) } else if i % 3 == 1 { _ = ready.waitForExistence(timeout: 20) }
            let end = Date().addingTimeInterval(15)
            while cancel.exists, Date() < end { away.tap(); usleep(300_000) }
            XCTAssertTrue(edit.waitForExistence(timeout: 10), "round \(i): back in the viewer")
            if i == 2 { first = memory() }
        }
        check("7 times into the editor and back")
        gone("EditSession")
        let last = memory()
        XCTAssertLessThan(last - first, 250, "memory grows with every visit of the editor: \(first) → \(last) MB")

        // every tab at random, something done in each
        sleep(1); if !cancel.exists { into.tap() }
        XCTAssertTrue(ready.waitForExistence(timeout: 30)); sleep(1)
        XCTAssertFalse(done.isEnabled, "nothing changed yet")
        let tabs = ["adjust", "filter", "crop", "tools"].map { ($0, spot(app.buttons["editor.mode.\($0)"])) }
        for _ in 0..<12 { tabs.randomElement(using: &dice)!.1.tap() }
        tabs[0].1.tap()
        XCTAssertTrue(ready.waitForExistence(timeout: 15)); sleep(2)
        XCTAssertFalse(done.isEnabled, "looking at the tabs changes nothing")
        check("12 tabs")
        var rounds: [String: Int] = [:]
        tabs[2].1.tap()
        XCTAssertTrue(app.images["editor.crop"].waitForExistence(timeout: 15)); sleep(1)
        let turn = spot(app.buttons["editor.rotate"]), flip = spot(app.buttons["editor.flip"])
        for _ in 0..<16 {
            let (name, tab) = tabs.randomElement(using: &dice)!
            rounds[name, default: 0] += 1
            tab.tap()
            switch name {
            case "adjust":
                drag((0.5, 0.79), (some(0.1...0.9), 0.79))                             // another round button
                drag((0.5, 0.85), (some(0.1...0.9), 0.85), .slow)                       // the ruler
            case "filter": drag((0.6, 0.79), (some(0.1...0.9), 0.79))
            case "crop":
                if chance(0.5) { turn.tap() }
                if chance(0.4) { flip.tap() }
                drag((some(0.2...0.8), some(0.25...0.65)), (some(0.2...0.8), some(0.25...0.65)))
                if chance(0.5) { drag((0.5, 0.85), (some(0.1...0.9), 0.85)) }
            default: break
            }
        }
        shot("editor-chaos")
        check("16 random edits \(rounds)")
        tabs[0].1.tap()
        XCTAssertTrue(ready.waitForExistence(timeout: 20)); sleep(1)
        XCTAssertTrue(done.isEnabled, "it was edited")
        // all of it taken back, then done again
        let undo = app.buttons["editor.undo"], redo = app.buttons["editor.redo"]
        let less = spot(undo), more = spot(redo)
        var n = 0
        while undo.isEnabled, n < 60 { for _ in 0..<4 { less.tap() }; n += 1 }
        sleep(2)
        XCTAssertFalse(undo.isEnabled, "undo comes to an end")
        XCTAssertFalse(done.isEnabled, "everything taken back is as if nothing had been done")
        shot("editor-undone")
        n = 0
        while redo.isEnabled, n < 60 { for _ in 0..<4 { more.tap() }; n += 1 }
        sleep(1)
        XCTAssertTrue(done.isEnabled && !redo.isEnabled, "and everything done again")
        check("undo and redo")
    }

    /// Portrait and Live: every control dragged wildly, the tabs changed meanwhile, everything taken back
    func testPortraitLive() throws {
        openEditor(["HR_EDIT_SAMPLE": "1"])
        let portrait = app.buttons["editor.mode.portrait"], live = app.buttons["editor.mode.live"], adjust = app.buttons["editor.mode.adjust"]
        XCTAssertTrue(portrait.waitForExistence(timeout: 15))
        for round in 0..<2 {
            portrait.tap()
            XCTAssertTrue(tapFirst([app.buttons["editor.portrait.depth"]], timeout: 5))
            for _ in 0..<4 { drag((some(0.2...0.8), 0.84), (some(0.1...0.9), 0.84)) }
            for _ in 0..<4 { app.images["editor.ready"].coordinate(withNormalizedOffset: CGVector(dx: some(0.1...0.9), dy: some(0.1...0.9))).tap() }
            XCTAssertTrue(tapFirst([app.buttons["editor.portrait.light"]], timeout: 5))
            let wheel = app.descendants(matching: .any)["editor.light"].firstMatch
            XCTAssertTrue(wheel.waitForExistence(timeout: 5))
            for _ in 0..<4 {
                wheel.coordinate(withNormalizedOffset: CGVector(dx: some(0.2...0.8), dy: 0.6))
                    .press(forDuration: 0.03, thenDragTo: wheel.coordinate(withNormalizedOffset: CGVector(dx: some(0.05...0.95), dy: 0.6)), withVelocity: .fast, thenHoldForDuration: 0)
            }
            sleep(1)        // the bars come back when the lamps have sunk
            app.buttons["editor.mode.styles"].tap()
            let strip = app.buttons["editor.style.customize"]
            XCTAssertTrue(strip.waitForExistence(timeout: 5))
            for _ in 0..<3 { drag((some(0.2...0.8), 0.79), (some(0.05...0.95), 0.79)) }
            strip.tap()
            let pad = app.descendants(matching: .any)["editor.style.pad"].firstMatch
            XCTAssertTrue(pad.waitForExistence(timeout: 5))
            for i in 0..<4 {
                pad.coordinate(withNormalizedOffset: CGVector(dx: some(0.1...0.9), dy: some(0.1...0.9)))
                    .press(forDuration: 0.03, thenDragTo: pad.coordinate(withNormalizedOffset: CGVector(dx: some(-0.2...1.2), dy: some(-0.2...1.2))), withVelocity: .fast, thenHoldForDuration: 0)
                let ruler = app.descendants(matching: .any)["editor.style.ruler"].firstMatch
                if i % 2 == 0 {
                    ruler.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                        .press(forDuration: 0.03, thenDragTo: ruler.coordinate(withNormalizedOffset: CGVector(dx: some(0.1...0.9), dy: 0.5)), withVelocity: .fast, thenHoldForDuration: 0)
                }
            }
            app.buttons["editor.style.close"].tap()
            XCTAssertTrue(live.waitForExistence(timeout: 5)); sleep(1)
            live.tap()
            let frames = app.descendants(matching: .any)["editor.live.frames"].firstMatch
            XCTAssertTrue(frames.waitForExistence(timeout: 8)); if round == 0 { sleep(3) }
            for i in 0..<4 {
                frames.coordinate(withNormalizedOffset: CGVector(dx: some(0.1...0.9), dy: 0.5))
                    .press(forDuration: 0.03, thenDragTo: frames.coordinate(withNormalizedOffset: CGVector(dx: some(0.1...0.9), dy: 0.5)), withVelocity: .fast, thenHoldForDuration: 0)
                if i % 3 == 0, app.buttons["editor.live.key"].exists { app.buttons["editor.live.key"].tap() }
            }
            adjust.tap()
            check("portrait and live \(round)")
        }
        shot("editor-portrait-live")
        XCTAssertTrue(app.buttons["editor.done"].isEnabled)
        app.buttons["editor.cancel"].tap()
        XCTAssertTrue(tapFirst([app.buttons["Discard Changes"]], timeout: 5))
        XCTAssertTrue(app.buttons["viewer.edit"].waitForExistence(timeout: 10)); sleep(2)
        gone("EditSession")
    }

    /// The tools: opened and closed quickly, an AI edit interrupted by the Home button, and one that is stopped; then Markup
    func testEditorTools() throws {
        openEditor()
        app.buttons["editor.mode.tools"].tap(); sleep(1)
        for t in ["clean", "extend", "reframe", "extend", "clean", "reframe"] {
            XCTAssertTrue(tapFirst([app.buttons["editor.tool.\(t)"]], timeout: 8), t)
            XCTAssertTrue(tapFirst([app.buttons["editor.tool.close"]], timeout: 8), "\(t) can be closed")
        }
        check("tool pages")
        XCTAssertTrue(tapFirst([app.buttons["editor.tool.clean"]], timeout: 8)); sleep(1)
        let go = app.buttons["editor.clean.go"], keep = app.buttons["editor.tool.done"]
        for i in 0..<10 { drag((0.35 + 0.03 * Double(i), 0.4), (0.3 + 0.04 * Double(i), 0.5)) }
        XCTAssertTrue(go.waitForExistence(timeout: 8)); go.tap()
        XCTAssertTrue(tapFirst([app.buttons["editor.clean.cancel"]], timeout: 8), "an AI edit can be stopped")
        XCTAssertTrue(go.waitForExistence(timeout: 10), "the marks are still there"); go.tap()
        XCUIDevice.shared.press(.home); sleep(3); app.activate()
        // (the checkmark is there all the time, grey while it works)
        let ends = Date().addingTimeInterval(40)
        while !(keep.exists && keep.isEnabled), Date() < ends { usleep(300_000) }
        XCTAssertTrue(keep.exists && keep.isEnabled, "an AI edit goes on after the Home button")
        XCTAssertFalse(app.alerts.firstMatch.exists)
        keep.tap(); sleep(1)
        check("interrupted AI edits")
        // on the iPhone: many places at once, stopped, interrupted, and once more
        XCTAssertTrue(tapFirst([app.buttons["editor.tool.clean"]], timeout: 8)); sleep(1)
        XCTAssertTrue(tapFirst([app.buttons["editor.clean.way"]], timeout: 5) && tapFirst([app.buttons["On Device"]], timeout: 5), "Clean Up without a service"); sleep(1)
        func cleaned(_ what: String) {
            let ends = Date().addingTimeInterval(150)
            while !(keep.exists && keep.isEnabled && !go.exists), Date() < ends { usleep(300_000) }
            XCTAssertTrue(keep.exists && keep.isEnabled && !go.exists, what)
            XCTAssertFalse(app.alerts.firstMatch.exists, what)
        }
        for i in 0..<4 { drag((0.2 + 0.18 * Double(i), 0.38), (0.24 + 0.18 * Double(i), 0.4)) }
        XCTAssertTrue(go.waitForExistence(timeout: 8)); go.tap()
        XCTAssertTrue(tapFirst([app.buttons["editor.clean.cancel"]], timeout: 8), "it can be stopped")
        XCTAssertTrue(go.waitForExistence(timeout: 30), "the marks are still there"); go.tap()
        XCUIDevice.shared.press(.home); sleep(2); app.activate()
        cleaned("four places, interrupted")
        drag((0.4, 0.42), (0.6, 0.44)); XCTAssertTrue(go.waitForExistence(timeout: 8)); go.tap()
        cleaned("once more")
        shot("editor-cleaned-here")
        keep.tap(); sleep(1)
        check("Clean Up on the iPhone")
        XCTAssertTrue(tapFirst([app.buttons["editor.markup"]]))
        XCTAssertTrue(app.buttons["markup.done"].waitForExistence(timeout: 10)); sleep(1)
        for _ in 0..<6 { drag((some(0.2...0.8), some(0.3...0.6)), (some(0.2...0.8), some(0.3...0.6))) }
        shot("editor-markup")
        app.buttons["markup.done"].tap()
        XCTAssertTrue(app.buttons["markup.done"].waitForNonExistence(timeout: 6))
        check("drawing")
        gone("MarkupModel")
    }

    /// Saved, opened, changed and saved again
    func testSavingEdits() throws {
        openEditor()
        let edit = app.buttons["viewer.edit"], ready = app.images["editor.ready"], done = app.buttons["editor.done"], adjust = app.buttons["editor.mode.adjust"]
        drag((0.5, 0.85), (0.35, 0.85), .slow); sleep(1)
        for i in 0..<2 {
            XCTAssertTrue(done.waitForExistence(timeout: 10) && done.isEnabled, "round \(i): can be saved")
            done.tap()
            _ = tapFirst(["Modify", "Allow"].map { springboard.buttons[$0] }, timeout: 6)
            XCTAssertTrue(edit.waitForExistence(timeout: 90), "round \(i): saved")
            sleep(2); edit.tap()
            XCTAssertTrue(ready.waitForExistence(timeout: 40), "round \(i): opens again"); sleep(1)
            XCTAssertFalse(done.isEnabled, "round \(i): nothing changed yet")
            adjust.tap(); drag((0.5, 0.85), (i % 2 == 0 ? 0.65 : 0.35, 0.85), .slow); sleep(1)
        }
        shot("editor-saved")
        check("saved twice")
    }

    /// Extend and Reframe: the frame and the photo below it dragged in every direction, then made and saved
    func testTools() throws {
        launch()
        XCTAssertTrue(app.images["tile.sharp"].firstMatch.waitForExistence(timeout: 60)); sleep(3)
        at(0.5, 0.32).tap()
        let edit = app.buttons["viewer.edit"], ready = app.images["editor.ready"], done = app.buttons["editor.done"]
        let go = app.buttons["editor.clean.go"], close = app.buttons["editor.tool.close"], undo = app.buttons["Undo"].firstMatch
        XCTAssertTrue(edit.waitForExistence(timeout: 12)); sleep(1); intoEditor()
        XCTAssertTrue(app.buttons["editor.cancel"].isHittable, "nothing lies over Cancel")
        app.buttons["editor.mode.tools"].tap(); sleep(1)
        func reframe(_ what: String) {
            app.buttons["editor.tool.reframe"].tap()
            let photo = app.images["editor.reframe"]
            XCTAssertTrue(photo.waitForExistence(timeout: 20), what); sleep(1)
            func value() -> String { photo.value as? String ?? "?" }
            func point(_ x: Double, _ y: Double) -> XCUICoordinate { photo.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y)) }
            note("\(what): \(value())")
            point(0.5, 0.5).press(forDuration: 0.1, thenDragTo: point(0.7, 0.6), withVelocity: .slow, thenHoldForDuration: 0.2)
            sleep(1); note("\(what), dragged slowly: \(value())"); shot("tools-\(what.prefix(8))")
            XCTAssertNotEqual(value(), "Vertical 0, horizontal 0", "\(what): the photo follows the finger")
            XCTAssertTrue(go.exists, "\(what): can be applied")
            XCTAssertTrue(tapFirst([undo])); sleep(1)
            XCTAssertEqual(value(), "Vertical 0, horizontal 0", "\(what): taken back")
            for _ in 0..<5 { point(some(0.2...0.8), some(0.2...0.8)).press(forDuration: 0.03, thenDragTo: point(some(0.1...0.9), some(0.1...0.9)), withVelocity: .fast, thenHoldForDuration: 0) }
            photo.pinch(withScale: 1.6, velocity: 2); photo.rotate(0.4, withVelocity: 2); photo.pinch(withScale: 0.5, velocity: -2)
            sleep(1); note("\(what), 8 gestures: \(value())"); shot("tools-\(what.prefix(8))-wild")
            check(what)
        }
        reframe("reframe")
        XCTAssertTrue(go.waitForExistence(timeout: 5)); go.tap()
        XCTAssertTrue(app.buttons["editor.tool.extend"].waitForExistence(timeout: 60), "the photo is reframed"); sleep(1)
        XCTAssertFalse(app.alerts.firstMatch.exists)
        app.buttons["editor.tool.extend"].tap()
        let wide = app.images["editor.extend"]
        XCTAssertTrue(wide.waitForExistence(timeout: 20)); sleep(1)
        for _ in 0..<6 {
            wide.coordinate(withNormalizedOffset: CGVector(dx: some(0.1...0.9), dy: some(0.1...0.9)))
                .press(forDuration: 0.03, thenDragTo: wide.coordinate(withNormalizedOffset: CGVector(dx: some(0...1), dy: some(0...1))), withVelocity: .fast, thenHoldForDuration: 0)
        }
        // each side pulled out once
        for (x, y) in [(1.0, 0.5), (0, 0.5), (0.5, 1), (0.5, 0)] { wide.coordinate(withNormalizedOffset: CGVector(dx: 0.5 + (x - 0.5) * 0.74, dy: 0.5 + (y - 0.5) * 0.74)).press(forDuration: 0.05, thenDragTo: wide.coordinate(withNormalizedOffset: CGVector(dx: x, dy: y)), withVelocity: .default, thenHoldForDuration: 0); sleep(1) }
        shot("tools-extend")
        check("dragging the frame of Extend")
        if go.waitForExistence(timeout: 4) { go.tap() } else { close.tap() }
        XCTAssertTrue(app.buttons["editor.tool.reframe"].waitForExistence(timeout: 60), "the photo is extended"); sleep(1)
        XCTAssertFalse(app.alerts.firstMatch.exists)
        reframe("again after Extend")
        XCTAssertTrue(tapFirst([close])); sleep(1)
        shot("tools-end")
        XCTAssertTrue(done.isEnabled && done.isHittable, "Done can be tapped")
        done.tap()
        _ = tapFirst(["Modify", "Allow"].map { springboard.buttons[$0] }, timeout: 8)
        XCTAssertTrue(edit.waitForExistence(timeout: 90), "an extended photo is saved")
        sleep(2); shot("tools-saved")
        check("tools")
    }

    // MARK: Video

    func testVideo() throws {
        launch(["HR_VIEWER_SAMPLE": "video"])
        let edit = app.buttons["viewer.edit"], play = app.buttons["video.playback"], cancel = app.buttons["editor.cancel"], done = app.buttons["editor.done"]
        XCTAssertTrue(play.waitForExistence(timeout: 40)); sleep(2)
        let bar = app.sliders["video.progress"], p = spot(play), mute = spot(app.buttons["video.mute"]), bubble = spot(app.buttons["video.captions"])
        let progress = bar.frame
        func onBar(_ x: Double) -> XCUICoordinate { app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: progress.minX + progress.width * x, dy: progress.midY)) }
        for _ in 0..<8 { p.tap() }
        for _ in 0..<5 { onBar(some(0.05...0.95)).press(forDuration: 0.05, thenDragTo: onBar(some(0.05...0.95)), withVelocity: .fast, thenHoldForDuration: 0) }
        for _ in 0..<4 { mute.tap() }        // even: the sound is as before
        for _ in 0..<5 { bubble.tap() }      // odd: captions are on
        XCTAssertTrue(play.waitForExistence(timeout: 6) && play.isEnabled)
        sleep(7)
        check("playing, scrubbing, sound and captions")
        shot("video-viewer")
        let into = spot(edit)
        into.tap()
        let film = app.descendants(matching: .any)["editor.trim"]
        XCTAssertTrue(film.waitForExistence(timeout: 30)); sleep(1)
        let away = spot(cancel)
        for i in 0..<4 {
            let end = Date().addingTimeInterval(15)
            while cancel.exists, Date() < end { away.tap(); usleep(300_000) }
            XCTAssertTrue(edit.waitForExistence(timeout: 10), "round \(i): back in the viewer")
            usleep(400_000); into.tap()
            if i % 2 == 0 { XCTAssertTrue(film.waitForExistence(timeout: 30), "round \(i): the editor opens") }
        }
        XCTAssertTrue(film.waitForExistence(timeout: 30) && cancel.exists)
        gone("EditVideo", most: 2)
        check("4 times into the video editor and back")
        // trims in every direction while it plays
        let f = film.frame
        func onFilm(_ x: Double) -> XCUICoordinate { app.coordinate(withNormalizedOffset: .zero).withOffset(CGVector(dx: f.minX + f.width * x, dy: f.midY)) }
        let start = spot(app.buttons["editor.play"])
        for i in 0..<8 {
            if i % 3 == 0 { start.tap() }
            onFilm([0.015, 0.985, some(0.1...0.9)].randomElement(using: &dice)!).press(forDuration: 0.05, thenDragTo: onFilm(some(0...1)), withVelocity: .fast, thenHoldForDuration: 0)
        }
        shot("video-trims")
        check("trimming")
        let sound = spot(app.buttons["editor.sound"])
        for _ in 0..<5 { sound.tap() }       // odd: the sound is off
        XCTAssertTrue(done.isEnabled)
        for i in 0..<3 {
            XCTAssertTrue(tapFirst([app.buttons["editor.speed"]])); usleep(700_000)
            let rates = app.buttons.matching(NSPredicate(format: "label CONTAINS 'fps'"))
            if rates.count > 0 { rates.element(boundBy: i % rates.count).tap() } else { at(0.5, 0.97).tap() }
        }
        let tabs = ["video", "adjust", "filter", "crop"].map { spot(app.buttons["editor.mode.\($0)"]) }
        for _ in 0..<8 {
            tabs.randomElement(using: &dice)!.tap()
            if chance(0.4) { tapFirst([app.buttons["editor.play"]], timeout: 1) }
            if chance(0.4) { drag((0.5, 0.85), (some(0.2...0.8), 0.85)) }
        }
        check("tabs while it plays")
        shot("video-tabs")
        XCUIDevice.shared.press(.home); sleep(1); app.activate(); sleep(1)
        tabs[0].tap(); sleep(2)
        XCTAssertTrue(film.exists, "still in the editor after the Home button")
        XCTAssertTrue(done.isEnabled)
        done.tap()
        _ = tapFirst(["Modify", "Allow"].map { springboard.buttons[$0] }, timeout: 8)
        XCTAssertTrue(edit.waitForExistence(timeout: 180), "the video is saved")
        sleep(2)
        shot("video-saved")
        check("video saved")
    }

    // MARK: Collections

    func testCollections() throws {
        launch(["HR_TEST_TRASH": "sample", "HR_AGENTS_DEMO": "1"], ["-pinned", "hidden,trash,recentlySaved,favorites"])
        XCTAssertTrue(tapFirst([tab("Collections")], timeout: 30)); sleep(3)
        check("Collections open")
        var opened = Set<String>(), first = 0
        for round in 0..<2 {
            for _ in 0..<9 {
                let ids = app.buttons.matching(NSPredicate(format: "identifier BEGINSWITH 'section.' AND NOT identifier ENDSWITH '.pill' AND NOT identifier ENDSWITH '.fold'"))
                for i in 0..<ids.count {
                    let e = ids.element(boundBy: i)
                    guard e.exists, e.isHittable, e.frame.minY > 110, e.frame.maxY < app.frame.height * 0.86 else { continue }
                    let id = "\(round) \(e.identifier)"
                    guard opened.insert(id).inserted else { continue }
                    e.tap(); usleep(UInt32(some(100_000...900_000)))
                    if chance(0.6) { drag((0.5, 0.75), (0.5, 0.25)); drag((0.5, 0.3), (0.5, 0.8)) }
                    if chance(0.5) { drag((0.0, 0.5), (0.3, 0.5), .slow, hold: 0.1); sleep(1) }     // a swipe back that is given up
                    for _ in 0..<3 where !e.exists || !e.isHittable { tapFirst(back, timeout: 3); usleep(900_000) }
                    XCTAssertTrue(e.waitForExistence(timeout: 8), "\(id): back in Collections")
                }
                drag((0.5, 0.7), (0.5, 0.4), .slow)
            }
            check("round \(round + 1) through \(opened.count) pages")
            for _ in 0..<7 { drag((0.5, 0.3), (0.5, 0.9)) }
            if round == 0 { first = memory() }
        }
        XCTAssertGreaterThan(opened.count, 7, "the sections have pages: \(opened)")
        let last = memory()
        XCTAssertLessThan(last - first, 250, "memory grows with every page: \(first) → \(last) MB")
        // a pinned page opened and closed before it has grown out of its tile
        for i in 0..<6 {
            let pin = app.buttons["pin.\(["recentlySaved", "favorites", "trash"][i % 3])"]
            XCTAssertTrue(tapFirst([pin], timeout: 8), "round \(i)")
            usleep(UInt32(some(0...700_000)))
            for _ in 0..<3 where !pin.isHittable { tapFirst(back, timeout: 3); usleep(700_000) }
        }
        check("pinned pages")
        let title = app.staticTexts["collections.title"]
        XCTAssertTrue(title.exists && title.frame.height > 30, "the large title is still there")
        for _ in 0..<5 { drag((0.5, 0.8), (0.5, 0.15)) }
        for _ in 0..<7 { drag((0.5, 0.2), (0.5, 0.9)) }
        check("flinging through Collections")
        shot("collections-end")
    }

    /// Every swipe from the left edge goes back: four as iOS takes them, then two it is made to lose (the page closes itself).
    func testSwipesBack() throws {
        continueAfterFailure = true
        for (deaf, rounds) in [(false, 4), (true, 2)] {
            launch(["HR_TEST_TRASH": "sample", "HR_DEAF_SWIPE": deaf ? "1" : "0"], ["-pinned", "hidden,trash,recentlySaved,favorites"])
            // The Library may open with its tabs folded into the time scale; its button unfolds them, as for a person.
            if !tapFirst([tab("Collections")], timeout: 8) {
                shot("tabs-folded-\(deaf)"); note("the tabs are folded after the start")
                tapFirst([app.buttons["library.newest"]]); tapFirst([tab("Collections")], timeout: 10)
            }
            guard app.buttons["pin.hidden"].waitForExistence(timeout: 15) else { XCTFail("Collections did not open"); return }
            sleep(3)
            for i in 0..<rounds {
                let hidden = i % 2 == 0, pin = app.buttons["pin.\(hidden ? "hidden" : "recentlySaved")"]
                XCTAssertTrue(tapFirst([pin], timeout: 8), "round \(i): the tile")
                // the page must be there first: a swipe before that belongs to Collections
                XCTAssertTrue(back[0].waitForExistence(timeout: 15), "round \(i): the page")
                if hidden {
                    XCTAssertTrue(tapFirst([app.buttons["privateAlbum.unlock"]], timeout: 8), "round \(i): the lock")
                    XCTAssertTrue(app.descendants(matching: .any)["hidden.status"].waitForExistence(timeout: 8))
                }
                sleep(2)
                at(0, 0.5).press(forDuration: 0.05, thenDragTo: at(0.9, 0.5), withVelocity: 500, thenHoldForDuration: 0)
                let gone = pin.waitForExistence(timeout: 6) && pin.isHittable
                XCTAssertTrue(gone, "\(deaf ? "missed by iOS, " : "")round \(i): the swipe from the edge must go back")
                if !gone { shot("swipe-\(deaf)-\(i)"); tapFirst(back) }
                sleep(1)
            }
            check(deaf ? "swiping back, missed by iOS" : "swiping back")
        }
    }

    /// Styles, Customize and back, again and again: a finger opens the panel, closes it, and Undo really takes something back.
    /// By the place of the buttons, not by `isHittable`: once the panel has closed, XCTest goes on saying "not hittable" for up to
    /// 20 s, while iOS itself finds the buttons there after a second, for touches and for VoiceOver (asked inside the app).
    func testCustomizeAndBack() throws {
        continueAfterFailure = true
        openEditor(["HR_EDIT_SAMPLE": "1"])
        guard tapFirst([app.buttons["editor.mode.styles"]], timeout: 15) else { return XCTFail("no Styles") }
        sleep(1)
        XCTAssertTrue(tapFirst([app.buttons["editor.style.vibrant"]])); sleep(1)
        let customize = spot(app.buttons["editor.style.customize"]), undo = spot(app.buttons["editor.undo"]), photo = at(0.5, 0.44)
        let close = app.buttons["editor.style.close"], redo = app.buttons["editor.redo"]
        var lost = 0
        // iOS loses a touch now and then on a busy Mac: a second one is allowed, and counted
        func press(_ p: XCUICoordinate, _ worked: () -> Bool) -> Bool {
            for n in 0..<2 { p.tap(); if worked() { lost += n; return true } }
            return false
        }
        for i in 0..<6 {
            guard press(customize, { close.waitForExistence(timeout: 5) }) else { shot("customize-\(i)"); XCTFail("round \(i): Customize does not open"); break }
            sleep(1)
            // sometimes something is set, sometimes it is closed at once
            if i % 3 == 0 {
                let field = app.descendants(matching: .any)["editor.style.pad"].firstMatch, middle = field.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
                middle.press(forDuration: 0.05, thenDragTo: field.coordinate(withNormalizedOffset: CGVector(dx: some(0.1...0.3), dy: some(0.1...0.9)))); sleep(1)
            }
            guard press(photo, { close.waitForNonExistence(timeout: 5) }) else { shot("customize-\(i)"); XCTFail("round \(i): the panel does not close"); break }
            sleep(1)
            XCTAssertTrue(app.buttons["editor.mode.crop"].isHittable, "round \(i): the tabs are back")
            guard i % 3 == 0 else { continue }
            XCTAssertFalse(redo.isEnabled, "round \(i): something new was set")
            XCTAssertTrue(press(undo) { let end = Date().addingTimeInterval(5); while !redo.isEnabled, Date() < end { usleep(200_000) }; return redo.isEnabled }, "round \(i): Undo takes it back")
        }
        note("customizing a style: \(lost) touches lost by iOS")
        XCTAssertLessThan(lost, 3, "touches get lost far too often")
        check("customizing a style")
    }

    /// Typed and deleted quickly
    func testSearch() throws {
        launch()
        XCTAssertTrue(app.images["tile.sharp"].firstMatch.waitForExistence(timeout: 60)); sleep(3)
        XCTAssertTrue(tapFirst([app.buttons["tabs.search"], tab("Search")])); _ = tapFirst([app.buttons["Continue"]], timeout: 2)
        let field = app.searchFields.firstMatch
        XCTAssertTrue(field.waitForExistence(timeout: 8))
        for s in ["receipt", "a", "zzzzzzzzzzzzzzzzzzzz", "🐶🏖️", "2024 july beach", "%_'\"\\"] {
            if !app.keyboards.firstMatch.exists { field.tap() }
            field.typeText(s)
            field.typeText(String(repeating: XCUIKeyboardKey.delete.rawValue, count: s.count))
        }
        check("searching")
        shot("search-end")
    }

    // MARK: At random

    /// 120 taps, swipes and holds anywhere. The same every time (the seed and the number are fixed), so what fails can be repeated: it
    /// used to go on for five minutes, and how far it came depended on the Mac.
    func testAtRandom() throws {
        launch(["HR_AGENTS_DEMO": "1"], ["-pinned", "favorites,recentlySaved,trash,videos"])
        XCTAssertTrue(app.images["tile.sharp"].firstMatch.waitForExistence(timeout: 60)); sleep(3)
        var n = 0, returns = 0
        while n < 120 {
            for _ in 0..<12 {
                n += 1
                let a = (some(0.02...0.98), some(0.05...0.97)), b = (some(0.02...0.98), some(0.05...0.97))
                switch some(0...1) {
                case ..<0.62: at(a.0, a.1).tap()
                case ..<0.82: drag(a, b)
                // too short for a menu: with one open XCTest waits 60 s twice (menus: testLibrary and the walkthrough)
                case ..<0.88: at(a.0, a.1).press(forDuration: 0.3)
                case ..<0.93: at(a.0, a.1).doubleTap()
                case ..<0.97: drag((0, 0.5), (0.8, 0.5))                                 // back
                default: drag((0.5, 0.3), (0.5, 0.9))                                     // close a sheet or a photo
                }
            }
            // questions of iOS are never answered with yes
            for t in ["Don’t Allow", "Don't Allow", "Cancel"] where springboard.buttons[t].exists { springboard.buttons[t].tap(); break }
            if app.state == .notRunning { shot("random-crash"); XCTFail("crashed after \(n) actions"); return }
            if app.state != .runningForeground { returns += 1; app.activate(); sleep(1) }
            if n % 60 == 0 { check("\(n) random actions"); shot("random-\(n)") }
        }
        // whatever is open now: the app can be left, returned to and used
        XCUIDevice.shared.press(.home); sleep(1); app.activate(); sleep(2)
        check("\(n) random actions, \(returns) times back from other apps")
        shot("random-end")
    }

    // MARK: Hiding

    /// 300 photos freed long ago, hidden, with a restart and a break in the connection (`HiddenSelfTest.crowd`)
    func testHidingHundreds() throws {
        let result = "/tmp/hr-hidden.json"
        try? FileManager.default.removeItem(atPath: result)
        func read() -> [String: Any]? { FileManager.default.contents(atPath: result).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] } }
        launch(["HR_TEST_HIDDEN": "1", "HR_TEST_HIDDEN_MANY": "300"])
        let begin = Date()
        var last: [String: Any] = [:], questions = 0, step = ""
        while Date().timeIntervalSince(begin) < 1100 {
            if let r = read() { last = r }
            if last["done"] as? Bool == true { break }
            if let s = last["step"] as? String, s != step { step = s; note("\(Int(Date().timeIntervalSince(begin))) s: \(s)") }
            let ask = [springboard.alerts.buttons["Delete"], app.alerts.buttons["Delete"], springboard.buttons["Delete"]]
            if let b = ask.first(where: { $0.exists && $0.isHittable }) { b.tap(); questions += 1; sleep(1) }
            usleep(400_000)
        }
        let passed = last["passed"] as? [String] ?? [], failed = last["failed"] as? [String] ?? []
        note("hiding hundreds: \(Int(Date().timeIntervalSince(begin))) s, \(questions) questions of iOS")
        passed.forEach { note("ok \($0)") }; failed.forEach { note("FAILED \($0)") }
        shot("hiding-end")
        // first, and in these words: test-report.py does not forgive it, even if a second try passes
        XCTAssertTrue(failed.isEmpty, "the app's own check failed: " + failed.joined(separator: " | "))
        XCTAssertEqual(last["done"] as? Bool, true, "not finished: \(last["step"] ?? "?")")
        XCTAssertGreaterThan(passed.count, 6)
        check("hiding hundreds")
    }
}
