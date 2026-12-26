import Foundation

/// The town and country a photo was taken in, looked up on the iPhone in a list of the world's towns (`places.bin`, made by
/// `scripts/places.py` from GeoNames, CC BY 4.0). Nothing is sent anywhere and there is no limit, unlike with Apple's
/// geocoder: that one is told where every photo was taken and refuses apps that ask much (developers report 50 a minute).
/// The nearest town decides the country too, so right at a border it can be the neighbour's.
final class PlaceNames: Sendable {
    struct Place: Equatable, Sendable {
        /// nil far away from any town
        let city: String?
        let country: String
    }

    /// Loaded when the first photo with a location is looked up. nil only if the file is missing from the build.
    static let shared: PlaceNames? = Bundle.main.url(forResource: "places", withExtension: "bin")
        .flatMap { try? Data(contentsOf: $0) }.flatMap(PlaceNames.init)

    /// A town this near (km, from its edge) gives its name, one this near at least its country
    static let cityLimit = 40.0, countryLimit = 200.0
    /// The largest radius in the file
    private static let widest = 16.0
    private static let kmPerDegree = 111.2

    private let lat: [Double], lon: [Double], radius: [Double]
    private let country: [String], name: [String]
    /// Towns by square degree (`cell`)
    private let cells: [Int: [Int32]]

    init?(_ d: Data) {
        let b = [UInt8](d)
        guard b.count > 8, b[0..<4].elementsEqual("PLC1".utf8) else { return nil }
        func u32(_ at: Int) -> UInt32 { UInt32(b[at]) | UInt32(b[at + 1]) << 8 | UInt32(b[at + 2]) << 16 | UInt32(b[at + 3]) << 24 }
        let n = Int(u32(4)), lats = 8, lons = lats + 4 * n, radii = lons + 4 * n, codes = radii + 2 * n, names = codes + 2 * n
        guard n > 0, b.count > names else { return nil }
        let list = b[names...].split(separator: 10, omittingEmptySubsequences: false).prefix(n)
        guard list.count == n else { return nil }
        let la = (0..<n).map { Double(Int32(bitPattern: u32(lats + 4 * $0))) / 1e5 }
        let lo = (0..<n).map { Double(Int32(bitPattern: u32(lons + 4 * $0))) / 1e5 }
        // the names of about 240 countries, each made once
        var known: [UInt16: String] = [:]
        let english = Locale(identifier: "en")
        country = (0..<n).map { i in
            let a = b[codes + 2 * i], z = b[codes + 2 * i + 1], key = UInt16(a) << 8 | UInt16(z)
            if let s = known[key] { return s }
            let code = String(decoding: [a, z], as: UTF8.self)
            let s = english.localizedString(forRegionCode: code) ?? code
            known[key] = s
            return s
        }
        var grid: [Int: [Int32]] = [:]
        for i in 0..<n { grid[Self.cell(Int(la[i].rounded(.down)), Int(lo[i].rounded(.down))), default: []].append(Int32(i)) }
        lat = la; lon = lo; cells = grid
        radius = (0..<n).map { Double(UInt16(b[radii + 2 * $0]) | UInt16(b[radii + 2 * $0 + 1]) << 8) / 100 }
        name = list.map { String(decoding: $0, as: UTF8.self) }
    }

    private static func cell(_ la: Int, _ lo: Int) -> Int { la * 360 + ((lo + 180) % 360 + 360) % 360 }

    /// nil without a location (0, 0 is how some cameras write "unknown") and out at sea.
    func place(_ la: Double?, _ lo: Double?) -> Place? {
        guard let la, let lo, la != 0 || lo != 0, abs(la) <= 90, abs(lo) <= 180 else { return nil }
        if let near = nearest(la, lo, within: Self.cityLimit) { return Place(city: name[near], country: country[near]) }
        return nearest(la, lo, within: Self.countryLimit).map { Place(city: nil, country: country[$0]) }
    }

    /// The town whose edge is nearest: a photo in the suburbs belongs to the big city, not to the village beside it.
    private func nearest(_ la: Double, _ lo: Double, within limit: Double) -> Int? {
        let reach = (limit + Self.widest) / Self.kmPerDegree
        // meridians come together towards the poles
        let shrink = max(cos(min(89, abs(la) + reach) * .pi / 180), 0.02), wide = min(179, reach / shrink)
        let scale = cos(la * .pi / 180)
        var best: (town: Int, km: Double)?
        for y in Int((la - reach).rounded(.down))...Int((la + reach).rounded(.down)) {
            for x in Int((lo - wide).rounded(.down))...Int((lo + wide).rounded(.down)) {
                for t in cells[Self.cell(y, x)] ?? [] {
                    let i = Int(t)
                    var dx = abs(lon[i] - lo)
                    if dx > 180 { dx = 360 - dx }
                    let dy = lat[i] - la
                    let km = Self.kmPerDegree * (dx * dx * scale * scale + dy * dy).squareRoot() - radius[i]
                    if km <= limit, best == nil || km < best!.km { best = (i, km) }
                }
            }
        }
        return best?.town
    }
}
