import XCTest
import UIKit

/// What the app is doing is said under "Library", and goes on being said after the app was left.
final class WorkTests: XCTestCase {
    private let dir = "/tmp/hr-shots"
    private func shot(_ name: String) {
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try? XCUIScreen.main.screenshot().pngRepresentation.write(to: URL(fileURLWithPath: "\(dir)/\(name).png"))
    }

    /// What can be seen, in a few greys: a part of the screen (in points), and all of it
    private func look(_ part: CGRect) -> (part: [UInt8], all: [UInt8]) {
        func greys(_ image: CGImage, _ w: Int, _ h: Int) -> [UInt8] {
            var grey = [UInt8](repeating: 0, count: w * h)
            grey.withUnsafeMutableBytes { p in
                let c = CGContext(data: p.baseAddress, width: w, height: h, bitsPerComponent: 8, bytesPerRow: w,
                                  space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue)
                c?.interpolationQuality = .medium
                c?.draw(image, in: CGRect(x: 0, y: 0, width: w, height: h))
            }
            return grey
        }
        let picture = XCUIScreen.main.screenshot().image
        guard let image = picture.cgImage else { return ([], []) }
        let s = CGFloat(image.width) / picture.size.width
        let cut = image.cropping(to: CGRect(x: part.minX * s, y: part.minY * s, width: part.width * s, height: part.height * s))
        return (cut.map { greys($0, 44, 8) } ?? [], greys(image, 24, 52))
    }

    /// After `activate()` XCTest calls the app idle while iOS is still opening it (seen on CI over 15 s later): the Home Screen or the
    /// long form of the Dynamic Island (down to 127 pt, the status line is at 105–123 pt) can lie over it, and a tap goes nowhere.
    /// Nobody taps a line that is not to be seen yet: wait until it looks as before the app was left and nothing moves.
    /// Only waits and says how long; whether the tap works is for the test to check.
    private func waitUntilSeen(_ part: CGRect, as before: [UInt8]) {
        func apart(_ a: [UInt8], _ b: [UInt8]) -> [Int] { a.isEmpty || a.count != b.count ? [255] : zip(a, b).map { abs(Int($0) - Int($1)) } }
        let start = Date()
        var last: [UInt8] = [], seen = false
        while !seen, Date().timeIntervalSince(start) < 60 {
            let now = look(part), off = apart(now.part, before)
            // measured on CI: 0 once it is back, 70 and more with the Home Screen or the Dynamic Island in its place
            seen = off.reduce(0, +) < off.count * 6 && (apart(now.all, last).max() ?? 255) < 8
            last = now.all
            if !seen { usleep(300_000) }
        }
        print(String(format: "status line %@ %.1f s after the return", seen ? "seen" : "NOT SEEN", Date().timeIntervalSince(start)))
    }

    @MainActor
    func testBackupIsSaidUnderLibrary() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchEnvironment = ["FOTOS_BACKUP_DEMO": "uploading"]
        app.launch()
        let later = app.buttons.matching(NSPredicate(format: "label ==[c] 'Not Now'")).firstMatch
        if later.waitForExistence(timeout: 6) { later.tap() }
        let line = app.staticTexts["library.subtitle"]
        XCTAssertTrue(line.waitForExistence(timeout: 20))
        let says = NSPredicate(format: "label CONTAINS[c] 'Backing Up'")
        XCTAssertEqual(XCTWaiter.wait(for: [expectation(for: says, evaluatedWith: line)], timeout: 15), .completed, "the running backup should be named: \(line.label)")
        shot("20-status-line")
        sleep(6)   // the app's own Live Activity (the simulator has no continued processing)
        let place = line.frame, before = look(place).part
        // out of the app: Dynamic Island, then its long form
        XCUIDevice.shared.press(.home)
        sleep(3); shot("21-live-activity")
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.028)).press(forDuration: 1.2)
        sleep(2); shot("22-live-activity-expanded")
        app.activate()
        XCTAssertTrue(line.waitForExistence(timeout: 10))
        waitUntilSeen(place, as: before)
        shot("22a-returned")      // what the tap meets
        XCTAssertEqual(XCTWaiter.wait(for: [expectation(for: says, evaluatedWith: line)], timeout: 5), .completed, "still named after the return: \(line.label)")
        line.tap()                // once: a tap that does nothing is a fault
        XCTAssertTrue(app.navigationBars["Backup"].waitForExistence(timeout: 8), "the line leads to the backup page")
        let row = app.descendants(matching: .any)["backup.background"].firstMatch
        for _ in 0..<4 where !(row.exists && row.isHittable) { app.swipeUp() }
        XCTAssertTrue(app.switches["background.continue"].waitForExistence(timeout: 8))
        XCTAssertTrue(app.switches["background.notify"].exists)
        row.coordinate(withNormalizedOffset: CGVector(dx: 0.85, dy: 0.5)).tap()
        XCTAssertTrue(app.navigationBars["Recent Activity"].waitForExistence(timeout: 8))
        sleep(1); shot("23-background-activity")
    }

    /// The first start: Photos reports a change right after the first look at the library, and the second look takes long
    /// (two minutes here). The photos of the first one have to be there meanwhile, not an empty page.
    @MainActor
    func testPhotosWhileTheLibraryIsReadAgain() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-backup.consented", "YES"]
        app.launchEnvironment = ["HR_SLOW_INDEX": "1"]
        app.launch()
        let there = app.images["tile.sharp"].firstMatch.waitForExistence(timeout: 60)
        shot("45-library-read-again")
        XCTAssertTrue(there, "the photos of the first look are shown while the second one runs")
        app.terminate()
    }

    /// The page "What's New in Fotos": after an update, once
    @MainActor
    func testWhatsNewAfterAnUpdate() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-backup.consented", "YES", "-whatsnew.seen", "1"]      // as after an update from an older version
        app.launchEnvironment = ["HR_WHATS_NEW": "1"]
        app.launch()
        let go = app.buttons["whatsnew.continue"]
        XCTAssertTrue(go.waitForExistence(timeout: 40), "shown once after an update")
        sleep(1); shot("34-whats-new")
        let title = app.staticTexts["whatsnew.title"]
        XCTAssertEqual(title.label, "What’s New in Fotos")
        XCTAssertEqual(title.frame.minX, 38, accuracy: 2); XCTAssertEqual(go.frame.height, 52, accuracy: 4, "the button is as high as Photos'")
        go.tap()
        XCTAssertTrue(go.waitForNonExistence(timeout: 10))
        app.terminate(); app.launchArguments = ["-backup.consented", "YES"]; app.launch()
        XCTAssertTrue(app.buttons["library.select"].waitForExistence(timeout: 40)); sleep(6)
        XCTAssertFalse(go.exists, "once per version")
    }

    /// The very first start: what the app can do, then the question about the backup
    @MainActor
    func testWelcome() throws {
        continueAfterFailure = false
        let app = XCUIApplication()
        app.launchArguments = ["-backup.consented", "NO", "-whatsnew.seen", "0"]
        app.launchEnvironment = ["HR_WHATS_NEW": "1"]
        app.launch()
        let go = app.buttons["whatsnew.continue"]
        XCTAssertTrue(go.waitForExistence(timeout: 40))
        XCTAssertEqual(app.staticTexts["whatsnew.title"].label, "Welcome to Fotos")
        sleep(1); shot("35-welcome"); app.swipeUp(); sleep(1); shot("35-welcome-end")
        go.tap()
        XCTAssertTrue(app.buttons.matching(NSPredicate(format: "label ==[c] 'Not Now'")).firstMatch.waitForExistence(timeout: 12), "the backup asks after it")
        sleep(1); shot("36-backup-asks")
    }

    /// The menu behind the profile picture: a newer version is said there and marked on the picture, the account under the name,
    /// what is about the app on a page of its own, Disconnect at the very end
    @MainActor
    func testMenuAndUpdate() throws {
        continueAfterFailure = false
        let app = XCUIApplication(), any = app.descendants(matching: .any)
        app.launchArguments = ["-backup.consented", "YES"]
        app.launchEnvironment = ["HR_NEWER": "v9.1", "HR_ACCOUNT_SAMPLE": "you@example.com"]
        app.launch()
        XCTAssertTrue(app.tabBars.buttons["Collections"].waitForExistence(timeout: 40)); sleep(3)
        app.tabBars.buttons["Collections"].tap()
        let me = app.buttons["collections.account"]
        XCTAssertTrue(me.waitForExistence(timeout: 12)); sleep(2)
        XCTAssertEqual(me.label, "Account, update available")
        shot("37-update-mark"); me.tap()
        XCTAssertTrue(any["account.update"].firstMatch.waitForExistence(timeout: 8), "the newer version is said")
        let mail = app.staticTexts["you@example.com"], again = app.buttons["account.refresh"]
        XCTAssertTrue(mail.exists && again.isHittable)
        XCTAssertEqual(mail.frame.midX, app.frame.midX, accuracy: 3, "the address stands in the middle")
        XCTAssertEqual(mail.frame.midY, again.frame.midY, accuracy: 3)
        sleep(1); shot("38-menu"); again.tap()
        let about = any["account.about"].firstMatch, end = app.buttons["drime.disconnect"]
        for _ in 0..<4 where !(end.exists && end.isHittable) { app.swipeUp() }
        XCTAssertTrue(end.isHittable); sleep(1); shot("39-menu-end")
        XCTAssertGreaterThan(end.frame.minY, about.frame.maxY, "Disconnect comes last")
        about.tap()
        XCTAssertTrue(any["account.log"].firstMatch.waitForExistence(timeout: 20), "the log is ready")
        for id in ["settings.support", "about.star", "about.author", "account.news"] { XCTAssertTrue(any[id].firstMatch.exists, id) }
        XCTAssertTrue(any["settings.support"].firstMatch.isHittable && any["about.star"].firstMatch.isHittable, "both can be tapped")
        XCTAssertEqual(any["settings.support"].firstMatch.frame.width, any["about.star"].firstMatch.frame.width, accuracy: 2, "equally wide")
        XCTAssertEqual(any["settings.support"].firstMatch.frame.midY, any["about.star"].firstMatch.frame.midY, accuracy: 2, "side by side")
        sleep(1); shot("40-about")
        any["account.news"].firstMatch.tap(); sleep(2); shot("41-news")
    }

    /// A finger in the middle of it until that has an effect. iOS loses a touch now and then on a busy Mac: a second one is allowed.
    private func press(_ e: XCUIElement, _ worked: () -> Bool) -> Bool {
        for _ in 0..<2 { e.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap(); if worked() { return true } }
        return false
    }

    /// The Portrait and the Live page of the editor, with depth and motion made up by the app
    @MainActor
    func testPortraitAndLive() throws {
        let app = XCUIApplication(), springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        app.launchEnvironment = ["HR_EDIT_SAMPLE": "1", "HR_EDIT_LINGER": "2.5"]       // what only a finger shows stays long enough for a picture
        app.launchArguments = ["-analysis.enabled", "<false/>"]      // else the Mac is too busy for a finger's touches
        app.launch()
        let later = app.buttons.matching(NSPredicate(format: "label ==[c] 'Not Now'")).firstMatch
        if later.waitForExistence(timeout: 6) { later.tap() }
        XCTAssertTrue(app.images["tile.sharp"].firstMatch.waitForExistence(timeout: 60)); sleep(3)
        // The test of hiding leaves photos that are only in its made-up Drime: they have no picture and can't be edited here
        let target = CGPoint(x: app.frame.width * 0.5, y: app.frame.height * 0.32)
        func away(_ e: XCUIElement) -> CGFloat { hypot(e.frame.midX - target.x, e.frame.midY - target.y) }
        let photos = app.images.matching(NSPredicate(format: "identifier == 'tile.sharp' AND NOT label BEGINSWITH 'Video'")).allElementsBoundByIndex
        guard let photo = photos.filter { $0.isHittable }.min(by: { away($0) < away($1) }) else { return XCTFail("a photo with its picture") }
        photo.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        let edit = app.buttons["viewer.edit"], ready = app.images["editor.ready"], done = app.buttons["editor.done"]
        XCTAssertTrue(edit.waitForExistence(timeout: 12)); sleep(1); edit.tap()
        XCTAssertTrue(ready.waitForExistence(timeout: 30))
        let portrait = app.buttons["editor.mode.portrait"], live = app.buttons["editor.mode.live"]
        XCTAssertTrue(portrait.waitForExistence(timeout: 10) && live.exists)
        // the order of Photos: Portrait, Styles, Live, Adjust, Crop, Tools; a photo taken with styles has no Filters
        XCTAssertFalse(app.buttons["editor.mode.filter"].exists)
        let order = ["portrait", "styles", "live", "adjust", "crop", "tools"].map { app.buttons["editor.mode.\($0)"].frame.minX }
        XCTAssertEqual(order, order.sorted(), "the tabs stand as in Photos")

        portrait.tap(); sleep(1)
        shot("30-portrait")
        let on = app.descendants(matching: .any)["editor.portrait"].firstMatch, number = app.staticTexts["editor.aperture"], dial = app.descendants(matching: .any)["editor.aperture.dial"].firstMatch
        XCTAssertEqual(number.label, "OFF", "at the end of the ruler")
        on.tap(); sleep(1)
        XCTAssertEqual(number.label, "ƒ2.8", "as it was taken")
        XCTAssertTrue(done.isEnabled, "Portrait is on")
        let middle = dial.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.6))
        middle.press(forDuration: 0.05, thenDragTo: middle.withOffset(CGVector(dx: 75, dy: 0)), withVelocity: .slow, thenHoldForDuration: 0.2)
        shot("30-portrait-depth-finger")
        XCTAssertNotEqual(number.label, "ƒ2.8", "the ruler sets the aperture")
        sleep(4)
        XCTAssertTrue(app.buttons["editor.cancel"].isHittable, "the bars are back")
        ready.coordinate(withNormalizedOffset: CGVector(dx: 0.3, dy: 0.4)).tap(); sleep(2)
        shot("30a-portrait-depth")
        app.buttons["editor.portrait.light"].tap(); sleep(1)
        let wheel = app.descendants(matching: .any)["editor.light"].firstMatch
        XCTAssertTrue(wheel.waitForExistence(timeout: 5))
        let natural = wheel.value as? String
        let top = wheel.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.55))
        top.press(forDuration: 0.05, thenDragTo: top.withOffset(CGVector(dx: -106, dy: 0)), withVelocity: .slow, thenHoldForDuration: 0.2)
        shot("30b-portrait-light-finger"); sleep(4)
        shot("30b-portrait-light")
        XCTAssertEqual(wheel.value as? String, "CONTOUR LIGHT", "two lamps further")
        XCTAssertNotEqual(natural, wheel.value as? String)
        top.withOffset(CGVector(dx: 48, dy: 0)).tap(); sleep(5)
        XCTAssertEqual(wheel.value as? String, "STAGE LIGHT", "a tap on the next lamp")
        shot("30c-portrait-stage")

        // Styles: the strip, Customize with its field and the palette, and back
        app.buttons["editor.mode.styles"].tap(); sleep(1)
        shot("33-styles")
        let vibrant = app.buttons["editor.style.vibrant"], customize = app.buttons["editor.style.customize"]
        XCTAssertTrue(vibrant.waitForExistence(timeout: 5) && app.buttons["editor.style.standard"].isSelected)
        let standard = app.buttons["editor.style.standard"]
        for _ in 0..<10 where abs(standard.frame.midX - app.frame.midX) > 3 { usleep(500_000) }      // a slow Mac takes its time
        XCTAssertEqual(standard.frame.midX, app.frame.midX, accuracy: 3, "the chosen one stands in the middle")
        vibrant.tap(); sleep(2)
        XCTAssertTrue(vibrant.isSelected); XCTAssertEqual(vibrant.frame.midX, app.frame.midX, accuracy: 3)
        shot("33a-styles-vibrant")
        customize.tap(); sleep(1)
        let pad = app.descendants(matching: .any)["editor.style.pad"].firstMatch, reset = app.buttons["editor.style.reset"], close = app.buttons["editor.style.close"]
        func set(_ n: String) -> String? { app.descendants(matching: .any)["editor.style.\(n)"].firstMatch.value as? String }
        XCTAssertTrue(pad.waitForExistence(timeout: 5)); XCTAssertFalse(reset.isEnabled, "nothing set yet")
        XCTAssertFalse(app.buttons["editor.mode.crop"].isHittable, "only the field is left")
        shot("33b-styles-customize")
        pad.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).press(forDuration: 0.05, thenDragTo: pad.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.2)), withVelocity: .slow, thenHoldForDuration: 0.2)
        shot("33c-styles-field-finger"); sleep(3)
        XCTAssertNotEqual(set("tone"), "0"); XCTAssertNotEqual(set("color"), "0"); XCTAssertEqual(set("palette"), "100")
        let ruler = app.descendants(matching: .any)["editor.style.ruler"].firstMatch.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5))
        ruler.press(forDuration: 0.05, thenDragTo: ruler.withOffset(CGVector(dx: 110, dy: 0)), withVelocity: .slow, thenHoldForDuration: 0.2)
        shot("33d-styles-palette-finger"); sleep(4)
        XCTAssertNotEqual(set("palette"), "100", "the palette can be dragged")
        shot("33e-styles-set")
        close.tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 10) && customize.waitForExistence(timeout: 10), "the strip is back"); sleep(1)
        XCTAssertTrue(app.buttons["editor.mode.crop"].isHittable, "the tabs are back")
        // A finger on it, not `isHittable`: once the panel has closed, XCTest goes on saying "not hittable" for up to 20 s, while
        // iOS itself finds the button there after a second, for touches and for VoiceOver (asked inside the app, 27 of 27 times).
        XCTAssertTrue(press(customize) { reset.waitForExistence(timeout: 5) }, "Customize opens again")
        XCTAssertTrue(reset.isEnabled); reset.tap(); sleep(1)
        XCTAssertEqual(set("tone"), "0"); XCTAssertEqual(set("palette"), "100")
        close.tap()
        XCTAssertTrue(close.waitForNonExistence(timeout: 10)); sleep(1)
        app.buttons["editor.undo"].coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.5)).tap()
        XCTAssertTrue(app.staticTexts["editor.undo.note"].waitForExistence(timeout: 3), "says what was taken back")
        shot("33f-styles-undo"); sleep(2)
        XCTAssertTrue(vibrant.isSelected)

        live.tap(); sleep(3)
        let frames = app.descendants(matching: .any)["editor.live.frames"].firstMatch, key = app.buttons["editor.live.key"]
        XCTAssertTrue(frames.waitForExistence(timeout: 10))
        for _ in 0..<20 where frames.value as? String == "Loading" { sleep(1) }
        XCTAssertEqual(frames.value as? String, "Original", "the pictures of the motion are there")
        shot("31-live")
        XCTAssertFalse(key.exists, "nothing else chosen yet")
        let gap = live.frame.minY - frames.frame.maxY
        XCTAssertTrue(gap > 0 && gap < 60, "the frames stand just above the tabs: \(gap)")
        frames.coordinate(withNormalizedOffset: CGVector(dx: 0.8, dy: 0.5)).tap(); sleep(2)
        XCTAssertTrue(key.waitForExistence(timeout: 5), "another frame can become the key photo")
        shot("31a-live-frame")
        XCTAssertEqual(frames.value as? String, "Original", "only looked at so far")
        key.tap(); sleep(2)
        XCTAssertFalse(key.exists)
        XCTAssertNotEqual(frames.value as? String, "Original")
        app.buttons["editor.live.sound"].tap()
        let tag = app.descendants(matching: .any)["editor.live"].firstMatch
        tag.tap(); sleep(1)
        XCTAssertFalse(app.buttons["editor.live.sound"].isEnabled, "a still photo has no sound")
        shot("31b-live-off")
        tag.tap(); sleep(1)
        // saved, and opened again as it was left
        done.tap()
        for name in ["Modify", "Allow"] where springboard.buttons[name].waitForExistence(timeout: 4) { springboard.buttons[name].tap(); break }
        XCTAssertTrue(edit.waitForExistence(timeout: 90), "saved"); sleep(2); edit.tap()
        XCTAssertTrue(ready.waitForExistence(timeout: 40)); sleep(1)
        XCTAssertFalse(done.isEnabled, "nothing changed yet")
        portrait.tap(); sleep(1)
        XCTAssertTrue(app.buttons["editor.portrait.light"].exists && app.staticTexts["editor.aperture"].exists)
        XCTAssertNotEqual(number.label, "ƒ2.8", "the aperture is remembered")
        shot("32-portrait-again")
        app.buttons["editor.cancel"].tap()
        XCTAssertTrue(edit.waitForExistence(timeout: 10))
    }
}
