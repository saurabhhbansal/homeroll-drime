import Foundation

@main struct CheckTrips {
    typealias S = TripRules.Shot
    static var failed = false
    static func expect(_ ok: Bool, _ what: String) { if !ok { print("FAILED: \(what)"); failed = true } }
    static func at(_ day: Int, _ lat: Double, _ lon: Double, _ city: String, _ country: String = "India", n: Int = 1) -> [S] {
        (0..<n).map { S(date: Date(timeIntervalSince1970: 1_700_000_000 + Double(day) * 86_400 + Double($0) * 60), lat: lat, lon: lon, city: city, country: country) }
    }
    static func main() {
        // the owner's own example: home is Chandigarh with Panchkula (Haryana) and Mohali (Punjab); Amritsar (Punjab too) is a trip
        var home: [S] = []
        for d in stride(from: 0, to: 700, by: 7) {
            home += at(d, 30.7333, 76.7794, "Chandigarh") + at(d + 1, 30.6942, 76.8606, "Panchkula", n: 3) + at(d + 2, 30.7046, 76.7179, "Mohali", n: 3)
        }
        func titles(_ s: [S]) -> [String?] { TripRules.trips(s).map(\.title) }
        expect(TripRules.homes(home).count == 1 && titles(home).isEmpty, "Chandigarh, Panchkula and Mohali are one home")
        expect(titles(home + at(31, 31.6340, 74.8723, "Amritsar", n: 5)) == ["Amritsar"], "Amritsar is a trip, in the same state")
        expect(titles(home + at(31, 31.6340, 74.8723, "Amritsar", n: 5000)) == ["Amritsar"], "however many photos it has")
        expect(titles(home + at(31, 31.1048, 77.1734, "Shimla", n: 4)) == ["Shimla"], "Shimla, 55 km away, is one")
        expect(titles(home + at(31, 30.3782, 76.7767, "Ambala", n: 4)).isEmpty, "Ambala, just under 40 km away, is not")
        expect(titles(home + at(31, 31.6340, 74.8723, "Amritsar", n: 2)).isEmpty, "two photos are no trip")
        expect(titles(home + at(31, 31.6340, 74.8723, "Amritsar", n: 3) + at(38, 31.6340, 74.8723, "Amritsar", n: 3)).count == 2, "home in between: two trips")
        expect(titles(home + at(31, 31.6340, 74.8723, "Amritsar", n: 3) + at(32, 32.2190, 76.3234, "Dharamsala", n: 4)) == ["Dharamsala"], "one tour of two towns")
        expect(titles(home + at(31, 41.8902, 12.4922, "Rome", "Italy", n: 3) + at(32, 48.8566, 2.3522, "Paris", "France", n: 3)) == ["France", "Italy"], "abroad: the countries, newest first")
        // family in Delhi, every month: frequent, so no trip; two years of one visit each are
        var delhi: [S] = []
        for m in 0..<23 { for d in 4...6 { delhi += at(m * 30 + d, 28.65, 77.23, "Delhi", n: 5) } }
        expect(TripRules.homes(home + delhi).count == 2 && titles(home + delhi).isEmpty, "a place that is visited all the time")
        expect(titles(home + at(4, 28.65, 77.23, "Delhi", n: 5) + at(368, 28.65, 77.23, "Delhi", n: 5)).count == 2, "a place visited once a year")
        // what the smoke test seeds
        let munich = [0, 1, 2, 19].flatMap { at($0, 48.1374, 11.5755, "Munich", "Germany") }
        expect(titles(munich + at(9, 41.8902, 12.4922, "Rome", "Italy", n: 3)) == ["Italy"], "a small library")
        expect(titles([]).isEmpty, "nothing")
        // 80 000 photos all over the world
        var many = home
        for i in 0..<80_000 { many += at(i / 40, 10 + Double(i * 7 % 5000) / 100, Double(i * 13 % 9000) / 100, "Town \(i % 900)") }
        let t = Date(); _ = TripRules.trips(many)
        print("80 000 photos in \(Int(Date().timeIntervalSince(t) * 1000)) ms")
        if failed { exit(1) }
        print("trips: ok")
    }
}
