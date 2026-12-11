import Foundation

/// CLIP's byte-level BPE tokenizer (port of OpenAI's simple_tokenizer.py, MIT), used for the search text that
/// MobileCLIP's text encoder turns into a vector. Merges: Resources/clip-merges.txt (OpenAI CLIP, MIT).
final class CLIPTokenizer: @unchecked Sendable {
    static let startToken: Int32 = 49406
    static let endToken: Int32 = 49407
    static let contextLength = 77

    private let encoder: [String: Int32]
    private let ranks: [Pair: Int]
    private let byteEncoder: [UInt8: Character]
    private let pattern = try! NSRegularExpression(
        pattern: #"<\|startoftext\|>|<\|endoftext\|>|'s|'t|'re|'ve|'m|'ll|'d|[\p{L}]+|[\p{N}]|[^\s\p{L}\p{N}]+"#,
        options: [.caseInsensitive])
    private var cache: [String: [String]] = [:]
    private let lock = NSLock()

    private struct Pair: Hashable { let a: String; let b: String }

    init(merges url: URL) throws {
        let text = try String(contentsOf: url, encoding: .utf8)
        let merges = text.split(separator: "\n").compactMap { line -> Pair? in
            let p = line.split(separator: " ")
            return p.count == 2 ? Pair(a: String(p[0]), b: String(p[1])) : nil
        }
        let bytes = Self.bytesToUnicode()
        byteEncoder = bytes
        // the order of bytesToUnicode's values (printable bytes first) decides the IDs
        var vocab = Self.byteOrder().map { String(bytes[$0]!) }
        vocab += vocab.map { $0 + "</w>" }
        vocab += merges.map { $0.a + $0.b }
        vocab += ["<|startoftext|>", "<|endoftext|>"]
        var e: [String: Int32] = [:]
        for (i, v) in vocab.enumerated() where e[v] == nil { e[v] = Int32(i) }
        encoder = e
        var r: [Pair: Int] = [:]
        for (i, m) in merges.enumerated() where r[m] == nil { r[m] = i }
        ranks = r
    }

    /// Printable bytes first, then the rest – the order OpenAI's bytes_to_unicode builds its table in.
    private static func byteOrder() -> [UInt8] {
        var bs = Array(UInt8(ascii: "!")...UInt8(ascii: "~")) + Array(UInt8(0xA1)...UInt8(0xAC)) + Array(UInt8(0xAE)...UInt8(0xFF))
        for b in 0...255 where !bs.contains(UInt8(b)) { bs.append(UInt8(b)) }
        return bs
    }

    private static func bytesToUnicode() -> [UInt8: Character] {
        let printable = Array(UInt8(ascii: "!")...UInt8(ascii: "~")) + Array(UInt8(0xA1)...UInt8(0xAC)) + Array(UInt8(0xAE)...UInt8(0xFF))
        var map: [UInt8: Character] = [:]
        for b in printable { map[b] = Character(Unicode.Scalar(b)) }
        var n: UInt32 = 0
        for b in 0...255 where map[UInt8(b)] == nil {
            map[UInt8(b)] = Character(Unicode.Scalar(256 + n)!); n += 1
        }
        return map
    }

    /// Token IDs: start, text, end, padded with zeros to 77.
    func encode(_ text: String) -> [Int32] {
        let clean = text.split(whereSeparator: \.isWhitespace).joined(separator: " ").lowercased()
        var ids: [Int32] = [Self.startToken]
        let ns = clean as NSString
        for m in pattern.matches(in: clean, range: NSRange(location: 0, length: ns.length)) {
            let token = ns.substring(with: m.range)
            let mapped = String(token.utf8.map { byteEncoder[$0]! })
            for piece in bpe(mapped) { if let id = encoder[piece] { ids.append(id) } }
        }
        ids = Array(ids.prefix(Self.contextLength - 1)) + [Self.endToken]
        return ids + [Int32](repeating: 0, count: Self.contextLength - ids.count)
    }

    private func bpe(_ token: String) -> [String] {
        if let c = lock.withLock({ cache[token] }) { return c }
        var word = token.map { String($0) }
        guard !word.isEmpty else { return [] }
        word[word.count - 1] += "</w>"
        while word.count > 1 {
            var best: (rank: Int, index: Int)?
            for i in 0..<(word.count - 1) {
                if let r = ranks[Pair(a: word[i], b: word[i + 1])], r < (best?.rank ?? .max) { best = (r, i) }
            }
            guard let best else { break }
            let first = word[best.index], second = word[best.index + 1]
            var merged: [String] = []
            var i = 0
            while i < word.count {
                if i < word.count - 1, word[i] == first, word[i + 1] == second {
                    merged.append(first + second); i += 2
                } else {
                    merged.append(word[i]); i += 1
                }
            }
            word = merged
        }
        lock.withLock { cache[token] = word }
        return word
    }
}
