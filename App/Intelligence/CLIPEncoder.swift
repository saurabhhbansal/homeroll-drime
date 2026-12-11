import Foundation
import CoreGraphics
import CoreML
import Vision

/// Natural-language search with Apple's MobileCLIP-S0 (Core ML): pictures and sentences are turned into vectors
/// in the same space, so "kids playing in the snow" finds photos without any label for it. Pictures are encoded
/// during the night analysis; the sentence when searching. All on the iPhone.
final class CLIPEncoder: @unchecked Sendable {
    /// `static let`: created once, thread-safely; only the files are looked up, the models load on first use.
    static let shared: CLIPEncoder? = {
        #if os(iOS)
        let b = Bundle.main
        guard let i = b.url(forResource: "CLIPImage", withExtension: "mlmodelc"),
              let t = b.url(forResource: "CLIPText", withExtension: "mlmodelc"),
              let m = b.url(forResource: "clip-merges", withExtension: "txt") else { return nil }
        return CLIPEncoder(image: i, text: t, merges: m)
        #else
        return nil
        #endif
    }()

    private let imageURL: URL, textURL: URL, mergesURL: URL
    // separate locks: a search must not wait for the picture being analyzed
    private let imageLock = NSLock()
    private let textLock = NSLock()
    private var imageModel: MLModel?
    /// Own lock: asking whether the model works must not wait for a picture being encoded.
    private let flagLock = NSLock()
    private var imageFailed = false
    private var textModel: MLModel?
    private var tokenizer: CLIPTokenizer?

    init(image: URL, text: URL, merges: URL) {
        imageURL = image; textURL = text; mergesURL = merges
    }

    private static func load(_ url: URL) -> MLModel? {
        let c = MLModelConfiguration()
        c.computeUnits = .all
        return try? MLModel(contentsOf: url, configuration: c)
    }

    /// The text model is big: loaded on the first search, released when the app is in the background.
    func unloadText() { textLock.withLock { textModel = nil } }

    // MARK: Pictures

    /// False once the picture model failed to load (photos are then not analyzed again for it).
    var imageWorks: Bool { flagLock.withLock { !imageFailed } }

    func embed(image cg: CGImage) -> [Float]? {
        imageLock.withLock {
            if imageModel == nil, imageWorks {
                imageModel = Self.load(imageURL)
                if imageModel == nil { flagLock.withLock { imageFailed = true } }
            }
            guard let model = imageModel,
                  let input = model.modelDescription.inputDescriptionsByName.first(where: { $0.value.imageConstraint != nil }),
                  let constraint = input.value.imageConstraint,
                  let value = try? MLFeatureValue(cgImage: cg, constraint: constraint,
                                                  options: [.cropAndScale: NSNumber(value: VNImageCropAndScaleOption.centerCrop.rawValue)]),
                  let provider = try? MLDictionaryFeatureProvider(dictionary: [input.key: value]),
                  let out = try? model.prediction(from: provider) else { return nil }
            return Self.vector(out)
        }
    }

    // MARK: Text

    func embed(text: String) -> [Float]? {
        textLock.withLock {
            if tokenizer == nil { tokenizer = try? CLIPTokenizer(merges: mergesURL) }
            if textModel == nil { textModel = Self.load(textURL) }
            guard let tokenizer, let model = textModel,
                  let input = model.modelDescription.inputDescriptionsByName.first,
                  let c = input.value.multiArrayConstraint else { return nil }
            let name = input.key
            let ids = tokenizer.encode(text)
            let shape = c.shape.isEmpty ? [1, NSNumber(value: CLIPTokenizer.contextLength)] : c.shape
            guard let arr = try? MLMultiArray(shape: shape, dataType: c.dataType) else { return nil }
            for i in 0..<min(ids.count, arr.count) { arr[i] = NSNumber(value: ids[i]) }
            guard let provider = try? MLDictionaryFeatureProvider(dictionary: [name: MLFeatureValue(multiArray: arr)]),
                  let out = try? model.prediction(from: provider) else { return nil }
            return Self.vector(out)
        }
    }

    /// The (only) vector output, L2-normalized.
    private static func vector(_ out: MLFeatureProvider) -> [Float]? {
        for name in out.featureNames {
            guard let arr = out.featureValue(for: name)?.multiArrayValue, arr.count >= 128 else { continue }
            var v = [Float](repeating: 0, count: arr.count)
            for i in 0..<arr.count { v[i] = arr[i].floatValue }
            let len = sqrt(v.reduce(0) { $0 + $1 * $1 })
            guard len > 0, len.isFinite else { return nil }
            return v.map { $0 / len }
        }
        return nil
    }

    // MARK: Matching

    /// Below this a picture is not about the sentence (MobileCLIP-S0 cosine; in CI matches scored 0.17–0.27, others ≤ 0.14).
    static let minimum: Float = 0.16
    /// And it must be close to the best match, so a vague query does not list the whole library.
    static let window: Float = 0.07

    /// 8-bit form kept per photo (and in Drime): 4 bytes scale, then one byte per dimension.
    static func pack(_ v: [Float]) -> Data {
        let peak = v.map(abs).max() ?? 0
        var scale = Float32(peak > 0 ? peak / 127 : 1)
        var d = Data(bytes: &scale, count: 4)
        d.append(contentsOf: v.map { UInt8(bitPattern: Int8(max(-127, min(127, ($0 / scale).rounded())))) })
        return d
    }

    static func unpack(_ d: Data) -> [Float]? {
        guard d.count > 4 else { return nil }
        let scale = d.prefix(4).withUnsafeBytes { $0.loadUnaligned(as: Float32.self) }
        return d.dropFirst(4).map { Float(Int8(bitPattern: $0)) * scale }
    }
}

