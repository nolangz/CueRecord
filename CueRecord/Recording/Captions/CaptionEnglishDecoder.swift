//
//  CaptionEnglishDecoder.swift
//  CueRecord
//
//  Limits the bundled Chinese and English speech model to English, for takes
//  whose script has no Chinese in it, or that have no script. The model has no
//  language setting, but its decoder picks each token as the highest of
//  `logits`, and the last step before that adds one bias per token. A copy of
//  the decoder with that bias pushed far down for every token that is not plain
//  ASCII can only choose English. The bundled file is never changed.
//

import Foundation

nonisolated enum CaptionEnglishDecoderError: LocalizedError {
    case unsupportedModel

    var errorDescription: String? {
        "The speech model could not be limited to English"
    }
}

nonisolated enum CaptionEnglishDecoder {
    private static let biasName = "decoder.model.output_layer.bias"
    private static let excludedBias = Float(-1e30)

    /// Whether a take read from `script` should be heard as English only. Notes
    /// in square brackets are not among the words, so they do not count.
    static func applies(to script: [CaptionScriptWord]) -> Bool {
        !script.contains { $0.isCJK }
    }

    /// Writes an English only copy of the model's decoder to `url`.
    static func write(from modelDirectory: URL, to url: URL) throws {
        let tokens = try String(contentsOf: modelDirectory.appendingPathComponent("tokens.txt"), encoding: .utf8)
        var decoder = try Data(contentsOf: modelDirectory.appendingPathComponent("decoder.int8.onnx"))
        try exclude(excludedTokenIDs(tokens: tokens), from: &decoder)
        try decoder.write(to: url)
    }

    /// Lines of `tokens.txt` are "<token> <id>".
    static func excludedTokenIDs(tokens: String) -> [Int] {
        tokens.split(whereSeparator: \.isNewline).compactMap { line in
            guard let space = line.lastIndex(of: " "),
                  !line[..<space].allSatisfy(\.isASCII) else { return nil }
            return Int(line[line.index(after: space)...])
        }
    }

    /// Overwrites the bias of each token in `ids`, leaving the file's size and
    /// everything else as it was.
    static func exclude(_ ids: [Int], from model: inout Data) throws {
        let bytes = [UInt8](model)
        guard let bias = biasRange(in: bytes),
              let highest = ids.max(), (highest + 1) * 4 <= bias.count else {
            throw CaptionEnglishDecoderError.unsupportedModel
        }
        let value = withUnsafeBytes(of: excludedBias.bitPattern.littleEndian) { Data($0) }
        for id in ids {
            let offset = model.startIndex + bias.lowerBound + id * 4
            model.replaceSubrange(offset..<offset + 4, with: value)
        }
    }

    // MARK: - Just enough of the ONNX (protobuf) format

    /// ModelProto.graph (7) > GraphProto.initializer (5) > TensorProto, which
    /// has its name in field 8 and its values in field 9.
    private static func biasRange(in bytes: [UInt8]) -> Range<Int>? {
        guard let graph = fields(in: bytes, 0..<bytes.count).first(where: { $0.number == 7 }) else { return nil }
        for initializer in fields(in: bytes, graph.value) where initializer.number == 5 {
            let tensor = fields(in: bytes, initializer.value)
            guard let name = tensor.first(where: { $0.number == 8 }),
                  bytes[name.value].elementsEqual(biasName.utf8) else { continue }
            return tensor.first(where: { $0.number == 9 })?.value
        }
        return nil
    }

    /// The length delimited fields of one message. Other kinds are skipped, and
    /// anything malformed ends the list.
    private static func fields(in bytes: [UInt8], _ range: Range<Int>) -> [(number: Int, value: Range<Int>)] {
        var index = range.lowerBound
        func varint() -> Int? {
            var result = 0
            var shift = 0
            while index < range.upperBound, shift < 63 {
                let byte = bytes[index]
                index += 1
                result |= Int(byte & 0x7f) << shift
                if byte < 0x80 { return result }
                shift += 7
            }
            return nil
        }

        var found: [(number: Int, value: Range<Int>)] = []
        while index < range.upperBound, let key = varint() {
            switch key & 7 {
            case 0:
                guard varint() != nil else { return found }
            case 1:
                index += 8
            case 5:
                index += 4
            case 2:
                guard let length = varint(), length >= 0, length <= range.upperBound - index else { return found }
                found.append((key >> 3, index..<index + length))
                index += length
            default:
                return found
            }
        }
        return found
    }
}
