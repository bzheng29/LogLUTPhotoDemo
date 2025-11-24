import Foundation
import Combine

// MARK: - Bundled LUT Definition

enum BundledLUT: String, CaseIterable, Identifiable {
    case none = "None"
    case fujiFxn = "Fuji-fxn"
    case elegant709 = "典雅电影 709"
    case elegantFinal = "典雅电影最终增强"
    case elegantFresh = "典雅清新"
    case elegantGreen = "典雅绿调"
    case elegantTexture = "典雅质感"

    var id: String { rawValue }

    var displayName: String { rawValue }

    var filename: String? {
        switch self {
        case .none:
            return nil
        case .fujiFxn:
            return "Fuji-fxn"
        case .elegant709:
            return "典雅电影709-11-18"
        case .elegantFinal:
            return "典雅电影最终增强"
        case .elegantFresh:
            return "典雅清新709"
        case .elegantGreen:
            return "典雅绿调709"
        case .elegantTexture:
            return "典雅质感709"
        }
    }

    var description: String {
        switch self {
        case .none:
            return "No color grading applied"
        case .fujiFxn:
            return "Fuji-inspired creative film look"
        case .elegant709:
            return "Elegant cinematic look (709)"
        case .elegantFinal:
            return "Elegant final enhanced"
        case .elegantFresh:
            return "Fresh and clean look"
        case .elegantGreen:
            return "Green toned look"
        case .elegantTexture:
            return "Textured elegant look"
        }
    }

    var icon: String {
        switch self {
        case .none:
            return "xmark.circle"
        case .fujiFxn:
            return "camera.filters"
        case .elegant709:
            return "film.fill"
        case .elegantFinal:
            return "star.fill"
        case .elegantFresh:
            return "sparkles"
        case .elegantGreen:
            return "leaf.fill"
        case .elegantTexture:
            return "circle.hexagongrid.fill"
        }
    }
}

// MARK: - LUT Manager

@MainActor
final class LUTManager: ObservableObject {
    @Published private(set) var activeLUT: CubeLUT?
    @Published private(set) var availableBundledLUTs: [BundledLUT] = BundledLUT.allCases
    @Published private(set) var selectedBundledLUT: BundledLUT = .none
    @Published var lastError: Error?

    private let parser: CubeLUTParser

    init(parser: CubeLUTParser = CubeLUTParser()) {
        self.parser = parser

        // Load default LUT on initialization
        Task {
            await loadDefaultLUT()
        }
    }

    // MARK: - Bundled LUTs

    func loadBundledLUT(_ bundled: BundledLUT) async {
        guard bundled != .none else {
            activeLUT = nil
            selectedBundledLUT = .none
            lastError = nil
            return
        }

        guard let filename = bundled.filename else {
            activeLUT = nil
            selectedBundledLUT = .none
            return
        }

        // Try to load from bundle
        if let url = Bundle.main.url(forResource: filename, withExtension: "cube") {
            do {
                let lut = try parser.parse(from: url)
                activeLUT = lut
                selectedBundledLUT = bundled
                lastError = nil
            } catch {
                print("⚠️ Failed to load bundled LUT '\(filename)': \(error)")
                // Create a placeholder/identity LUT if file doesn't exist yet
                activeLUT = createPlaceholderLUT(name: bundled.displayName)
                selectedBundledLUT = bundled
                lastError = nil
            }
        } else {
            print("⚠️ Bundled LUT file not found: \(filename).cube")
            // Create a placeholder/identity LUT
            activeLUT = createPlaceholderLUT(name: bundled.displayName)
            selectedBundledLUT = bundled
            lastError = nil
        }
    }

    private func loadDefaultLUT() async {
        // Load Fuji-fxn by default
        await loadBundledLUT(.fujiFxn)
    }

    // MARK: - Custom LUTs

    func loadLUT(from url: URL) async {
        do {
            let lut = try parser.parse(from: url)
            activeLUT = lut
            selectedBundledLUT = .none // Custom LUT selected
            lastError = nil
        } catch {
            lastError = error
        }
    }

    // MARK: - Placeholder LUT

    private func createPlaceholderLUT(name: String) -> CubeLUT {
        // Create a simple identity LUT (no color change) as placeholder
        // This will be replaced when you provide actual LUT files
        let size = 16
        let dataSize = size * size * size * 4
        var data = Data(count: dataSize)

        data.withUnsafeMutableBytes { ptr in
            guard let baseAddress = ptr.baseAddress?.assumingMemoryBound(to: Float.self) else { return }

            for r in 0..<size {
                for g in 0..<size {
                    for b in 0..<size {
                        let index = (b * size * size + g * size + r) * 4
                        let rNorm = Float(r) / Float(size - 1)
                        let gNorm = Float(g) / Float(size - 1)
                        let bNorm = Float(b) / Float(size - 1)

                        baseAddress[index + 0] = rNorm
                        baseAddress[index + 1] = gNorm
                        baseAddress[index + 2] = bNorm
                        baseAddress[index + 3] = 1.0
                    }
                }
            }
        }

        return CubeLUT(
            name: "\(name) (Placeholder)",
            size: size,
            data: data,
            inputSpace: .appleLogAWG,
            outputSpace: .unspecified
        )
    }
}
