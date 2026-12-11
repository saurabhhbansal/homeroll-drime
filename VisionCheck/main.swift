// Runs the app's on-device analyzer on generated pictures (no personal data) and lists Vision's label taxonomy.
import Foundation
import CoreGraphics
import CoreText
import CoreImage
import Vision
import ImageIO

var failures = 0
func check(_ name: String, _ ok: Bool, _ detail: String = "") {
    print(ok ? "PASS" : "FAIL", name, detail)
    if !ok { failures += 1 }
}

func canvas(_ w: Int, _ h: Int, _ draw: (CGContext) -> Void) -> CGImage {
    let ctx = CGContext(data: nil, width: w, height: h, bitsPerComponent: 8, bytesPerRow: 0,
                        space: CGColorSpaceCreateDeviceRGB(), bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
    ctx.setFillColor(CGColor(red: 1, green: 1, blue: 1, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: w, height: h))
    draw(ctx)
    return ctx.makeImage()!
}

func text(_ lines: [String], size: CGFloat = 34, w: Int = 900, h: Int = 1280) -> CGImage {
    canvas(w, h) { ctx in
        let font = CTFontCreateWithName("Helvetica" as CFString, size, nil)
        var y = CGFloat(h) - 80
        for l in lines {
            let s = NSAttributedString(string: l, attributes: [kCTFontAttributeName as NSAttributedString.Key: font,
                                                               kCTForegroundColorAttributeName as NSAttributedString.Key: CGColor(red: 0, green: 0, blue: 0, alpha: 1)])
            ctx.textPosition = CGPoint(x: 60, y: y)
            CTLineDraw(CTLineCreateWithAttributedString(s), ctx)
            y -= size * 1.6
        }
    }
}

// Sample pictures for the simulator test: `vision-check --samples <dir>` writes them and exits.
func writePNG(_ img: CGImage, _ url: URL) {
    let d = CGImageDestinationCreateWithURL(url as CFURL, "public.png" as CFString, 1, nil)!
    CGImageDestinationAddImage(d, img, nil); CGImageDestinationFinalize(d)
}
if CommandLine.arguments.count == 3, CommandLine.arguments[1] == "--samples" {
    let dir = URL(fileURLWithPath: CommandLine.arguments[2])
    writePNG(text(["FRESH MART", "Invoice No 2231", "Milk 2 x 45.00        90.00", "Bread                 40.00",
                   "Eggs 12               84.00", "Subtotal             214.00", "GST 5%                10.70",
                   "Grand Total  Rs. 224.70", "Paid by UPI", "Thank you, visit again"]), dir.appendingPathComponent("receipt.png"))
    exit(0)
}

// 1. Taxonomy
let ids = (try? VNClassifyImageRequest().supportedIdentifiers()) ?? []
print("taxonomy: \(ids.count) labels")
for w in ["receipt", "document", "handwriting", "illustrations", "cartoon", "drawing", "dog", "cat", "sunset_sunrise", "beach",
          "food", "screenshot", "text", "paper", "birthday_cake", "cityscape", "sky", "car", "mountain", "wedding", "people",
          "adult", "child", "baby", "selfie", "temple", "coffee", "sea", "ocean", "snow", "tree", "flower"] {
    print("  label \(w): \(ids.contains(w) ? "yes" : "no")")
}
print("=====BEGIN taxonomy")
print(ids.sorted().joined(separator: ","))
print("=====END taxonomy")

// 2. Receipt
let receipt = text(["FRESH MART", "Invoice No 2231", "Milk 2 x 45.00        90.00", "Bread                 40.00",
                    "Eggs 12               84.00", "Subtotal             214.00", "GST 5%                10.70",
                    "Grand Total  Rs. 224.70", "Paid by UPI", "Thank you, visit again"])
let r = try VisionAnalyzer.analyze(receipt).analysis
check("receipt text read", SearchText.fold(r.text).contains("grand total"), "lines=\(r.text.split(separator: "\n").count)")
check("receipt category", r.categories.contains("Belege"), "\(r.categories)")
check("search 'receipt'", VisionAnalyzer.score(r, words: SearchText.words("receipt")) > 0)
check("search 'fresh mart' via text", VisionAnalyzer.score(r, words: SearchText.words("Fresh Mart")) > 0)
check("receipt has labels", !r.labels.isEmpty, "\(r.labels.count)")
check("search 'dog' misses", VisionAnalyzer.score(r, words: SearchText.words("dog")) == 0)
let raw = VNClassifyImageRequest()
try? VNImageRequestHandler(cgImage: receipt, options: [:]).perform([raw])
print("raw classification:", (raw.results ?? []).prefix(5).map { "\($0.identifier)=\($0.confidence)" })
print("receipt labels:", r.labels.sorted { $0.value > $1.value }.prefix(8).map { "\($0.key)=\($0.value)" })

// 3. Document
let doc = text((1...18).map { "Line \($0): The quick brown fox jumps over the lazy dog near the river bank." }, size: 26)
let d = try VisionAnalyzer.analyze(doc).analysis
check("document category", d.categories.contains("Dokumente"), "\(d.categories)")

// 4. QR code
let qrFilter = CIFilter(name: "CIQRCodeGenerator")!
qrFilter.setValue("https://example.com/homeroll".data(using: .utf8), forKey: "inputMessage")
let qrImage = qrFilter.outputImage!.transformed(by: CGAffineTransform(scaleX: 20, y: 20))
let qrCG = CIContext().createCGImage(qrImage, from: qrImage.extent)!
let qrCanvas = canvas(900, 900) { $0.draw(qrCG, in: CGRect(x: 100, y: 100, width: 700, height: 700)) }
let q = try VisionAnalyzer.analyze(qrCanvas).analysis
check("qr category", q.categories.contains("QR-Codes"), "\(q.categories)")

// 5. Plain picture: no false categories, timing
let sky = canvas(1280, 960) { ctx in
    let g = CGGradient(colorsSpace: CGColorSpaceCreateDeviceRGB(), colors: [CGColor(red: 0.2, green: 0.45, blue: 0.95, alpha: 1),
                                                                            CGColor(red: 0.85, green: 0.92, blue: 1, alpha: 1)] as CFArray, locations: nil)!
    ctx.drawLinearGradient(g, start: CGPoint(x: 0, y: 960), end: CGPoint(x: 0, y: 0), options: [])
}
let t0 = Date()
let s = try VisionAnalyzer.analyze(sky).analysis
let ms = Int(Date().timeIntervalSince(t0) * 1000)
check("plain picture has no categories", s.categories.isEmpty, "\(s.categories)")
print("plain labels:", s.labels.sorted { $0.value > $1.value }.prefix(6).map { "\($0.key)=\($0.value)" }, "ms=\(ms)")

// 6. Search words
check("stop words dropped", SearchText.words("my dogs on the beach") == ["dogs", "beach"])
check("plural label match", SearchText.labelMatches("dog", "dogs"))
check("synonym match", SearchText.labelMatches("sunset_sunrise", "sunset"))
check("underscore label part", SearchText.labelMatches("sports_car", "car"))

// 7. People
let args = CommandLine.arguments
let modelArg = args.firstIndex(of: "--model").map { args[$0 + 1] }
let facesArg = args.firstIndex(of: "--faces").map { args[$0 + 1] }
try peopleChecks(model: modelArg, faces: facesArg)

// 8. Natural-language search
func arg(_ name: String) -> String? { args.firstIndex(of: name).map { args[$0 + 1] } }
try clipChecks(merges: arg("--merges") ?? "Resources/clip-merges.txt", image: arg("--clip-image"), text: arg("--clip-text"),
               pictures: arg("--pictures"))

// 9. Pipeline (no models): search scores, faces across a new analysis, people from the library
pipelineChecks()

print(failures == 0 ? "ALL PASSED" : "\(failures) FAILED")
exit(failures == 0 ? 0 : 1)
