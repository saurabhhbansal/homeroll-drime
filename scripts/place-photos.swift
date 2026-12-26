import Foundation
import ImageIO
import CoreGraphics

/// Photos with a place for the simulator test: four from Munich and a day in Rome between them, taken in 2024. `swift scripts/place-photos.swift <dir>`
let dir = URL(fileURLWithPath: CommandLine.arguments[1])
let shots: [(day: String, lat: Double, lon: Double)] = [
    ("2024:05:01", 48.1374, 11.5755), ("2024:05:02", 48.1390, 11.5660), ("2024:05:03", 48.1500, 11.5800),
    ("2024:05:10", 41.8902, 12.4922), ("2024:05:10", 41.8986, 12.4769), ("2024:05:10", 41.9022, 12.4539), ("2024:05:20", 48.1374, 11.5755)]
for (i, s) in shots.enumerated() {
    let c = CGContext(data: nil, width: 400, height: 300, bitsPerComponent: 8, bytesPerRow: 0, space: CGColorSpaceCreateDeviceRGB(),
                      bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
    c.setFillColor(CGColor(red: Double(i) / 7, green: 0.5, blue: 1 - Double(i) / 7, alpha: 1)); c.fill(CGRect(x: 0, y: 0, width: 400, height: 300))
    c.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1)); c.fillEllipse(in: CGRect(x: 40 * i, y: 100, width: 100, height: 100))
    let out = CGImageDestinationCreateWithURL(dir.appendingPathComponent("place\(i).jpg") as CFURL, "public.jpeg" as CFString, 1, nil)!
    let taken = "\(s.day) 1\(i):00:00"
    CGImageDestinationAddImage(out, c.makeImage()!, [
        kCGImagePropertyExifDictionary: [kCGImagePropertyExifDateTimeOriginal: taken, kCGImagePropertyExifDateTimeDigitized: taken],
        kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFDateTime: taken],
        kCGImagePropertyGPSDictionary: [kCGImagePropertyGPSLatitude: s.lat, kCGImagePropertyGPSLatitudeRef: "N",
                                        kCGImagePropertyGPSLongitude: s.lon, kCGImagePropertyGPSLongitudeRef: "E"]] as CFDictionary)
    guard CGImageDestinationFinalize(out) else { fatalError("place\(i).jpg could not be written") }
}
