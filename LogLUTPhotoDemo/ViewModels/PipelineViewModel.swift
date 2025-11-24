import SwiftUI
import PhotosUI
import CoreImage
import UIKit

@MainActor
final class PipelineViewModel: ObservableObject {
    @Published var intensity: Float = 1 {
        didSet { processIfPossible() }
    }

    @Published private(set) var previewImage: UIImage?
    @Published private(set) var beforeImage: UIImage?
    @Published private(set) var isProcessing = false
    @Published private(set) var lastError: Error?

    private let pipeline = AppleLogPipeline()
    private let photoLibraryService = PhotoLibraryService()
    private let screenScale = UIScreen.main.scale

    private var sourceImage: CIImage? {
        didSet { updateBeforeImage() }
    }
    private var activeLUT: CubeLUT?
    private var gradedImage: CIImage?

    private var isSourceLogEncoded = false
    private var inputGain: Float?

    func setSourceImage(_ image: CIImage?, isAppleLogEncoded: Bool = false, inputGain: Float? = nil) {
        if let image {
            print("🧪 [PipelineViewModel] Received Source Image:")
            print("   - ColorSpace: \(image.colorSpace?.name as String? ?? "nil")")
            print("   - AppleLogEncoded: \(image.appleLogEncoded)")
            print("   - Is Scientific Log: \(isAppleLogEncoded)")
            print("   - Input Gain: \(inputGain ?? 1.0)")
            sourceImage = image
            isSourceLogEncoded = isAppleLogEncoded
            self.inputGain = inputGain
        } else {
            sourceImage = nil
            isSourceLogEncoded = false
            self.inputGain = nil
        }
        processIfPossible()
    }

    func setActiveLUT(_ lut: CubeLUT?) {
        activeLUT = lut
        processIfPossible()
    }

    // 当素材与 LUT 准备好时，触发 GPU 管线并刷新 UI。
    func processIfPossible() {
        guard let sourceImage, let lut = activeLUT else {
            gradedImage = sourceImage
            previewImage = beforeImage
            return
        }

        // 为了保持 UI 流畅，将 GPU 处理放到后台线程执行。
        isProcessing = true
        let pipeline = self.pipeline
        let scale = screenScale
        let isLog = isSourceLogEncoded
        let gain = inputGain
        
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            guard let self else { return }
            // Apple Log 管线输出 CIImage，再转换成当前屏幕分辨率的 UIImage 供预览。
            let processed = pipeline.process(sourceImage, lut: lut, intensity: self.intensity, isAppleLogEncoded: isLog, inputGain: gain) ?? sourceImage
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
    
    func process(image: CIImage, lut: CubeLUT, isAppleLogEncoded: Bool = false, inputGain: Float? = nil) -> CIImage? {
        pipeline.process(image, lut: lut, intensity: intensity, isAppleLogEncoded: isAppleLogEncoded, inputGain: inputGain)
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
        guard let ciImage = gradedImage ?? sourceImage else { return }
        do {
            let authorized = await photoLibraryService.requestAuthorizationIfNeeded()
            guard authorized else { return }
            try await photoLibraryService.save(ciImage, context: pipeline.context)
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
