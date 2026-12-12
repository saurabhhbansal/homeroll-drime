import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

// Compile alongside ViewerFit.swift and LibraryScrollState.swift. Runs without a simulator.
@main
enum CheckViewer {
    static func main() {
        func close(_ a: CGFloat, _ b: CGFloat) -> Bool { abs(a-b) < 0.0001 }
        var n = 0
        for size in [CGSize(width: 375, height: 667), CGSize(width: 390, height: 844), CGSize(width: 428, height: 926), CGSize(width: 768, height: 1024)] {
            for ratio: CGFloat in [0.05, 0.3, size.width / size.height, 9.0 / 16, 2.0 / 3, 3.0 / 4, 1.0, 1.5, 3, 9] {
                let full = ViewerFit(screen: size, top: 0, bottom: size.height)
                let rect = full.frame(ratio: ratio)
                precondition(close(rect.width, size.width) || close(rect.height, size.height))
                precondition(close(rect.midX, size.width/2) && close(rect.midY, size.height/2))
                precondition(full.transform(ratio: ratio) == PageFit())
                for (top, gap): (CGFloat, CGFloat) in [(111, 134), (111, 182), (153, 134), (111, 84)] {
                    let fit = ViewerFit(screen: size, top: top, bottom: size.height - gap)
                    let target = fit.frame(ratio: ratio)
                    let x = fit.transform(ratio: ratio)
                    precondition(target.minY + 0.0001 >= fit.top && target.maxY - 0.0001 <= fit.bottom)
                    precondition(target.width <= size.width + 0.0001 && close(target.width/target.height,ratio))
                    precondition(close(rect.width * x.scale, target.width) && close(rect.height * x.scale, target.height))
                    precondition(close(rect.midY + x.offset.height, target.midY) && close(rect.midX + x.offset.width, target.midX))
                    if rect.minY >= fit.top && rect.maxY <= fit.bottom { precondition(target == rect) }
                    n += 1
                }
            }
        }
        let phone = CGSize(width: 402, height: 874)
        let video = ViewerFit(screen: phone, top: 108, bottom: 700, videoToolbarInset: 76)
        precondition(video.transform(ratio: 9.0/16) == PageFit())
        precondition(video.frame(ratio: 402.0/874).maxY <= video.bottom)
        print("Passed", n, "viewer geometry checks and two video checks")
        var grid = LibraryScrollState()
        func scroll(_ distance: CGFloat, _ pull: CGFloat, travel: CGFloat = 800, tabs: Bool, end: Bool) {
            grid.update(distance: distance, travel: travel, pull: pull, height: phone.height)
            precondition(grid.showTabs == tabs && grid.atEnd == end)
        }
        scroll(-20, -20, tabs: true, end: true)
        scroll(32, 32, tabs: true, end: false)
        scroll(78, 46, tabs: true, end: false)
        scroll(155, 77, tabs: false, end: false)
        scroll(10, -145, tabs: false, end: false)
        scroll(1, -9, tabs: true, end: true)
        scroll(270, 15, tabs: false, end: false)
        scroll(0, 0, tabs: true, end: true)
        scroll(50, 50, travel: 50, tabs: false, end: false)
        scroll(35, 35, travel: 0, tabs: true, end: true)
        precondition(!grid.canScroll)
        print("Passed library scroll checks")
    }
}
