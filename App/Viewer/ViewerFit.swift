import Foundation
#if canImport(CoreGraphics)
import CoreGraphics
#endif

/// Render transform about the screen centre, leaving UIKit zoom and paging at full size.
struct PageFit: Equatable {
    var scale: CGFloat = 1
    var offset: CGSize = .zero
}

/// Use the same resting frame for the loaded media, the flight to/from the grid and the info transition.
struct ViewerFit {
    let screen: CGSize
    let top: CGFloat
    let bottom: CGFloat
    /// Ordinary portrait clips play beneath the scrubber in Photos. Only fit a clip
    /// between all the controls if it would extend into the bottom action buttons.
    var videoToolbarInset: CGFloat? = nil

    func transform(ratio: CGFloat) -> PageFit {
        let height = min(screen.height, screen.width / ratio)
        let margin = (screen.height - height) / 2
        if let videoToolbarInset, margin >= videoToolbarInset { return PageFit() }
        // Leave an ordinary photo exactly where it is if it already clears both bars.
        guard height > 0, bottom - top > 16, margin < top || margin < screen.height - bottom else { return PageFit() }
        let scale = min(1, (bottom - top - 16) / height)  // 8 pt clear of each bar
        return PageFit(scale: scale, offset: CGSize(width: 0, height: (top + bottom - screen.height) / 2))
    }

    func frame(ratio: CGFloat) -> CGRect {
        let fit = transform(ratio: ratio)
        let height = min(screen.height, screen.width / ratio) * fit.scale
        return CGRect(x: (screen.width - height * ratio) / 2, y: (screen.height - height) / 2 + fit.offset.height,
                      width: height * ratio, height: height)
    }
}
