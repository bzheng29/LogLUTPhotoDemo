import Foundation
import Photos
import UIKit
import CoreImage

final class PhotoLibraryService {
    func requestAuthorizationIfNeeded() async -> Bool {
        let status = PHPhotoLibrary.authorizationStatus(for: .readWrite)
        switch status {
        case .authorized, .limited:
            return true
        case .notDetermined:
            let result = await PHPhotoLibrary.requestAuthorization(for: .readWrite)
            return result == .authorized || result == .limited
        default:
            return false
        }
    }

    func save(_ image: CIImage, context: CIContext) async throws {
        let colorSpace = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
        guard let cgImage = context.createCGImage(image,
                                                  from: image.extent,
                                                  format: .RGBA8,
                                                  colorSpace: colorSpace) else {
            throw NSError(domain: "PhotoLibraryService", code: -1, userInfo: [NSLocalizedDescriptionKey: "Failed to create CGImage"])
        }

        // Drop the alpha channel for opaque exports to avoid HEIC/PNG warnings and extra memory usage.
        let opaqueCGImage = PhotoLibraryService.makeOpaqueImage(from: cgImage, colorSpace: colorSpace) ?? cgImage
        let scale = await UIScreen.main.scale
        let uiImage = UIImage(cgImage: opaqueCGImage, scale: scale, orientation: .up)

        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetChangeRequest.creationRequestForAsset(from: uiImage)
            request.creationDate = Date()
        }
    }

    func saveVideo(at url: URL) async throws {
        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetChangeRequest.creationRequestForAssetFromVideo(atFileURL: url)
            request?.creationDate = Date()
        }
    }
}

private extension PhotoLibraryService {
    static func makeOpaqueImage(from image: CGImage, colorSpace: CGColorSpace) -> CGImage? {
        let alphaInfo = CGImageAlphaInfo.noneSkipLast
        let bitmapInfo = alphaInfo.rawValue | CGBitmapInfo.byteOrder32Big.rawValue
        guard let context = CGContext(data: nil,
                                      width: image.width,
                                      height: image.height,
                                      bitsPerComponent: 8,
                                      bytesPerRow: 0,
                                      space: colorSpace,
                                      bitmapInfo: bitmapInfo) else {
            return nil
        }
        let rect = CGRect(x: 0, y: 0, width: image.width, height: image.height)
        context.draw(image, in: rect)
        return context.makeImage()
    }
}
