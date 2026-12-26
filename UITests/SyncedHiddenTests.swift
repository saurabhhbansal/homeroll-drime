import UIKit
import XCTest

/// Hidden photos. Runs after `SmokeTests`, whose first steps need the untouched library. No Drime account involved.
final class SyncedHiddenTests: XCTestCase {
    private let dir = "/tmp/hr-shots"
    private let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")

    @discardableResult
    private func shot(_ name: String) -> UIImage {
        let s = XCUIScreen.main.screenshot()
        try? FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try? s.pngRepresentation.write(to: URL(fileURLWithPath: "\(dir)/\(name).png"))
        return s.image
    }

    private func tapFirst(_ q: [XCUIElement], timeout: TimeInterval = 8) -> Bool {
        let end = Date().addingTimeInterval(timeout)
        while Date() < end {
            if let e = q.first(where: { $0.exists && $0.isHittable }) { e.tap(); return true }
            usleep(250_000)
        }
        return false
    }

    private func allowPhotos() {
        _ = tapFirst(["Allow Full Access", "Allow Access to All Photos"].map { springboard.buttons[$0] }, timeout: 4)
    }

    /// Share of the screen in the cyan of the sample picture's end bands, in percent
    private func cyan(_ image: UIImage) throws -> Int {
        let img = try XCTUnwrap(image.cgImage)
        let ctx = try XCTUnwrap(CGContext(data: nil, width: 100, height: 200, bitsPerComponent: 8, bytesPerRow: 400,
                                          space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue))
        ctx.draw(img, in: CGRect(x: 0, y: 0, width: 100, height: 200))
        let p = try XCTUnwrap(ctx.data).assumingMemoryBound(to: UInt8.self)
        return (0..<20_000).filter { p[4 * $0] < 85 && p[4 * $0 + 1] > 145 && p[4 * $0 + 2] > 150 }.count * 100 / 20_000
    }

    /// The unlocked Hidden album is left with a photo, then with a slideshow open: the app switcher shows neither, and
    /// coming back shows the locked album.
    func testAppSwitcherAndReturn() throws {
        try XCTSkipUnless(FileManager.default.fileExists(atPath: "/tmp/hr-tall.png"), "The sample picture is made by the workflow")
        let app = XCUIApplication()
        app.launchArguments = ["-pinned", "hidden,trash,favorites"]
        app.launchEnvironment = ["HR_TEST_ALBUM_AUTH": "manual", "HR_VIEWER_SAMPLE": "cloud"]
        app.launch()
        allowPhotos()
        _ = tapFirst([app.buttons["Not now"], app.buttons["Not Now"]], timeout: 3)
        let more = app.buttons["viewer.more"], fixture = app.images["fixture.cloudPhoto"], unlock = app.buttons["privateAlbum.unlock"]
        XCTAssertTrue(tapFirst([more], timeout: 15))
        XCTAssertTrue(tapFirst([app.buttons["Hide"]]))
        XCTAssertTrue(tapFirst([app.buttons["Hide Photo"]]))
        XCTAssertTrue(more.waitForNonExistence(timeout: 12))
        XCTAssertTrue(tapFirst([app.tabBars.buttons["Collections"], app.buttons["Collections"]], timeout: 12))
        XCTAssertTrue(tapFirst([app.buttons["pin.hidden"]], timeout: 10))

        for (i, slideshow) in [false, true].enumerated() {
            let name = slideshow ? "slideshow" : "photo"
            XCTAssertTrue(unlock.waitForExistence(timeout: 10), "Hidden asks first (\(name))")
            XCTAssertFalse(fixture.exists)
            XCTAssertTrue(tapFirst([unlock]))
            XCTAssertTrue(fixture.waitForExistence(timeout: 10))
            if slideshow {
                // from the album itself: select the photo, then "…"
                XCTAssertTrue(tapFirst([app.buttons["collection.select"]]))
                XCTAssertTrue(app.buttons["collection.cancel"].waitForExistence(timeout: 8))
                XCTAssertTrue(tapFirst([fixture]))
                XCTAssertTrue(tapFirst([app.navigationBars.buttons["Mehr"], app.navigationBars.buttons["More"], app.buttons["Mehr"], app.buttons["More"]]))
                XCTAssertTrue(tapFirst([app.buttons["Slideshow"], app.buttons["Start Slideshow"]]), "The menu of the selection")
                sleep(2)
            } else {
                XCTAssertTrue(tapFirst([fixture]))
                XCTAssertTrue(more.waitForExistence(timeout: 10))
            }
            sleep(1)
            XCTAssertGreaterThan(try cyan(shot("18-\(i)-open-\(name)")), 5, "The hidden photo is on screen before the app is left")

            // like a person: swipe up from the bottom edge and hold
            let bottom = springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.999))
            bottom.press(forDuration: 0.05, thenDragTo: springboard.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0.55)),
                         withVelocity: .slow, thenHoldForDuration: 1)
            sleep(2)
            XCTAssertEqual(try cyan(shot("18-\(i)-switcher-\(name)")), 0, "The app switcher must not show the hidden photo")
            app.activate()
            sleep(1)
            XCUIDevice.shared.press(.home)
            XCTAssertTrue(app.wait(for: .runningBackground, timeout: 10) || app.wait(for: .runningBackgroundSuspended, timeout: 5))
            sleep(1)
            app.activate()
            sleep(2)
            XCTAssertEqual(try cyan(shot("18-\(i)-returned-\(name)")), 0, "Nothing of it is on screen after returning")
            XCTAssertFalse(fixture.exists)
        }

        XCTAssertTrue(tapFirst([unlock]))
        XCTAssertTrue(tapFirst([fixture], timeout: 10))
        XCTAssertTrue(tapFirst([more], timeout: 10))
        XCTAssertTrue(tapFirst([app.buttons["Unhide"]]))
        XCTAssertTrue(app.descendants(matching: .any)["hidden.status"].waitForExistence(timeout: 10))
    }

    /// The app hides, frees, deletes and restores photos of its own against a Drime that lives in the test
    /// (`HiddenSelfTest`); this test answers the questions of iOS and reads the result.
    func testHidingWithDrime() throws {
        let file = "/tmp/hr-hidden.json"
        try? FileManager.default.removeItem(atPath: file)
        func read() -> [String: Any]? {
            FileManager.default.contents(atPath: file).flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        }
        let app = XCUIApplication()
        app.launchEnvironment["HR_TEST_HIDDEN"] = "1"
        app.launch()
        allowPhotos()
        let start = Date()
        var last: [String: Any] = [:], questions = 0
        while Date().timeIntervalSince(start) < 900 {
            if let r = read() { last = r }
            if last["done"] as? Bool == true { break }
            // iOS shows the question in a window of its own; which app owns it differs between versions
            let wanted = (last["answer"] as? String ?? "Delete") == "Delete" ? ["Delete"] : ["Don’t Allow", "Don't Allow", "Cancel"]
            let buttons = wanted.flatMap { [springboard.alerts.buttons[$0], app.alerts.buttons[$0], springboard.buttons[$0]] }
            if let b = buttons.first(where: { $0.exists && $0.isHittable }) {
                // what the app wants may have changed since the file was read
                let now = read()?["answer"] as? String ?? "Delete"
                if (now == "Delete") == (wanted == ["Delete"]) {
                    if questions == 0 { shot("19-question") }
                    b.tap(); questions += 1
                    sleep(1)
                }
            }
            usleep(300_000)
        }
        shot("19-selftest")
        let passed = last["passed"] as? [String] ?? [], failed = last["failed"] as? [String] ?? []
        let text = (["hidden photos after \(Int(Date().timeIntervalSince(start))) s, \(questions) questions: \(passed.count) passed, \(failed.count) failed, last step \(last["step"] ?? "?")"]
                    + failed.map { "FAILED \($0)" } + passed.map { "ok \($0)" }).joined(separator: "\n")
        try? text.write(toFile: "\(dir)/hidden.txt", atomically: true, encoding: .utf8)
        print(text)
        // first, and in these words: test-report.py does not forgive it, even if a second try passes
        XCTAssertTrue(failed.isEmpty, "the app's own check failed: " + failed.joined(separator: " | "))
        XCTAssertEqual(last["done"] as? Bool, true, "The self-test did not finish: \(last["step"] ?? "?")")
        XCTAssertGreaterThan(passed.count, 120)
    }
}
