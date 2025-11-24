import CoreImage
import CoreVideo
import ImageIO
import AVFoundation

private enum AppleLogMetadataKey {
    static let encodedFlag = "AppleLogEncoded"
}

struct AppleLogSampleMetadata {
    let colorSpace: CGColorSpace?
    let isAppleLogEncoded: Bool
    let transferFunction: String?

    init(pixelBuffer: CVPixelBuffer) {
        let attachments = CVBufferCopyAttachments(pixelBuffer, .shouldPropagate) as? [String: Any] ?? [:]
        let primaries = attachments[kCVImageBufferColorPrimariesKey as String] as? String
        self.transferFunction = attachments[kCVImageBufferTransferFunctionKey as String] as? String

        self.colorSpace = AppleLogSampleMetadata.colorSpace(for: primaries)
        self.isAppleLogEncoded = AppleLogSampleMetadata.isAppleLogTransfer(function: transferFunction)
    }

    private static func colorSpace(for primaries: String?) -> CGColorSpace? {
        guard let primaries else { return nil }

        // Use string comparisons to avoid CFString pattern matching issues
        if primaries == (kCVImageBufferColorPrimaries_P3_D65 as String) {
            return CGColorSpace(name: CGColorSpace.displayP3)
        } else if primaries == (kCVImageBufferColorPrimaries_ITU_R_2020 as String) {
            return CGColorSpace(name: CGColorSpace.itur_2020)
        } else if primaries == (kCVImageBufferColorPrimaries_ITU_R_709_2 as String) ||
                  primaries == (kCVImageBufferColorPrimaries_DCI_P3 as String) {
            return CGColorSpace(name: CGColorSpace.itur_709)
        }
        return nil
    }

    private static func isAppleLogTransfer(function: String?) -> Bool {
        guard let function else { return false }
        // Check for "AppleLog" or specific transfer function name if available
        if function.caseInsensitiveCompare("AppleLog") == .orderedSame {
            return true
        }
        return function.localizedCaseInsensitiveContains("AppleLog")
    }

    var isHLGTransfer: Bool {
        guard let transferFunction else { return false }
        return transferFunction == (kCVImageBufferTransferFunction_ITU_R_2100_HLG as String) ||
               transferFunction.localizedCaseInsensitiveContains("HLG")
    }

    var isPQTransfer: Bool {
        guard let transferFunction else { return false }
        return transferFunction == (kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String) ||
               transferFunction.localizedCaseInsensitiveContains("PQ")
    }

    func suggestedColorSpace(assumeAppleLog: Bool) -> CGColorSpace? {
        if assumeAppleLog || isAppleLogEncoded {
            return nil
        }
        // Prefer transfer-tagged spaces to preserve the EOTF for HLG/PQ inputs
        if isHLGTransfer, let hlg = CGColorSpace(name: CGColorSpace.itur_2100_HLG) {
            return hlg
        }
        if isPQTransfer, let pq = CGColorSpace(name: CGColorSpace.itur_2100_PQ) {
            return pq
        }
        return colorSpace
    }
}

extension CIImage {
    static func appleLogImage(from pixelBuffer: CVPixelBuffer,
                              context: String = "CIImage.appleLogImage",
                              assumeAppleLog: Bool = false) -> CIImage {
        let metadata = AppleLogSampleMetadata(pixelBuffer: pixelBuffer)
        let isLog = assumeAppleLog || metadata.isAppleLogEncoded
        AppleLogDebug.logPixelBuffer(pixelBuffer, metadata: metadata, context: context)
        var options: [CIImageOption: Any] = [:]
        // If Apple Log, DO NOT set a color space—explicitly null to prevent CI from matching/linearizing.
        // For non-Log input, tag with detected (or fallback P3) so CI knows the primaries.
        if isLog {
            options[.colorSpace] = NSNull()
        } else if let colorSpace = metadata.suggestedColorSpace(assumeAppleLog: assumeAppleLog) ?? CGColorSpace(name: CGColorSpace.displayP3) {
            options[.colorSpace] = colorSpace
        }
        let baseImage = CIImage(cvPixelBuffer: pixelBuffer, options: options)
        return baseImage.settingAppleLogEncoded(isLog)
    }

    func settingAppleLogEncoded(_ value: Bool) -> CIImage {
        return settingProperties([AppleLogMetadataKey.encodedFlag: value])
    }

    var appleLogEncoded: Bool {
        return (properties[AppleLogMetadataKey.encodedFlag] as? Bool) ?? false
    }
}

#if DEBUG
enum AppleLogDebug {
    private static let maxLogsPerContext = 8
    private static var pixelLogCounts: [String: Int] = [:]
    private static var imageLogCounts: [String: Int] = [:]

    private static var isEnabled: Bool {
        if let flag = ProcessInfo.processInfo.environment["APPLE_LOG_DEBUG"], flag == "1" {
            return true
        }
        return false
    }

    private static func canLogPixel(context: String) -> Bool {
        let count = pixelLogCounts[context, default: 0]
        guard count < maxLogsPerContext else { return false }
        pixelLogCounts[context] = count + 1
        return true
    }

    private static func canLogImage(context: String) -> Bool {
        let count = imageLogCounts[context, default: 0]
        guard count < maxLogsPerContext else { return false }
        imageLogCounts[context] = count + 1
        return true
    }

    static func logPixelBuffer(_ buffer: CVPixelBuffer,
                               metadata: AppleLogSampleMetadata,
                               context: String) {
        guard isEnabled, canLogPixel(context: context) else { return }
        var info: [String] = []
        if let attachments = CVBufferCopyAttachments(buffer, .shouldPropagate) as? [String: Any] {
            let formatted = attachments.map { key, value -> String in
                "\(key): \(value)"
            }.sorted().joined(separator: " | ")
            info.append("Attachments: \(formatted)")
        }

        let format = CVPixelBufferGetPixelFormatType(buffer)
        let width = CVPixelBufferGetWidth(buffer)
        let height = CVPixelBufferGetHeight(buffer)
        info.append(String(format: "Format: 0x%08X (%d×%d)", format, width, height))
        info.append("AppleLog?: \(metadata.isAppleLogEncoded ? "YES" : "NO")")

        let colorSpaceName = metadata.colorSpace?.name as String? ?? "nil"
        info.append("ColorSpace: \(colorSpaceName)")

        let count = pixelLogCounts[context] ?? 0
        print("🎨 [AppleLogDebug] \(context) #\(count)\n   " + info.joined(separator: "\n   "))
    }

    static func logCIImage(_ image: CIImage, context: String, isLogSignal: Bool) {
        guard isEnabled, canLogImage(context: context) else { return }
        let csName = image.colorSpace?.name as String? ?? "nil"
        let extent = image.extent
        let logFlag = image.appleLogEncoded ? "embedded" : (isLogSignal ? "assumed" : "linear")

        let count = imageLogCounts[context] ?? 0
        print("""
🧪 [AppleLogDebug] \(context) #\(count)
   extent: \(extent)
   colorSpace: \(csName)
   appleLogFlag: \(logFlag)
""")
    }
}
#else
enum AppleLogDebug {
    static func logPixelBuffer(_ buffer: CVPixelBuffer,
                               metadata: AppleLogSampleMetadata,
                               context: String) {}

    static func logCIImage(_ image: CIImage, context: String, isLogSignal: Bool) {}
}
#endif
