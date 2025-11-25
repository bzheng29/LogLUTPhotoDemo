import SwiftUI
import PhotosUI
import CoreImage
import UIKit
import Combine

@MainActor
final class PipelineViewModel: ObservableObject {
    @Published var intensity: Float = 1
    @Published var manualExposureEV: Float = 0.0
    
    private var cancellables = Set<AnyCancellable>()

    @Published private(set) var previewImage: UIImage?
    @Published private(set) var beforeImage: UIImage?
    @Published private(set) var isProcessing = false
    @Published private(set) var lastError: Error?

    private let pipeline = AppleLogPipeline()
    private let photoLibraryService = PhotoLibraryService()
    private let screenScale = UIScreen.main.scale
    
    init() {
        // Debounce slider updates to prevent pipeline overload
        $intensity
            .combineLatest($manualExposureEV)
            .debounce(for: .seconds(0.1), scheduler: RunLoop.main)
            .sink { [weak self] _, _ in
                self?.processIfPossible()
            }
            .store(in: &cancellables)
    }

    private var sourceImage: CIImage? {
        didSet { updateBeforeImage() }
    }
    private var previewSourceImage: CIImage? // Downscaled for UI performance
    private var activeLUT: CubeLUT?
    private var gradedImage: CIImage?

    private var isSourceLogEncoded = false
    private var inputGain: Float?
    private var whiteBalanceGains: SIMD3<Float>?

    func setSourceImage(_ image: CIImage?, isAppleLogEncoded: Bool = false, inputGain: Float? = nil, wbGains: SIMD3<Float>? = nil) {
        if let image {
            print("🧪 [PipelineViewModel] Received Source Image:")
            print("   - ColorSpace: \(image.colorSpace?.name as String? ?? "nil")")
            print("   - AppleLogEncoded: \(image.appleLogEncoded)")
            print("   - Is Scientific Log: \(isAppleLogEncoded)")
            print("   - Input Gain: \(inputGain ?? 1.0)")
            if let wb = wbGains {
                print("   - WB Gains: R=\(String(format: "%.3f", wb.x)) G=\(String(format: "%.3f", wb.y)) B=\(String(format: "%.3f", wb.z))")
            }
            sourceImage = image
            isSourceLogEncoded = isAppleLogEncoded
            self.inputGain = inputGain
            self.whiteBalanceGains = wbGains
            // Reset manual exposure for new image
            self.manualExposureEV = 0.0
            
            // Generate Preview Image (Downscaled)
            let targetWidth = UIScreen.main.bounds.width * UIScreen.main.scale
            if image.extent.width > targetWidth {
                let scale = targetWidth / image.extent.width
                self.previewSourceImage = image.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
                print("⚡️ [PipelineViewModel] Created Preview Proxy: \(Int(image.extent.width)) -> \(Int(self.previewSourceImage?.extent.width ?? 0)) px")
            } else {
                self.previewSourceImage = image
            }
        } else {
            sourceImage = nil
            previewSourceImage = nil
            isSourceLogEncoded = false
            self.inputGain = nil
            self.whiteBalanceGains = nil
            self.manualExposureEV = 0.0
        }
        processIfPossible()
    }

    func setActiveLUT(_ lut: CubeLUT?) {
        activeLUT = lut
        processIfPossible()
    }

    // 当素材与 LUT 准备好时，触发 GPU 管线并刷新 UI。
    func processIfPossible() {
        // Use previewSourceImage for fast UI updates
        guard let inputImage = previewSourceImage ?? sourceImage, let lut = activeLUT else {
            gradedImage = previewSourceImage ?? sourceImage
            previewImage = beforeImage
            return
        }

        // 为了保持 UI 流畅，将 GPU 处理放到后台线程执行。
        isProcessing = true
        let pipeline = self.pipeline
        let scale = screenScale
        let isLog = isSourceLogEncoded
        let gain = inputGain
        let manualEV = manualExposureEV
        let wb = whiteBalanceGains
        
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }

            // Apple Log 管线输出 CIImage，再转换成当前屏幕分辨率的 UIImage 供预览。
            let processed = pipeline.process(inputImage, lut: lut, intensity: self.intensity, isAppleLogEncoded: isLog, inputGain: gain, manualExposureEV: manualEV, wbGains: wb) ?? inputImage
            let rendered = PipelineViewModel.render(image: processed,
                                                    using: pipeline.context,
                                                    scale: scale)

            DispatchQueue.main.async {
                self.gradedImage = processed
                self.previewImage = rendered
                self.isProcessing = false
            }
        }
    }
    
    func process(image: CIImage, lut: CubeLUT, isAppleLogEncoded: Bool = false, inputGain: Float? = nil, manualExposureEV: Float = 0.0, wbGains: SIMD3<Float>? = nil) -> CIImage? {
        pipeline.process(image, lut: lut, intensity: intensity, isAppleLogEncoded: isAppleLogEncoded, inputGain: inputGain, manualExposureEV: manualExposureEV, wbGains: wbGains)
    }

    func handlePhotoPickerSelection(_ item: PhotosPickerItem?) {
        guard let item else { return }
        Task {
            do {
                if let data = try await item.loadTransferable(type: Data.self),
                   let uiImage = UIImage(data: data),
                   let ciImage = CIImage(image: uiImage) {
                    setSourceImage(ciImage)
                }
            } catch {
                lastError = error
            }
        }
    }

    func saveCurrentImageToPhotos() async {
        guard let fullSource = sourceImage else { return }
        
        // Re-process the FULL resolution image with current settings
        // We cannot use 'gradedImage' because it is the low-res preview.
        let lut = activeLUT
        let intensity = self.intensity
        let isLog = isSourceLogEncoded
        let gain = inputGain
        let manualEV = manualExposureEV
        let wb = whiteBalanceGains
        
        let finalImage: CIImage
        if let lut {
            finalImage = pipeline.process(fullSource, lut: lut, intensity: intensity, isAppleLogEncoded: isLog, inputGain: gain, manualExposureEV: manualEV, wbGains: wb) ?? fullSource
        } else {
            finalImage = fullSource
        }
        
        do {
            let authorized = await photoLibraryService.requestAuthorizationIfNeeded()
            guard authorized else { return }
            try await photoLibraryService.save(finalImage, context: pipeline.context)
        } catch {
            lastError = error
        }
    }

    private func updateBeforeImage() {
        guard let sourceImage else {
            beforeImage = nil
            gradedImage = nil
            return
        }
        // 转成 UIImage 以便 UI 可以直接展示 “Before” 缩略图。
        beforeImage = PipelineViewModel.render(image: sourceImage,
                                               using: pipeline.context,
                                               scale: screenScale)
        gradedImage = sourceImage
    }

    private static func render(image: CIImage,
                               using context: CIContext,
                               scale: CGFloat) -> UIImage? {
        // 将 CIImage 渲染成 CGImage，再构造 UIImage，保证预览与最终导出一致的色域。
        let colorSpace = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        guard let cgImage = context.createCGImage(image,
                                                  from: image.extent,
                                                  format: .RGBAh,
                                                  colorSpace: colorSpace) else {
            return nil
        }
        return UIImage(cgImage: cgImage, scale: 1.0, orientation: .up)
    }
}
