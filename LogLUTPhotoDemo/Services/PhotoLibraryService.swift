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
        guard let cgImage = context.createCGImage(image, from: image.extent, format: .RGBAh, colorSpace: colorSpace) else {
            throw NSError(domain: "PhotoLibraryService", code: -1, userInfo: [NSLocalizedDescriptionKey: "Failed to create CGImage"])
        }
        let scale = await UIScreen.main.scale
        let uiImage = UIImage(cgImage: cgImage, scale: scale, orientation: .up)

        try await PHPhotoLibrary.shared().performChanges {
            let request = PHAssetChangeRequest.creationRequestForAsset(from: uiImage)
            request.creationDate = Date()
        }
    }
}
