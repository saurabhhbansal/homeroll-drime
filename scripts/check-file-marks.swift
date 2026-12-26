import AVFoundation
import ImageIO
import UniformTypeIdentifiers

// Compile alongside App/Drime/FileMarkRules.swift. Reads files made by Apple's own writers.
@main
enum CheckFileMarks {
    typealias R = FileMarkRules
    static func expect(_ ok: Bool, _ what: String, line: Int = #line) {
        guard !ok else { return }
        print("FAILED (line \(line)): \(what)")
        exit(1)
    }

    static func main() async throws {
        for m in ["Canon", "NIKON CORPORATION", "SONY\0", "samsung"] { expect(R.isImport(.init(whole: m)), m) }
        for m in ["Apple", "apple "] { expect(!R.isImport(.init(whole: m)), "not an import: \(m)") }
        for m in ["", " \0", nil] as [String?] { expect(R.Camera(whole: m) == .none && R.isImport(.init(whole: m)), "no camera") }
        expect(!R.isImport(.unknown), "nothing certain")

        func worth(_ n: String?, video: Bool = false, _ size: Int64? = nil, _ s: Double? = nil, _ px: Int = 0) -> Bool {
            R.worthLooking(name: n, video: video, size: size, seconds: s, pixels: px)
        }
        expect(worth("DSC_0001.JPG") && worth("IMG_1234.JPG") && worth(nil) && worth("A.CR3") && worth("x.PNG") && worth("a.gif"), "may come from a camera")
        expect(!worth("IMG_1234.HEIC") && !worth("IMG_1234.PNG"), "the iPhone's own")
        expect(R.worthLooking(name: "IMG_1234.PNG", video: false, size: nil, seconds: nil, pixels: 0, inPhotos: true), "Photos says it is no screenshot")
        let hd = 1920 * 1080
        expect(worth("IMG_1.MOV", video: true, 275_000_000, 10, hd) && worth("IMG_1.MOV", video: true, 45_000_000, 10, hd), "ProRes HQ and Proxy")
        expect(!worth("IMG_1.MOV", video: true, 21_000_000, 10, hd) && worth("C0001.MP4", video: true, 1_000, 10, hd), "a usual video, and another camera's")
        expect(worth("IMG_1.MOV", video: true, 9, 0, hd) && worth(nil, video: true), "nothing known")

        // photos
        let space = CGColorSpaceCreateDeviceRGB()
        let ctx = CGContext(data: nil, width: 640, height: 480, bitsPerComponent: 8, bytesPerRow: 0, space: space, bitmapInfo: CGImageAlphaInfo.noneSkipLast.rawValue)!
        ctx.setFillColor(CGColor(red: 0.8, green: 0.3, blue: 0.1, alpha: 1)); ctx.fill(CGRect(x: 0, y: 0, width: 400, height: 300))
        let image = ctx.makeImage()!
        func photo(_ type: UTType, _ make: String?) -> Data {
            let d = NSMutableData(), out = CGImageDestinationCreateWithData(d, type.identifier as CFString, 1, nil)!
            let p = make.map { [kCGImagePropertyTIFFDictionary: [kCGImagePropertyTIFFMake: $0, kCGImagePropertyTIFFModel: "Model"]] as [CFString: Any] } ?? [:]
            CGImageDestinationAddImage(out, image, p as CFDictionary)
            expect(CGImageDestinationFinalize(out), "\(type) written")
            return d as Data
        }
        for type in [UTType.jpeg, .heic] {
            for make in ["Canon", "Apple", "LG"] {
                let got = R.make(photo: photo(type, make).prefix(131_072))
                expect(got == make, "\(type) by \(make): \(got ?? "nil")")
            }
            let bare = R.camera(photo: photo(type, nil).prefix(131_072))
            expect(bare == .none || (type == .heic && bare == .unknown), "\(type) without a maker: \(bare)")
            expect(!R.isImport(R.camera(photo: photo(type, "Apple"))) && R.isImport(R.camera(photo: photo(type, "Canon"))), "\(type): whose camera")
        }
        for type in [UTType.png, .gif] { expect(R.camera(photo: photo(type, nil)) == .none, "\(type): no camera") }
        expect(R.camera(photo: Data(count: 64)) == .unknown && R.camera(photo: Data()) == .unknown, "no picture")
        let tiny = Data([0x49, 0x49, 0x2A, 0, 8, 0, 0, 0, 1, 0, 0x0F, 1, 2, 0, 5, 0, 0, 0, 26, 0, 0, 0, 0, 0, 0, 0]) + Data("Leica".utf8)
        expect(R.make(photo: tiny) == "Leica", "a RAW file built like TIFF")
        for n in 0..<tiny.count { expect(R.make(photo: tiny.prefix(n)) == nil, "cut off at \(n)") }
        expect(R.make(photo: Data()) == nil && R.make(photo: Data("Exif\0\0MM".utf8)) == nil, "nothing in it")

        // movies
        for (codec, make, marks) in [(AVVideoCodecType.proRes422, "Apple", [R.proRes]), (.proRes422Proxy, "Canon", [R.proRes, R.imported]),
                                     (.h264, nil, [R.imported]), (.h264, "GoPro", [R.imported]), (.h264, "Apple", [])] as [(AVVideoCodecType, String?, [String])] {
            let d = try await movie(codec, make)
            var at: Int64 = 0, got: [String]?
            for _ in 0..<12 where got == nil {
                switch R.findIndex(d.dropFirst(Int(at)).prefix(4096), base: at) {
                case .nothing: got = []
                case .further(let next): at = next
                case .index(let start, let size):
                    expect(start + size <= d.count, "the index lies in the file")
                    let m = R.movie(index: Data(d.dropFirst(Int(start)).prefix(Int(size))), whole: true)
                    got = R.marks(m.camera, codecs: m.codecs)
                }
            }
            expect(got == marks, "\(codec.rawValue) \(make ?? "-"): \(got ?? ["no end"])")
        }
        expect(R.findIndex(Data("not a movie at all, just text".utf8), base: 0) != .index(at: 0, size: 0) && R.findIndex(Data(), base: 0) == .nothing, "no movie")
        expect(R.findIndex(Data(count: 64), base: 0) == .nothing, "zeros")
        print("Passed file mark checks")
    }

    static func movie(_ codec: AVVideoCodecType, _ make: String?) async throws -> Data {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("marks-\(UUID().uuidString).mov")
        defer { try? FileManager.default.removeItem(at: url) }
        let w = try AVAssetWriter(outputURL: url, fileType: .mov)
        let input = AVAssetWriterInput(mediaType: .video, outputSettings: [AVVideoCodecKey: codec, AVVideoWidthKey: 320, AVVideoHeightKey: 240])
        let pixels = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: input, sourcePixelBufferAttributes: nil)
        if let make {
            let m = AVMutableMetadataItem()
            m.identifier = make == "Apple" ? .quickTimeMetadataMake : .quickTimeUserDataMake; m.value = make as NSString; m.extendedLanguageTag = "und"
            w.metadata = [m]
        }
        w.add(input)
        expect(w.startWriting(), "writing \(codec.rawValue): \(String(describing: w.error))")
        w.startSession(atSourceTime: .zero)
        for i in 0..<10 {
            var b: CVPixelBuffer?
            CVPixelBufferCreate(nil, 320, 240, kCVPixelFormatType_32BGRA, [kCVPixelBufferIOSurfacePropertiesKey: [:]] as CFDictionary, &b)
            while !input.isReadyForMoreMediaData { try await Task.sleep(for: .milliseconds(5)) }
            expect(pixels.append(b!, withPresentationTime: CMTime(value: CMTimeValue(i), timescale: 30)), "a frame of \(codec.rawValue)")
        }
        input.markAsFinished()
        await w.finishWriting()
        expect(w.status == .completed, "\(codec.rawValue) finished: \(String(describing: w.error))")
        return try Data(contentsOf: url)
    }
}
