import UIKit

final class GridLayout: UICollectionViewLayout {
    /// Zoomstufe (gleiche Werte wie auf dem iPhone)
    var columns = 3
    /// Tatsächliche Spalten: auf breiten Bildschirmen (iPad, Querformat) mehr, damit Kacheln etwa iPhone-groß
    /// bleiben (GitHub #47) – 3 Spalten ≈ 130 pt pro Kachel. 1 Spalte bleibt 1 Foto in voller Breite.
    private(set) var cols = 3
    static func effective(_ columns: Int, width: CGFloat) -> Int {
        guard columns > 1, width > 500 else { return columns }
        return max(columns, Int((CGFloat(columns) * width / 430).rounded()))
    }
    /// Seitenverhältnis je Objekt – nur für die 1-Spalten-Stufe (Fotos in voller Breite, unterschiedlich hoch).
    var ratio: (Int) -> CGFloat = { _ in 1 }
    private var spacing: CGFloat { columns >= 15 ? 1 : 2 }
    private var n = 0, width: CGFloat = 0, pitch: CGFloat = 1, scale: CGFloat = 3
    private var xs: [(CGFloat, CGFloat)] = []      // Spalte → (x, Breite)
    private var tops: [CGFloat] = []               // 1 Spalte: Oberkante je Objekt, zuletzt das Ende

    private func px(_ v: CGFloat) -> CGFloat { (v * scale).rounded() / scale }

    override func prepare() {
        guard let cv = collectionView else { return }
        n = cv.numberOfSections > 0 ? cv.numberOfItems(inSection: 0) : 0
        width = cv.bounds.width
        scale = cv.traitCollection.displayScale > 0 ? cv.traitCollection.displayScale : 3
        cols = Self.effective(columns, width: width)
        let c = CGFloat(cols)
        // Kacheln füllen die Breite exakt (kein Restspalt rechts), Kanten auf ganze Pixel
        xs = (0..<cols).map { k in
            let x0 = px(CGFloat(k) * (width + spacing) / c), x1 = px(CGFloat(k + 1) * (width + spacing) / c - spacing)
            return (x0, x1 - x0)
        }
        pitch = max(1, px((width + spacing) / c))
        if columns == 1 {
            var y: CGFloat = 0
            tops = []; tops.reserveCapacity(n + 1)
            for i in 0..<n { tops.append(y); y += px(width / max(0.3, ratio(i))) + spacing }
            tops.append(y)
        } else { tops = [] }
    }

    override var collectionViewContentSize: CGSize {
        let h = columns == 1 ? (tops.last ?? 0) : CGFloat((n + cols - 1) / cols) * pitch
        return CGSize(width: width, height: max(0, h - spacing))
    }

    private func frame(_ i: Int) -> CGRect {
        if columns == 1, i + 1 < tops.count { return CGRect(x: 0, y: tops[i], width: width, height: tops[i + 1] - tops[i] - spacing) }
        let (x, w) = xs.isEmpty ? (0, width) : xs[i % cols]
        return CGRect(x: x, y: CGFloat(i / cols) * pitch, width: w, height: pitch - spacing)
    }

    private func attributes(_ i: Int) -> UICollectionViewLayoutAttributes {
        let a = UICollectionViewLayoutAttributes(forCellWith: IndexPath(item: i, section: 0))
        a.frame = frame(i)
        return a
    }

    override func layoutAttributesForElements(in rect: CGRect) -> [UICollectionViewLayoutAttributes]? {
        guard n > 0 else { return [] }
        let range: ClosedRange<Int>
        if columns == 1 {
            guard tops.count == n + 1 else { return [] }
            // erstes Objekt, das ins Rechteck reicht (binäre Suche über die Oberkanten)
            var lo = 0, hi = n - 1
            while lo < hi { let m = (lo + hi + 1) / 2; if tops[m] <= rect.minY { lo = m } else { hi = m - 1 } }
            var last = lo
            while last + 1 < n, tops[last + 1] < rect.maxY { last += 1 }
            range = lo...last
        } else {
            let first = max(0, Int(rect.minY / pitch)), lastRow = max(0, Int(rect.maxY / pitch))
            let lo = first * cols, hi = min(n - 1, (lastRow + 1) * cols - 1)
            guard lo <= hi else { return [] }
            range = lo...hi
        }
        return range.map(attributes)
    }

    override func layoutAttributesForItem(at ip: IndexPath) -> UICollectionViewLayoutAttributes? {
        ip.item < n ? attributes(ip.item) : nil
    }

    override func shouldInvalidateLayout(forBoundsChange b: CGRect) -> Bool { b.width != width }
}
