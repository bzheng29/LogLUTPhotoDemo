import Foundation
import Combine

@MainActor
final class LUTManager: ObservableObject {
    @Published private(set) var activeLUT: CubeLUT?
    @Published var lastError: Error?

    private let parser: CubeLUTParser

    init(parser: CubeLUTParser = CubeLUTParser()) {
        self.parser = parser
    }

    func loadLUT(from url: URL) async {
        do {
            let lut = try parser.parse(from: url)
            activeLUT = lut
            lastError = nil
        } catch {
            lastError = error
        }
    }
}
