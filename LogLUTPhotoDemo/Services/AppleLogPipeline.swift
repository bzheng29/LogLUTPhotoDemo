import CoreImage
import CoreImage.CIFilterBuiltins
import MetalKit

// 负责将 Apple Log 素材转换、套 LUT、混合并输出的核心管线。
final class AppleLogPipeline {
    private let ciContext: CIContext
    private let workingColorSpace: CGColorSpace
    private let displayColorSpace: CGColorSpace
    private let rec709ColorSpace: CGColorSpace
    private let appleLogKernel: CIKernel?

    init(context: CIContext? = nil) {
        workingColorSpace = CGColorSpace(name: CGColorSpace.itur_2020)!
        displayColorSpace = CGColorSpace(name: CGColorSpace.displayP3)!
        rec709ColorSpace = CGColorSpace(name: CGColorSpace.itur_709)!
        let options: [CIContextOption: Any] = [
            .workingColorSpace: workingColorSpace,
            .outputColorSpace: displayColorSpace
        ]
        self.ciContext = context ?? CIContext(options: options)
        self.appleLogKernel = AppleLogPipeline.loadAppleLogKernel()
    }

    var context: CIContext {
        ciContext
    }

    // 处理顺序：统一到 AWG 线性 → Apple Log 编码 → LUT → 根据 LUT 输出色域再转换 → 按强度混合。
    func process(_ sourceImage: CIImage,
                 lut: CubeLUT,
                 intensity: Float) -> CIImage? {
        let awgLinear = convertToAWGLinear(sourceImage)
        let appleLog = applyAppleLogTransfer(to: awgLinear)

        guard let lutImage = applyLUT(appleLog, lut: lut) else {
            return nil
        }

        let displayOriginal = convertToDisplaySpace(awgLinear)
        let displayLUT = convertLUTOutput(lutImage, lut: lut)

        let mixed = mix(original: displayOriginal,
                        graded: displayLUT,
                        intensity: intensity)
        return mixed
    }

    func render(_ image: CIImage, to url: URL, format: CIFormat = .RGBAh) throws {
        let colorSpace = displayColorSpace
        try ciContext.writePNGRepresentation(of: image,
                                             to: url,
                                             format: format,
                                             colorSpace: colorSpace)
    }
}

// MARK: - Private helpers

private extension AppleLogPipeline {
    static func loadAppleLogKernel() -> CIKernel? {
        if let metallibURL = Bundle.main.url(forResource: "default", withExtension: "metallib"),
           let data = try? Data(contentsOf: metallibURL) {
            return try? CIKernel(functionName: "appleLogEncodeKernelDefault",
                                fromMetalLibraryData: data)
        }

        let fallbackSource = """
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
        return try? CIColorKernel(source: fallbackSource)
    }

    func convertToAWGLinear(_ image: CIImage) -> CIImage {
        let sourceSpace = image.colorSpace ?? displayColorSpace
        // 将任意输入色域转换到统一的 AWG 线性工作空间，保证后续 LUT 行为一致。
        return image.matchedToWorkingSpace(from: sourceSpace) ?? image
    }

    func applyAppleLogTransfer(to image: CIImage) -> CIImage {
        guard let kernel = appleLogKernel else { return image }
        let arguments = [image as Any]
        return kernel.apply(extent: image.extent,
                            roiCallback: { _, rect in rect },
                            arguments: arguments) ?? image
    }

    func applyLUT(_ image: CIImage, lut: CubeLUT) -> CIImage? {
        guard let filter = CIFilter(name: "CIColorCube") else { return nil }
        filter.setValue(image, forKey: kCIInputImageKey)
        filter.setValue(lut.size, forKey: "inputCubeDimension")
        filter.setValue(lut.data, forKey: "inputCubeData")
        return filter.outputImage
    }

    func convertToDisplaySpace(_ image: CIImage) -> CIImage {
        // 将工作空间图像转换到输出所需的 Display P3。
        image.matchedFromWorkingSpace(to: displayColorSpace) ?? image
    }

    func convertLUTOutput(_ image: CIImage, lut: CubeLUT) -> CIImage {
        switch lut.outputSpace {
        case .displayP3:
            // Color space is handled automatically by Core Image
            return image
        case .rec709:
            // Rec.709 LUT 需要先回到 Rec.709，再转换成 Display P3 才能匹配界面。
            let awg = image.matchedToWorkingSpace(from: rec709ColorSpace) ?? image
            return convertToDisplaySpace(awg)
        case .unspecified:
            return convertToDisplaySpace(image)
        }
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
