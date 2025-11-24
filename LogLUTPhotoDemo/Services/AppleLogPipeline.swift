import CoreImage
import CoreImage.CIFilterBuiltins
import MetalKit
import simd

// 负责将 Apple Log 素材转换、套 LUT、混合并输出的核心管线。
final class AppleLogPipeline {
    private let ciContext: CIContext
    private let workingColorSpace: CGColorSpace
    private let displayColorSpace: CGColorSpace
    private let rec709ColorSpace: CGColorSpace
    private let appleLogKernel: CIKernel?
    private let appleLogDecodeKernel: CIKernel?
    private let hlgDecodeKernel: CIKernel?
    // Default ON so logs are captured; set APPLE_LOG_DEBUG=0 to silence.
    static let debugLoggingEnabled = ProcessInfo.processInfo.environment["APPLE_LOG_DEBUG"] != "0"

    // Kernel for Shadow Lift (Reinhard-ish Tone Mapping)
    static let shadowLiftKernel = CIColorKernel(source:
        """
        kernel vec4 shadowLift(__sample pixel) {
            vec3 color = pixel.rgb;
            
            // 1. Black Pedestal: Lift deep blacks slightly to prevent crushing.
            // 0.01 is roughly code value 10 in 10-bit, providing a safer floor for shadows.
            color = max(vec3(0.0), color + 0.01);
            
            // 2. Lift Formula: x / (x + 0.18) * (x * 2.0 + 0.18)
            vec3 lifted = color / (color + 0.18) * (color * 2.0 + 0.18);
            return vec4(lifted, pixel.a);
        }
        """
    )
    
    // Kernel for Highlight Compression (Shoulder Roll-off)
    // "If value is low, leave it alone. If value is high, bend it down smoothly."
    // We use a Soft Knee at 1.0. Values > 1.0 are compressed.
    static let highlightCompressionKernel = CIColorKernel(source:
        """
        kernel vec4 highlightCompression(__sample pixel) {
            vec3 color = pixel.rgb;
            float threshold = 1.0;
            
            // Soft Knee Compression
            // If x < threshold, return x
            // If x >= threshold, return threshold + (x - threshold) / (1.0 + (x - threshold) * 0.5)
            
            vec3 compressed = color;
            
            // R
            if (color.r > threshold) {
                compressed.r = threshold + (color.r - threshold) / (1.0 + (color.r - threshold) * 0.5);
            }
            // G
            if (color.g > threshold) {
                compressed.g = threshold + (color.g - threshold) / (1.0 + (color.g - threshold) * 0.5);
            }
            // B
            if (color.b > threshold) {
                compressed.b = threshold + (color.b - threshold) / (1.0 + (color.b - threshold) * 0.5);
            }
            
            return vec4(compressed, pixel.a);
        }
        """
    )

    init(context: CIContext? = nil) {
        // Prefer AWG/BT.2020 linear as working space for Apple Log
        workingColorSpace = CGColorSpace(name: CGColorSpace.extendedLinearITUR_2020)
            ?? CGColorSpace(name: CGColorSpace.linearITUR_2020)
            ?? CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
        displayColorSpace = CGColorSpace(name: CGColorSpace.displayP3)!
        rec709ColorSpace = CGColorSpace(name: CGColorSpace.itur_709)!
        let options: [CIContextOption: Any] = [
            .workingColorSpace: workingColorSpace,
            .outputColorSpace: displayColorSpace
        ]
        self.ciContext = context ?? CIContext(options: options)
        self.appleLogKernel = AppleLogPipeline.loadAppleLogKernel(functionName: "appleLogEncodeKernelDefault",
                                                                  fallbackSource: AppleLogPipeline.encodeKernelSource)
        self.appleLogDecodeKernel = AppleLogPipeline.loadAppleLogKernel(functionName: "appleLogDecodeKernelDefault",
                                                                        fallbackSource: AppleLogPipeline.decodeKernelSource)
        self.hlgDecodeKernel = try? CIColorKernel(source: AppleLogPipeline.hlgDecodeKernelSource)
    }

    var context: CIContext {
        ciContext
    }

    private func debugLog(_ message: String) {
        guard Self.debugLoggingEnabled else { return }
        print(message)
    }

    // 处理顺序：统一到 AWG 线性 → Apple Log 编码 → LUT → 根据 LUT 输出色域再转换 → 按强度混合。
    func process(_ sourceImage: CIImage, lut: CubeLUT, intensity: Float, isAppleLogEncoded: Bool = false, inputGain: Float? = nil) -> CIImage? {
        let workingSpace = AppleLogPipeline.workingSpace(for: lut)
        let sourceSpace = sourceImage.colorSpace ?? displayColorSpace
        let sourceIsAWGLinear = AppleLogPipeline.isAWGPrimaries(sourceImage.colorSpace ?? displayColorSpace)
        
        // 1. Determine if input is Apple Log
        // If explicitly flagged (e.g. from Scientific Pipeline), trust it.
        // Otherwise check metadata.
        // 1. Determine if input is Apple Log
        // If explicitly flagged (e.g. from Scientific Pipeline), trust it.
        let isLog = isAppleLogEncoded
        
        var appleLog: CIImage
        var workingLinear: CIImage
        
        if isLog {
            // Input is ALREADY Apple Log (e.g. from Scientific Pipeline or Log Video)
            // We assume it is already in AWG color space if it came from our pipeline.
            
            // CRITICAL FIX: Tag the image as AWG so Core Image doesn't assume P3.
            // The Scientific Pipeline returns a nil-space CIImage (raw numbers).
            // We must label it "Apple Wide Gamut" before touching it.
            appleLog = tagColorSpace(sourceImage, colorSpace: workingColorSpace)
            
            debugLog("✅ [Pipeline] Input is already Apple Log. Tagged as AWG. Skipping SDR->Log conversion.")
            logPixelValue(appleLog, label: "Apple Log Input (Passthrough & Tagged)")
            
            // We still need 'workingLinear' for the "Original" view in the mix.
            // So we decode Log -> Linear.
            workingLinear = decodeAppleLog(appleLog)
            
        } else if sourceIsAWGLinear {
            debugLog("ℹ️ [Pipeline] Processing as Linear AWG input")
            workingLinear = sourceImage
            logPixelValue(workingLinear, label: "Working Linear (Passthrough)")
            
            appleLog = applyAppleLogTransfer(to: workingLinear)
            appleLog = tagColorSpace(appleLog, colorSpace: workingColorSpace)
            logPixelValue(appleLog, label: "Apple Log (from AWG Linear)")
            
            // Exposure & Black Level Verification Log
            if Self.debugLoggingEnabled {
                // Sample center pixel
                let extent = appleLog.extent
                let center = CGPoint(x: extent.midX, y: extent.midY)
                var bitmap = [Float](repeating: 0, count: 4)
                ciContext.render(appleLog, toBitmap: &bitmap, rowBytes: 16, bounds: CGRect(origin: center, size: CGSize(width: 1, height: 1)), format: .RGBAf, colorSpace: nil)
                let logVal = bitmap[0] // Red channel as proxy
                
                print("🎯 [Exposure Check] LUT: \(lut.name)")
                print("   - Center Log Value: \(String(format: "%.4f", logVal))")
            }
        } else {
            let sourceName = sourceSpace.name as String? ?? "nil"
            let isLinearP3 = sourceName.localizedCaseInsensitiveContains("displayp3")
            let nonLogLabel = isLinearP3 ? "Linear P3 input (RAW)" : "SDR/Unknown input"
            debugLog("⚠️ [Pipeline] Processing as NON-Log input: \(nonLogLabel) -> working linear")
            if isLinearP3 {
                // P3 RAW: Convert to Working Space (Rec2020) before processing.
                // User requested Linear P3 -> Rec2020.
                workingLinear = convertToWorkingLinear(sourceImage, space: workingSpace)
            } else {
                workingLinear = convertToWorkingLinear(sourceImage, space: workingSpace)
            }
            if isLinearP3 {
                // P3 RAW: Auto-Expose to target Middle Gray.
                // 1. Calculate Average Luminance
                // --- AUTO-EXPOSURE (Smart Metering) ---
                // Problem: EDR highlights (values > 1.0) skew the average up, causing underexposure.
                // Solution: Meter on a CLAMPED version of the image (0-1 range).
                // This ignores the "intensity" of the sun/lights and focuses on the scene structure.
                
                var clampedEV: Float = 0.0
                
                if let gain = inputGain {
                    // --- ISP OPINION (Robust) ---
                    // Use the Baseline Exposure + Bias calculated by Apple's ISP.
                    // This is much more reliable than our manual metering.
                    let autoEV = log2(gain)
                    clampedEV = max(0.0, min(8.0, autoEV))
                    debugLog("💡 [AutoExp] Using ISP Gain: \(gain) -> EV: \(clampedEV)")
                } else {
                    // --- MANUAL METERING (Fallback) ---
                    var avgR: Float = 0.5
                    var avgG: Float = 0.5
                    var avgB: Float = 0.5
                    
                    // 1. Clamp to SDR (0-1) for metering
                    let clampedForMetering = workingLinear.applyingFilter("CIColorClamp", parameters: [
                        "inputMinComponents": CIVector(x: 0, y: 0, z: 0, w: 0),
                        "inputMaxComponents": CIVector(x: 1, y: 1, z: 1, w: 1)
                    ])
                    
                    let extent = workingLinear.extent
                    if extent.width > 0 && extent.height > 0 {
                        // Use Center 50% for metering (wider than before to catch more context)
                        let width = extent.width * 0.5
                        let height = extent.height * 0.5
                        let x = extent.origin.x + width * 0.5
                        let y = extent.origin.y + height * 0.5
                        let centerRect = CGRect(x: x, y: y, width: width, height: height)
                        
                        if let avgFilter = CIFilter(name: "CIAreaAverage") {
                            avgFilter.setValue(clampedForMetering, forKey: kCIInputImageKey)
                            avgFilter.setValue(CIVector(cgRect: centerRect), forKey: kCIInputExtentKey)
                            if let output = avgFilter.outputImage {
                                var bitmap = [Float](repeating: 0, count: 4)
                                ciContext.render(output, toBitmap: &bitmap, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBAf, colorSpace: nil)
                                avgR = bitmap[0]
                                avgG = bitmap[1]
                                avgB = bitmap[2]
                            }
                        }
                    }
                    
                    let avgLuminance = 0.2126 * avgR + 0.7152 * avgG + 0.0722 * avgB
                    let safeLuma = max(avgLuminance, 0.0001)
                    
                    // Target: Map SDR Average to 0.25 (Brighter, more "Pop" than 0.18)
                    let targetLuma: Float = 0.25
                    let exposureGain = targetLuma / safeLuma
                    
                    // Convert Gain to EV: EV = log2(Gain)
                    let autoEV = log2(exposureGain)
                    
                    // Clamp EV: Never darken below baseline (min 0.0), allow boost up to +6.0
                    clampedEV = max(0.0, min(6.0, autoEV))
                    
                    debugLog("💡 [AutoExp] Clamped Metering (0-1). AvgLuma=\(String(format: "%.4f", avgLuminance)) -> Gain=\(String(format: "%.2f", exposureGain)) -> EV=\(String(format: "%.2f", clampedEV))")
                }
                
                workingLinear = applyExposureEV(workingLinear, ev: clampedEV)
                
                // --- SHADOW LIFT (User Requested Fix) ---
                // Algorithm: color / (color + 0.18) * (color * 2.0 + 0.18)
                // This lifts deep shadows while preserving the neon highlights.
                if let liftKernel = AppleLogPipeline.shadowLiftKernel {
                    let lifted = liftKernel.apply(extent: workingLinear.extent, arguments: [workingLinear])
                    if let lifted = lifted {
                        workingLinear = lifted
                        debugLog("✨ [Pipeline] Applied Shadow Lift Tone Mapping")
                    }
                }
                
                // --- HIGHLIGHT COMPRESSION (Shoulder Roll-off) ---
                // Compresses values > 1.0 to squeeze EDR data into Log container.
                if let compressKernel = AppleLogPipeline.highlightCompressionKernel {
                    let compressed = compressKernel.apply(extent: workingLinear.extent, arguments: [workingLinear])
                    if let compressed = compressed {
                        workingLinear = compressed
                        debugLog("✨ [Pipeline] Applied Highlight Compression (Shoulder)")
                    }
                }
            }
            logPixelValue(workingLinear, label: isLinearP3 ? "Working Linear (Exposed + Lifted + Compressed)" : "Working Linear (from SDR)")
            
            appleLog = applyAppleLogTransfer(to: workingLinear)
            debugLog("   -> SDR Converted. Working Linear space = \(workingLinear.colorSpace?.name as String? ?? "nil")")
            logPixelValue(appleLog, label: "Apple Log (Encoded from SDR)")
        }

        guard let lutImage = applyLUT(appleLog, lut: lut) else {
            return nil
        }
        logPixelValue(lutImage, label: "LUT Output")

        let displayOriginal = convertToDisplaySpace(workingLinear, space: workingSpace)
        let displayLUT = convertLUTOutput(lutImage, lut: lut, workingSpace: workingSpace)

        let targetExtent = sourceImage.extent
        let displayOriginalCropped = displayOriginal.cropped(to: targetExtent)
        let displayLUTCropped = displayLUT.cropped(to: targetExtent)

        let mixed = mix(original: displayOriginalCropped,
                        graded: displayLUTCropped,
                        intensity: intensity)
        logPixelValue(mixed, label: "Final Output")
        // Ensure output extent matches the source to avoid edge mismatches.
        let final = mixed.cropped(to: targetExtent)
        return tagColorSpace(final, colorSpace: displayColorSpace)
    }

    func render(_ image: CIImage, to url: URL, format: CIFormat = .RGBAh) throws {
        let colorSpace = displayColorSpace
        try ciContext.writePNGRepresentation(of: image,
                                             to: url,
                                             format: format,
                                             colorSpace: colorSpace)
    }
}

private final class AppleLogPipelineWarnings {
    static let shared = AppleLogPipelineWarnings()
    private var hasLoggedNonLogInput = false
    private var hasLoggedLUTConfig = false
    private var isEnabled: Bool {
        AppleLogPipeline.debugLoggingEnabled
    }

    func logNonLogInput(isLog: Bool, isLinearAWG: Bool) {
        guard !isLog, !isLinearAWG, isEnabled, !hasLoggedNonLogInput else { return }
        hasLoggedNonLogInput = true
        print("⚠️ [AppleLogPipeline] Incoming frames are not Apple Log (transfer function metadata missing). Encoding SDR to Apple Log before LUT.")
    }

    func logLUTConfig(inputSpace: CubeLUT.InputSpace, outputSpace: CubeLUT.OutputSpace) {
        guard isEnabled, !hasLoggedLUTConfig else { return }
        hasLoggedLUTConfig = true
        print("📊 [AppleLogPipeline] LUT Configuration:")
        print("   - Input space: \(inputSpace)")
        print("   - Output space: \(outputSpace)")
    }
}

// MARK: - Private helpers

private extension AppleLogPipeline {
    enum WorkingSpace {
        case appleWideGamut
        case rec709
    }

    // Apple Log uses BT.2020 primaries.
    // We treat "AWG" (Apple Wide Gamut) as BT.2020 in this pipeline.
    // Matrix: Display P3 -> BT.2020
    static let p3ToAWGMatrix = simd_float3x3(rows: [
        SIMD3(0.731381, 0.123051, 0.145568),
        SIMD3(0.039880, 0.813966, 0.146153),
        SIMD3(0.016111, 0.066708, 0.917181)
    ])

    // Matrix: BT.2020 -> Display P3
    static let awgToP3Matrix = simd_float3x3(rows: [
        SIMD3(1.381978, -0.193471, -0.188507),
        SIMD3(-0.064189, 1.253795, -0.189605),
        SIMD3(-0.019607, -0.087792, 1.107399)
    ])

    static let p3ToRec709Matrix = simd_float3x3(rows: [
        SIMD3(1.224940, -0.224940, 0.0),
        SIMD3(-0.042057, 1.042057, 0.0),
        SIMD3(-0.019638, -0.078636, 1.098274)
    ])

    static let rec709ToP3Matrix = simd_float3x3(rows: [
        SIMD3(0.822462, 0.177538, 0.0),
        SIMD3(0.033194, 0.966806, 0.0),
        SIMD3(0.017083, 0.072397, 0.910520)
    ])

    static func isAWGPrimaries(_ colorSpace: CGColorSpace) -> Bool {
        guard let name = colorSpace.name as String? else { return false }
        let awgNames: Set<String> = [
            CGColorSpace.itur_2020 as String,
            CGColorSpace.extendedLinearITUR_2020 as String,
            CGColorSpace.linearITUR_2020 as String,
            CGColorSpace.itur_2100_PQ as String,
            CGColorSpace.itur_2100_HLG as String
        ]
        if awgNames.contains(name) { return true }
        // Fallback string match for BT.2020 variants that may not be covered above.
        return name.localizedCaseInsensitiveContains("itur_2020") ||
               name.localizedCaseInsensitiveContains("bt2020")
    }

    static func workingSpace(for lut: CubeLUT) -> WorkingSpace {
        switch lut.inputSpace {
        case .linearRec709:
            return .rec709
        default:
            return .appleWideGamut
        }
    }

    static func loadAppleLogKernel(functionName: String, fallbackSource: String) -> CIKernel? {
        // Try to load from metallib first
        if let metallibURL = Bundle.main.url(forResource: "default", withExtension: "metallib") {
            do {
                let data = try Data(contentsOf: metallibURL)
                let kernel = try CIKernel(functionName: functionName, fromMetalLibraryData: data)
                if debugLoggingEnabled {
                    // print("✅ [AppleLogPipeline] Loaded Metal kernel '\(functionName)' from metallib")
                }
                return kernel
            } catch {
                if debugLoggingEnabled {
                    print("⚠️ [AppleLogPipeline] Failed to load '\(functionName)' from metallib: \(error)")
                }
            }
        } else {
            if debugLoggingEnabled {
                print("⚠️ [AppleLogPipeline] default.metallib not found in bundle")
            }
        }

        // Fall back to CIColorKernel
        if debugLoggingEnabled {
            print("🔄 [AppleLogPipeline] Using fallback CIColorKernel for '\(functionName)'")
        }
        return try? CIColorKernel(source: fallbackSource)
    }

    static let hlgDecodeKernelSource = """
        kernel vec4 hlgDecode(__sample s) {
            const float a = 0.17883277;
            const float b = 1.0 - 4.0 * a;  // 0.28466892
            const float c = 0.55991073;

            float3 v = clamp(s.rgb, 0.0, 1.0);
            float3 lin;
            for (int i = 0; i < 3; ++i) {
                if (v[i] <= 0.5) {
                    lin[i] = (v[i] * v[i]) / 3.0;
                } else {
                    lin[i] = (exp((v[i] - c) / a) + b) / 12.0;
                }
            }
            return vec4(lin, s.a);
        }
        """

    static let encodeKernelSource = """
        kernel vec4 appleLogFallback(__sample s) {
            const float R0 = -0.05641088;
            const float RI = 0.01;
            const float C = 47.28711236;
            const float BETA = 0.00964052;
            const float GAMMA = 0.08550479;
            const float DELTA = 0.69336945;

            float3 encoded;
            float3 value = max(s.rgb, float3(0.0));
            for (int i = 0; i < 3; ++i) {
                float component = value[i];
                if (component < RI) {
                    float delta = component - R0;
                    encoded[i] = C * delta * delta;
                } else {
                    encoded[i] = GAMMA * log2(component + BETA) + DELTA;
                }
            }

            return vec4(clamp(encoded, 0.0, 1.0), s.a);
        }
        """

    static let decodeKernelSource = """
        kernel vec4 appleLogDecodeFallback(__sample s) {
            const float R0 = -0.05641088;
            const float RI = 0.01;
            const float C = 47.28711236;
            const float BETA = 0.00964052;
            const float GAMMA = 0.08550479;
            const float DELTA = 0.69336945;
            const float cutoff = C * (RI - R0) * (RI - R0);

            float3 decoded;
            float3 value = max(s.rgb, float3(0.0));
            for (int i = 0; i < 3; ++i) {
                float component = value[i];
                if (component < cutoff) {
                    decoded[i] = sqrt(component / C) + R0;
                } else {
                    decoded[i] = exp2((component - DELTA) / GAMMA) - BETA;
                }
            }

            return vec4(clamp(decoded, 0.0, 65504.0), s.a);
        }
        """

    func isHLG(_ image: CIImage) -> Bool {
        guard let name = image.colorSpace?.name as String? else { return false }
        return name == (CGColorSpace.itur_2100_HLG as String) ||
               name.localizedCaseInsensitiveContains("hlg")
    }

    func convertToWorkingLinear(_ image: CIImage, space: WorkingSpace) -> CIImage {
        switch space {
        case .appleWideGamut:
            return convertToAWGLinear(image)
        case .rec709:
            return convertToRec709Linear(image)
        }
    }

    func convertToAWGLinear(_ image: CIImage) -> CIImage {
        let sourceSpace = image.colorSpace ?? displayColorSpace
        let sourceName = sourceSpace.name as String? ?? "nil"
        debugLog("   [Convert] Source Space: \(sourceName)")
        
        // If the source is already BT.2020/HLG/PQ (same primaries as AWG), skip P3 matrix.
        let isAWGPrimaries = Self.isAWGPrimaries(sourceSpace)
        debugLog("   [Convert] Is Source AWG Primaries? \(isAWGPrimaries)")
        
        let matched = image.matchedToWorkingSpace(from: sourceSpace) ?? image

        // Ensure working colorSpace is attached for downstream stages
        let taggedMatch = tagColorSpace(matched, colorSpace: workingColorSpace)
        
        if isAWGPrimaries {
            debugLog("   [Convert] Source is already AWG-compatible. Skipping conversion.")
            return taggedMatch
        }

        // If working space is P3 (or other), matched is in that space. 
        // We assume it's P3-like and convert P3 values -> AWG values manually.
        debugLog("   [Convert] Applying Manual P3 -> AWG Matrix.")
        let converted = taggedMatch.applyingColorMatrix(Self.p3ToAWGMatrix) ?? taggedMatch
        // Re-tag after matrix in case CI lost colorSpace
        return tagColorSpace(converted, colorSpace: workingColorSpace)
    }

    func convertToRec709Linear(_ image: CIImage) -> CIImage {
        let sourceSpace = image.colorSpace ?? displayColorSpace
        let linearP3 = image.matchedToWorkingSpace(from: sourceSpace) ?? image
        let rec709 = linearP3.applyingColorMatrix(Self.p3ToRec709Matrix) ?? linearP3
        return tagColorSpace(rec709, colorSpace: rec709ColorSpace)
    }

    func applyAppleLogTransfer(to image: CIImage) -> CIImage {
        guard let kernel = appleLogKernel else { return image }
        let arguments = [image as Any]
        let encoded = kernel.apply(extent: image.extent,
                                   roiCallback: { _, rect in rect },
                                   arguments: arguments) ?? image
        return tagColorSpace(encoded, colorSpace: workingColorSpace)
    }

    func decodeAppleLog(_ image: CIImage) -> CIImage {
        guard let kernel = appleLogDecodeKernel else { return image }
        let arguments = [image as Any]
        let decoded = kernel.apply(extent: image.extent,
                                   roiCallback: { _, rect in rect },
                                   arguments: arguments) ?? image
        return tagColorSpace(decoded, colorSpace: workingColorSpace)
    }

    func decodeHLG(_ image: CIImage) -> CIImage {
        guard let kernel = hlgDecodeKernel else { return image }
        let arguments = [image as Any]
        let decoded = kernel.apply(extent: image.extent,
                                   roiCallback: { _, rect in rect },
                                   arguments: arguments) ?? image
        if let awg = CGColorSpace(name: CGColorSpace.itur_2020) {
            return tagColorSpace(decoded, colorSpace: awg)
        }
        return decoded
    }

    func applyLUT(_ image: CIImage, lut: CubeLUT) -> CIImage? {
        // Use standard CIColorCube for raw data lookup.
        // We strip the color space from the input image to prevent Core Image from performing 
        // any color matching. We want the "Apple Log" encoded pixel values to be used directly 
        // as coordinates into the LUT.
        guard let filter = CIFilter(name: "CIColorCube") else { return nil }
        
        // Strip color space (set to null)
        let rawDataImage = image.settingProperties([CIImageOption.colorSpace: NSNull()])
        
        filter.setValue(rawDataImage, forKey: kCIInputImageKey)
        filter.setValue(lut.size, forKey: "inputCubeDimension")
        filter.setValue(lut.data, forKey: "inputCubeData")
        
        // The output of the LUT depends on the LUT's output space.
        // We must tag it correctly so downstream conversions work.
        let outputSpace: CGColorSpace
        switch lut.outputSpace {
        case .rec709:
            outputSpace = rec709ColorSpace
        case .displayP3:
            outputSpace = displayColorSpace
        case .unspecified:
            // If LUT outputs Log, we assume it's still in the working space (AWG).
            // Note: This might need decoding if downstream expects Linear.
            outputSpace = workingColorSpace
        }
        
        return filter.outputImage.map { tagColorSpace($0, colorSpace: outputSpace) }
    }

    func convertToDisplaySpace(_ image: CIImage, space: WorkingSpace) -> CIImage {
        switch space {
        case .appleWideGamut:
            return convertAWGLinearToDisplay(image)
        case .rec709:
            return convertRec709LinearToDisplay(image)
        }
    }

    func convertAWGLinearToDisplay(_ image: CIImage) -> CIImage {
        let p3Linear = image.applyingColorMatrix(Self.awgToP3Matrix) ?? image
        return convertLinearP3ToDisplay(p3Linear)
    }

    func convertRec709LinearToDisplay(_ image: CIImage) -> CIImage {
        let p3Linear = image.applyingColorMatrix(Self.rec709ToP3Matrix) ?? image
        return convertLinearP3ToDisplay(p3Linear)
    }

    func convertLinearP3ToDisplay(_ image: CIImage) -> CIImage {
        image.matchedFromWorkingSpace(to: displayColorSpace) ?? image
    }

    func convertLUTOutput(_ image: CIImage, lut: CubeLUT, workingSpace: WorkingSpace) -> CIImage {
        switch lut.outputSpace {
        case .rec709:
            // The LUT has already converted Log -> Rec.709 (Gamma 2.4).
            // We just need to map Rec.709 to the Display Color Space (P3).
            return convertRec709ToDisplay(image)
            
        case .displayP3:
            // The LUT output is already in Display P3.
            return image
            
        case .unspecified:
            // Assume the LUT preserves the input transfer function (Apple Log).
            // This is typical for creative LUTs that are "Log-to-Log".
            let linearImage = decodeAppleLog(image)
            return convertToDisplaySpace(linearImage, space: workingSpace)
        }
    }
    
    func convertRec709ToDisplay(_ image: CIImage) -> CIImage {
        // If the image is Rec.709, we need to map it to the Display Color Space (P3).
        // CIImage with no color space is treated as generic.
        // We can assign Rec.709 color space and let CoreImage handle the match.
        let rec709Image = image.matchedToWorkingSpace(from: rec709ColorSpace) ?? image
        return rec709Image.matchedFromWorkingSpace(to: displayColorSpace) ?? rec709Image
    }

    /// Apply an exposure gain in EV to brighten dark linear inputs (e.g., RAW P3) before Log encoding.
    func applyExposureEV(_ image: CIImage, ev: Float) -> CIImage {
        guard ev != 0 else { return image }
        let adjusted = image.applyingFilter("CIExposureAdjust", parameters: ["inputEV": NSNumber(value: ev)]) ?? image
        // Preserve color space tag if CI drops it.
        if let cs = image.colorSpace {
            return tagColorSpace(adjusted, colorSpace: cs)
        }
        return adjusted
    }

    func lutInputColorSpace(for inputSpace: CubeLUT.InputSpace) -> CGColorSpace? {
        switch inputSpace {
        case .appleLogAWG, .logC:
            // Apple Log / LogC LUTs assume BT.2020 or AWG primaries.
            return CGColorSpace(name: CGColorSpace.itur_2020) ?? workingColorSpace
        case .linearRec709:
            return rec709ColorSpace
        }
    }

    public func logPixelValue(_ image: CIImage, label: String) {
        guard Self.debugLoggingEnabled else { return }
        
        let extent = image.extent
        guard extent.width > 0 && extent.height > 0 else { return }
        
        // 1. Average
        var avgR: Float = 0
        var avgG: Float = 0
        var avgB: Float = 0
        
        if let avgFilter = CIFilter(name: "CIAreaAverage") {
            avgFilter.setValue(image, forKey: kCIInputImageKey)
            avgFilter.setValue(CIVector(cgRect: extent), forKey: kCIInputExtentKey)
            if let output = avgFilter.outputImage {
                var bitmap = [Float](repeating: 0, count: 4)
                ciContext.render(output, toBitmap: &bitmap, rowBytes: 16, bounds: CGRect(x: 0, y: 0, width: 1, height: 1), format: .RGBAf, colorSpace: nil)
                avgR = bitmap[0]
                avgG = bitmap[1]
                avgB = bitmap[2]
            }
        }
        
        // 2. Min/Max
        var minR: Float = 0, minG: Float = 0, minB: Float = 0
        var maxR: Float = 0, maxG: Float = 0, maxB: Float = 0
        
        if let minMaxFilter = CIFilter(name: "CIAreaMinMax") {
            minMaxFilter.setValue(image, forKey: kCIInputImageKey)
            minMaxFilter.setValue(CIVector(cgRect: extent), forKey: kCIInputExtentKey)
            if let output = minMaxFilter.outputImage {
                // Output is 2x1 pixels: [0,0] is Min, [1,0] is Max
                var bitmap = [Float](repeating: 0, count: 8)
                ciContext.render(output, toBitmap: &bitmap, rowBytes: 32, bounds: CGRect(x: 0, y: 0, width: 2, height: 1), format: .RGBAf, colorSpace: nil)
                minR = bitmap[0]; minG = bitmap[1]; minB = bitmap[2]
                maxR = bitmap[4]; maxG = bitmap[5]; maxB = bitmap[6]
            }
        }
        
        print("   🎨 [PixelProbe] \(label)")
        print("      -> Avg: R=\(String(format: "%.4f", avgR)) G=\(String(format: "%.4f", avgG)) B=\(String(format: "%.4f", avgB))")
        print("      -> Min: R=\(String(format: "%.4f", minR)) G=\(String(format: "%.4f", minG)) B=\(String(format: "%.4f", minB))")
        print("      -> Max: R=\(String(format: "%.4f", maxR)) G=\(String(format: "%.4f", maxG)) B=\(String(format: "%.4f", maxB))")
    }
    
    /// Explicitly tags an image with a color space, ensuring CI keeps it after kernel/filter chains.
    func tagColorSpace(_ image: CIImage, colorSpace: CGColorSpace) -> CIImage {
        if let filter = CIFilter(name: "CIAssignColorSpace") {
            filter.setValue(image, forKey: kCIInputImageKey)
            filter.setValue(colorSpace, forKey: "inputColorSpace")
            if let output = filter.outputImage {
                let assigned = output.settingProperties([CIImageOption.colorSpace: colorSpace])
                if image.appleLogEncoded {
                    return assigned.settingAppleLogEncoded(true)
                }
                return assigned
            }
        }

        let tagged = image.settingProperties([CIImageOption.colorSpace: colorSpace])
        if image.appleLogEncoded {
            return tagged.settingAppleLogEncoded(true)
        }
        return tagged
    }

    func mix(original: CIImage, graded: CIImage, intensity: Float) -> CIImage {
        let clamped = max(0, min(1, intensity))
        if clamped <= 0 { return original }
        if clamped >= 1 { return graded }

        guard let filter = CIFilter(name: "CIBlendWithAlphaMask") else {
            return graded
        }
        let maskColor = CIColor(red: CGFloat(clamped),
                                green: CGFloat(clamped),
                                blue: CGFloat(clamped),
                                alpha: 1)
        let maskImage = CIImage(color: maskColor).cropped(to: graded.extent)
        filter.setValue(graded, forKey: kCIInputImageKey)
        filter.setValue(original, forKey: kCIInputBackgroundImageKey)
        filter.setValue(maskImage, forKey: kCIInputMaskImageKey)
        return filter.outputImage ?? graded
    }
}

// MARK: - Scientific Pipeline Extensions

struct DNGMetadata {
    let blackLevel: CGFloat
    let whiteLevel: CGFloat
    let forwardMatrix: [CGFloat] // 3x3 Matrix (Camera -> XYZ D50)
    let colorMatrix: [CGFloat]   // 3x3 Matrix (XYZ -> Camera, usually inverse)
    let baselineExposure: CGFloat
    let asShotNeutral: [CGFloat] // White Balance (R, G, B)
}

extension AppleLogPipeline {
    
    /// Scientific Pipeline: ProRAW -> Apple Log 2
    /// Implements the rigorous math defined in the Apple Log 2 White Paper.
    func processScientific(_ input: CIImage, metadata: DNGMetadata) -> CIImage {
        debugLog("🧪 [Scientific] Starting Pipeline...")
        debugLog("   -> Black: \(metadata.blackLevel), White: \(metadata.whiteLevel)")
        debugLog("   -> Baseline Exp: \(metadata.baselineExposure)")
        debugLog("   -> WB (AsShotNeutral): \(metadata.asShotNeutral)")
        
        // 1. Normalize: (Pixel - Black) / (White - Black)
        // CRITICAL: Core Image's RAW engine usually normalizes ProRAW to 0-1 automatically.
        // However, the DNG metadata might report WhiteLevel as 65535.
        // If we divide by 65535 again, we destroy the image.
        // We assume the input is ALREADY scaled to 0-1 relative to WhiteLevel.
        // We only need to subtract the Black Level if it hasn't been subtracted.
        // But if BlackLevel is 0 (as seen in logs), this is a no-op.
        // We will apply a "Safe Normalize" that assumes 0-1 input range.
        // 1. Normalize: (Pixel - Black) / (White - Black)
        let normalized = normalize(input, black: metadata.blackLevel, white: metadata.whiteLevel)
        logPixelValue(normalized, label: "1. Normalized (0-1)")
        
        // --- SCIENTIFIC ANALYSIS (Center-Weighted Statistics) ---
        // We calculate the average color of the CENTER 25% of the image to drive Auto-WB and Auto-Exposure.
        // This avoids bright windows or dark corners skewing the result.
        var rAvg: Float = 0.5
        var gAvg: Float = 0.5
        var bAvg: Float = 0.5
        
        let extent = normalized.extent
        if extent.width > 0 && extent.height > 0 {
            // Define Center 25% Rect
            let width = extent.width * 0.5
            let height = extent.height * 0.5
            let x = extent.origin.x + width * 0.5
            let y = extent.origin.y + height * 0.5
            let centerRect = CGRect(x: x, y: y, width: width, height: height)
            
            let averageImage = normalized.applyingFilter("CIAreaAverage", parameters: [
                kCIInputImageKey: normalized,
                kCIInputExtentKey: CIVector(cgRect: centerRect)
            ])
            var bitmap = [Float](repeating: 0, count: 4)
            ciContext.render(averageImage,
                             toBitmap: &bitmap,
                             rowBytes: 16,
                             bounds: CGRect(x: 0, y: 0, width: 1, height: 1),
                             format: .RGBAf,
                             colorSpace: nil)
            rAvg = bitmap[0]
            gAvg = bitmap[1]
            bAvg = bitmap[2]
            debugLog("🧪 [Scientific] Center-Weighted Average (25%): R=\(String(format: "%.4f", rAvg)) G=\(String(format: "%.4f", gAvg)) B=\(String(format: "%.4f", bAvg))")
        }
        
        // --- SCIENTIFIC WHITE BALANCE (Gray World) ---
        var effectiveNeutral = metadata.asShotNeutral
        if effectiveNeutral == [1.0, 1.0, 1.0] {
            debugLog("⚠️ [Scientific] AsShotNeutral is [1,1,1]. Using Gray World Auto-WB (Center).")
            
            let safeR = max(rAvg, 0.0001)
            let safeG = max(gAvg, 0.0001)
            let safeB = max(bAvg, 0.0001)
            
            // Gray World: Force Average R and B to match Average G
            let rGain = safeG / safeR
            let gGain: Float = 1.0
            let bGain = safeG / safeB
            
            // Clamp Gains (Safety)
            let clampedR = max(0.5, min(4.0, rGain))
            let clampedB = max(0.5, min(4.0, bGain))
            
            debugLog("   -> [AutoWB] Calculated Gains: R=\(String(format: "%.2f", clampedR)) G=1.0 B=\(String(format: "%.2f", clampedB))")
            
            // Convert to Neutral (1.0 / Gain) because applyWhiteBalance divides by Neutral
            effectiveNeutral = [CGFloat(1.0 / clampedR), CGFloat(1.0 / gGain), CGFloat(1.0 / clampedB)]
        }
        
        // 2. White Balance: Multiply by Effective Neutral
        let wbCorrected = applyWhiteBalance(normalized, neutral: effectiveNeutral)
        logPixelValue(wbCorrected, label: "2. WB Corrected")
        
        // --- SCIENTIFIC EXPOSURE (Middle Gray Mapping) ---
        // Calculate Luminance of the AVERAGE color (Rec.709 approx)
        let avgLuminance = 0.2126 * rAvg + 0.7152 * gAvg + 0.0722 * bAvg
        let safeLuma = max(avgLuminance, 0.0001)
        
        // Target: Map Average Luminance to 0.18 (Standard Middle Gray)
        // We use 0.18 because we are metering the SUBJECT (Center), not the whole room.
        let targetLuma: Float = 0.18
        let exposureGain = targetLuma / safeLuma
        
        // Convert Gain to EV: EV = log2(Gain)
        let autoEV = log2(exposureGain)
        
        // Clamp EV to reasonable limits (-4 to +6)
        let clampedEV = max(-4.0, min(6.0, autoEV))
        
        debugLog("🧪 [Scientific] Auto-Exposure (Center): AvgLuma=\(String(format: "%.4f", avgLuminance)) -> Gain=\(String(format: "%.2f", exposureGain)) -> EV=\(String(format: "%.2f", clampedEV))")
        
        // 3. Apply Exposure
        let exposed = wbCorrected.applyingFilter("CIColorControls", parameters: [
            kCIInputBrightnessKey: 0,
            kCIInputContrastKey: 1,
            kCIInputSaturationKey: 1
        ]).applyingFilter("CIExposureAdjust", parameters: ["inputEV": NSNumber(value: clampedEV)])
        
        logPixelValue(exposed, label: "3. Exposed (Auto)")
        
        // 4. Color Space Transform: Camera -> XYZ -> AWG
        // This converts the unique camera colors to the standard Apple Wide Gamut.
        var forwardMatrix = metadata.forwardMatrix
        if forwardMatrix.isEmpty || forwardMatrix.count != 9 {
            if !metadata.colorMatrix.isEmpty && metadata.colorMatrix.count == 9 {
                debugLog("⚠️ [Scientific] ForwardMatrix missing. Computing Inverse of ColorMatrix.")
                forwardMatrix = invert3x3(metadata.colorMatrix)
            }
        }
        
        let awgLinear = colorSpaceTransform(exposed, forwardMatrix: forwardMatrix)
        logPixelValue(awgLinear, label: "4. CST (Linear AWG)")

        // 5. Apple Log Encoding
        // Now we have Linear AWG data, we apply the Log curve.
        // Note: The kernel expects Linear AWG input.
        let logEncoded = applyAppleLogTransfer(to: awgLinear)
        logPixelValue(logEncoded, label: "5. Log Encoded")
        
        // 6. Tag as Apple Log / Rec2020 for the LUT
        // The LUT expects "Apple Log" (which uses BT.2020 primaries).
        // We tag it so Core Image knows what it is (though applyLUT strips it anyway).
        return tagColorSpace(logEncoded, colorSpace: workingColorSpace)
    }
    
    private func normalize(_ input: CIImage, black: CGFloat, white: CGFloat) -> CIImage {
        // If WhiteLevel is > 1.0 (e.g. 65535), we assume the input is ALREADY normalized to 0-1 by Core Image.
        // In this case, we should NOT divide by WhiteLevel.
        // We only subtract BlackLevel if it's significant relative to 1.0?
        // Actually, if BlackLevel is 0, we do nothing.
        // If BlackLevel is e.g. 528 (out of 65535), we need to subtract 528/65535.
        
        var effectiveBlack = black
        var effectiveWhite = white
        
        if white > 1.0 {
            // Input is likely 0-1, but metadata is 0-65535.
            // We need to scale the metadata down to 0-1 to match the image.
            effectiveBlack = black / white
            effectiveWhite = 1.0
            debugLog("   -> [Normalize] Scaled Metadata to 0-1 range. Black: \(effectiveBlack)")
        }
        
        // Formula: Output = (Input - Black) / (White - Black)
        let range = effectiveWhite - effectiveBlack
        let scale = 1.0 / range
        let bias = -effectiveBlack * scale
        
        // Apply via Color Matrix (Diagonal Scale + Bias)
        let vectorScale = CIVector(x: CGFloat(scale), y: CGFloat(scale), z: CGFloat(scale), w: 1.0)
        let vectorBias = CIVector(x: CGFloat(bias), y: CGFloat(bias), z: CGFloat(bias), w: 0.0)
        
        return input.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: vectorScale.x, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: vectorScale.y, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: vectorScale.z, w: 0),
            "inputBiasVector": vectorBias
        ])
    }
    
    private func applyWhiteBalance(_ input: CIImage, neutral: [CGFloat]) -> CIImage {
        // DNG AsShotNeutral specifies the values that should be white.
        // So we divide by them to get white.
        // R_out = R_in / Neutral_R
        // G_out = G_in / Neutral_G
        // B_out = B_in / Neutral_B
        
        guard neutral.count == 3 else {
            debugLog("⚠️ [Scientific] Invalid AsShotNeutral count: \(neutral.count). Skipping WB.")
            return input
        }
        
        // Avoid divide by zero
        let rScale = neutral[0] > 0 ? 1.0 / neutral[0] : 1.0
        let gScale = neutral[1] > 0 ? 1.0 / neutral[1] : 1.0
        let bScale = neutral[2] > 0 ? 1.0 / neutral[2] : 1.0
        
        debugLog("   -> [WB] Applying Gains: R=\(String(format: "%.2f", rScale)) G=\(String(format: "%.2f", gScale)) B=\(String(format: "%.2f", bScale))")
        
        let vectorScale = CIVector(x: rScale, y: gScale, z: bScale, w: 1.0)
        
        return input.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: vectorScale.x, y: 0, z: 0, w: 0),
            "inputGVector": CIVector(x: 0, y: vectorScale.y, z: 0, w: 0),
            "inputBVector": CIVector(x: 0, y: 0, z: vectorScale.z, w: 0),
            "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 0)
        ])
    }
    
    private func invert3x3(_ matrix: [CGFloat]) -> [CGFloat] {
        // Convert [CGFloat] -> simd_float3x3
        let col1 = SIMD3<Float>(Float(matrix[0]), Float(matrix[1]), Float(matrix[2]))
        let col2 = SIMD3<Float>(Float(matrix[3]), Float(matrix[4]), Float(matrix[5]))
        let col3 = SIMD3<Float>(Float(matrix[6]), Float(matrix[7]), Float(matrix[8]))
        let mat = simd_float3x3(columns: (col1, col2, col3))
        
        let inv = mat.inverse
        
        // Convert back to [CGFloat] (Column-Major)
        return [
            CGFloat(inv.columns.0.x), CGFloat(inv.columns.0.y), CGFloat(inv.columns.0.z),
            CGFloat(inv.columns.1.x), CGFloat(inv.columns.1.y), CGFloat(inv.columns.1.z),
            CGFloat(inv.columns.2.x), CGFloat(inv.columns.2.y), CGFloat(inv.columns.2.z)
        ]
    }
    
    private func multiply3x3(_ a: [CGFloat], _ b: [CGFloat]) -> [CGFloat] {
        // Multiply two 3x3 matrices (Column-Major)
        // A * B
        let matA = simd_float3x3(columns: (
            SIMD3<Float>(Float(a[0]), Float(a[1]), Float(a[2])),
            SIMD3<Float>(Float(a[3]), Float(a[4]), Float(a[5])),
            SIMD3<Float>(Float(a[6]), Float(a[7]), Float(a[8]))
        ))
        let matB = simd_float3x3(columns: (
            SIMD3<Float>(Float(b[0]), Float(b[1]), Float(b[2])),
            SIMD3<Float>(Float(b[3]), Float(b[4]), Float(b[5])),
            SIMD3<Float>(Float(b[6]), Float(b[7]), Float(b[8]))
        ))
        
        let result = matA * matB
        
        return [
            CGFloat(result.columns.0.x), CGFloat(result.columns.0.y), CGFloat(result.columns.0.z),
            CGFloat(result.columns.1.x), CGFloat(result.columns.1.y), CGFloat(result.columns.1.z),
            CGFloat(result.columns.2.x), CGFloat(result.columns.2.y), CGFloat(result.columns.2.z)
        ]
    }
    
    private func colorSpaceTransform(_ input: CIImage, forwardMatrix: [CGFloat]) -> CIImage {
        guard forwardMatrix.count == 9 else {
            debugLog("⚠️ [Scientific] Invalid ForwardMatrix count: \(forwardMatrix.count). Skipping CST.")
            return input
        }
        
        // 1. Camera -> XYZ (D65) Matrix
        // We assume 'forwardMatrix' is the Inverse of ColorMatrix2 (Daylight/D65).
        // So it maps Camera RGB -> XYZ (D65).
        let camToXYZ_D65 = forwardMatrix
        
        // 2. XYZ (D65) -> Apple Wide Gamut
        // Matrix from User / Apple Log 2 White Paper.
        // Column-Major:
        let xyzToAWG: [CGFloat] = [
            1.3436, -0.3133, -0.0303, // Col 1
            -0.4867, 1.4252, 0.0615,  // Col 2
            -0.0786, 0.1736, 1.1128   // Col 3
        ]
        
        // Combine: Final = XYZ_to_AWG * Cam_to_XYZ
        let finalMatrix = multiply3x3(xyzToAWG, camToXYZ_D65)
        
        debugLog("   -> [CST] Calculated Final Matrix (Cam -> AWG):")
        debugLog("      [\(finalMatrix[0]), \(finalMatrix[3]), \(finalMatrix[6])]")
        debugLog("      [\(finalMatrix[1]), \(finalMatrix[4]), \(finalMatrix[7])]")
        debugLog("      [\(finalMatrix[2]), \(finalMatrix[5]), \(finalMatrix[8])]")
        
        // Apply via CIColorMatrix
        return input.applyingFilter("CIColorMatrix", parameters: [
            "inputRVector": CIVector(x: finalMatrix[0], y: finalMatrix[1], z: finalMatrix[2], w: 0),
            "inputGVector": CIVector(x: finalMatrix[3], y: finalMatrix[4], z: finalMatrix[5], w: 0),
            "inputBVector": CIVector(x: finalMatrix[6], y: finalMatrix[7], z: finalMatrix[8], w: 0),
            "inputBiasVector": CIVector(x: 0, y: 0, z: 0, w: 0)
        ])
    }
}

// Helper for vector access
extension CIVector {
    var x: CGFloat { value(at: 0) }
    var y: CGFloat { value(at: 1) }
    var z: CGFloat { value(at: 2) }
}

private extension CIImage {
    func applyingColorMatrix(_ matrix: simd_float3x3) -> CIImage? {
        guard let filter = CIFilter(name: "CIColorMatrix") else { return nil }
        filter.setValue(self, forKey: kCIInputImageKey)
        filter.setValue(matrix.ciVectorForRow(0), forKey: "inputRVector")
        filter.setValue(matrix.ciVectorForRow(1), forKey: "inputGVector")
        filter.setValue(matrix.ciVectorForRow(2), forKey: "inputBVector")
        filter.setValue(CIVector(x: 0, y: 0, z: 0, w: 1), forKey: "inputAVector")
        filter.setValue(CIVector(x: 0, y: 0, z: 0, w: 0), forKey: "inputBiasVector")
        return filter.outputImage
    }
}

private extension simd_float3x3 {
    func ciVectorForRow(_ index: Int) -> CIVector {
        precondition((0..<3).contains(index), "Row index out of bounds")
        let row = SIMD3<Float>(self.columns.0[index],
                               self.columns.1[index],
                               self.columns.2[index])
        return CIVector(x: CGFloat(row.x),
                        y: CGFloat(row.y),
                        z: CGFloat(row.z),
                        w: 0)
    }
}
