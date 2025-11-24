import Foundation
import simd

struct CubeLUT: Identifiable, Sendable {
    enum InputSpace: String, Codable {
        case appleLogAWG
        case logC
        case linearRec709
    }

    enum OutputSpace: String, Codable {
        case rec709
        case displayP3
        case unspecified
    }

    let id = UUID()
    let name: String
    let size: Int
    let data: Data
    let inputSpace: InputSpace
    let outputSpace: OutputSpace
}

enum CubeLUTParserError: Error, LocalizedError {
    case unsupportedFileExtension
    case missingCubeSize
    case invalidCubeSize(String)
    case invalidDomain(String)
    case invalidTriplet(String)
    case mismatchedSampleCount(expected: Int, actual: Int)

    var errorDescription: String? {
        switch self {
        case .unsupportedFileExtension:
            return "Only .cube LUT files are supported."
        case .missingCubeSize:
            return "The LUT file did not declare LUT_3D_SIZE."
        case .invalidCubeSize(let line):
            return "Invalid LUT_3D_SIZE declaration: \(line)"
        case .invalidDomain(let line):
            return "Invalid DOMAIN_MIN/MAX declaration: \(line)"
        case .invalidTriplet(let line):
            return "Invalid RGB triplet line: \(line)"
        case .mismatchedSampleCount(let expected, let actual):
            return "Expected \(expected) samples, found \(actual)."
        }
    }
}

final class CubeLUTParser {
    private let inputSpace: CubeLUT.InputSpace
    private let outputSpace: CubeLUT.OutputSpace

    init(inputSpace: CubeLUT.InputSpace = .appleLogAWG,
         outputSpace: CubeLUT.OutputSpace = .rec709) {
        self.inputSpace = inputSpace
        self.outputSpace = outputSpace
    }

    func parse(from url: URL) throws -> CubeLUT {
        guard url.pathExtension.lowercased() == "cube" else {
            throw CubeLUTParserError.unsupportedFileExtension
        }

        let contents = try String(contentsOf: url, encoding: .utf8)
        return try parse(name: url.deletingPathExtension().lastPathComponent,
                         contents: contents)
    }

    func parse(name: String, contents: String) throws -> CubeLUT {
        var lutSize: Int?
        var domainMin = SIMD3<Float>(repeating: 0)
        var domainMax = SIMD3<Float>(repeating: 1)
        var samples: [SIMD3<Float>] = []

        let whitespace = CharacterSet.whitespacesAndNewlines
        let lines = contents.components(separatedBy: .newlines)

        for rawLine in lines {
            let line = rawLine.trimmingCharacters(in: whitespace)
            // Fix: omittingEmptySubsequences: false ensures that if the line starts with #, the first component is empty.
            guard let token = line.split(separator: "#", omittingEmptySubsequences: false).first?.trimmingCharacters(in: whitespace),
                  !token.isEmpty else { continue }

            if token.hasPrefix("LUT_3D_SIZE") {
                let parts = token.split(whereSeparator: \.isWhitespace)
                guard parts.count == 2, let size = Int(parts[1]) else {
                    throw CubeLUTParserError.invalidCubeSize(token)
                }
                lutSize = size
                continue
            }

            if token.hasPrefix("DOMAIN_MIN") || token.hasPrefix("DOMAIN_MAX") {
                let parts = token.split(whereSeparator: \.isWhitespace)
                guard parts.count == 4 else {
                    throw CubeLUTParserError.invalidDomain(token)
                }

                guard let r = Float(parts[1]),
                      let g = Float(parts[2]),
                      let b = Float(parts[3]) else {
                    throw CubeLUTParserError.invalidDomain(token)
                }

                let vector = SIMD3<Float>(r, g, b)
                if token.hasPrefix("DOMAIN_MIN") {
                    domainMin = vector
                } else {
                    domainMax = vector
                }
                continue
            }

            if token.hasPrefix("TITLE") {
                continue
            }

            let components = token.split(whereSeparator: \.isWhitespace)
            guard components.count == 3,
                  let r = Float(components[0]),
                  let g = Float(components[1]),
                  let b = Float(components[2]) else {
                throw CubeLUTParserError.invalidTriplet(token)
            }

            samples.append(SIMD3<Float>(r, g, b))
        }

        guard let size = lutSize else {
            throw CubeLUTParserError.missingCubeSize
        }

        let expectedCount = size * size * size
        guard samples.count == expectedCount else {
            throw CubeLUTParserError.mismatchedSampleCount(expected: expectedCount,
                                                           actual: samples.count)
        }

        let normalizedSamples = normalizeSamples(samples,
                                                 domainMin: domainMin,
                                                 domainMax: domainMax)
        let cubeData = packSamples(normalizedSamples)
        // Don't infer input space from name. Trust the parser's configuration.
        // Most LUTs in this app are Apple Log -> Rec.709
        return CubeLUT(name: name,
                       size: size,
                       data: cubeData,
                       inputSpace: inputSpace,
                       outputSpace: outputSpace)
    }

    private func normalizeSamples(_ samples: [SIMD3<Float>],
                                  domainMin: SIMD3<Float>,
                                  domainMax: SIMD3<Float>) -> [SIMD3<Float>] {
        let range = domainMax - domainMin
        let safeRange = SIMD3<Float>(max(range.x, .leastNonzeroMagnitude),
                                     max(range.y, .leastNonzeroMagnitude),
                                     max(range.z, .leastNonzeroMagnitude))

        return samples.map { sample in
            let normalized = (sample - domainMin) / safeRange
            return simd_clamp(normalized,
                              SIMD3<Float>(repeating: 0),
                              SIMD3<Float>(repeating: 1))
        }
    }

    private func packSamples(_ samples: [SIMD3<Float>]) -> Data {
        var data = Data(capacity: samples.count * MemoryLayout<Float>.size * 4)

        for rgb in samples {
            var r = rgb.x
            var g = rgb.y
            var b = rgb.z
            var a: Float = 1
            withUnsafeBytes(of: &r) { data.append(contentsOf: $0) }
            withUnsafeBytes(of: &g) { data.append(contentsOf: $0) }
            withUnsafeBytes(of: &b) { data.append(contentsOf: $0) }
            withUnsafeBytes(of: &a) { data.append(contentsOf: $0) }
        }

        return data
    }
}
