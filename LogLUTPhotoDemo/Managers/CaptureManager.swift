import AVFoundation
import CoreImage
import UIKit
import ImageIO
import CoreMedia
import CoreMedia

@MainActor
final class CaptureManager: NSObject, ObservableObject {
    enum CaptureState {
        case idle
        case capturing
        case failed(Error)
    }

    @Published private(set) var captureState: CaptureState = .idle
    @Published private(set) var capturedImage: CIImage?
    @Published private(set) var authorizationStatus: AVAuthorizationStatus = .notDetermined
    @Published private(set) var currentZoomFactor: CGFloat = 1
    @Published private(set) var maxZoomFactor: CGFloat = 1
    @Published private(set) var activePhotoDimensions: CMVideoDimensions = .init(width: 0, height: 0)
    @Published private(set) var resolutionMode: PhotoResolutionMode = .standard24
    @Published private(set) var availableResolutionModes: [PhotoResolutionMode] = [.standard24]
    @Published var latestVideoFrame: CIImage?
    @Published var isAppleLogActive = false
    
    // Flag to indicate if the latest photo was processed as already-Log; kept for compatibility.
    public var lastPhotoIsScientificLog = false
    @Published var lastExposureGain: Float?
    @Published var lastWBGains: SIMD3<Float>?
    
    // Track if we have successfully configured Apple Log on the device
    // Accessed primarily on sessionQueue
    nonisolated(unsafe) private var isAppleLogConfigured = false

    let session = AVCaptureSession()
    private(set) var photoOutput = AVCapturePhotoOutput()
    private let videoOutput = AVCaptureVideoDataOutput()
    
    // Pipeline for processing captured photos
    private let pipeline = AppleLogPipeline()


    private let sessionQueue = DispatchQueue(label: "LogLUTPhotoDemo.capture.session")
    private var currentDevice: AVCaptureDevice?
    private var desiredZoomFactor: CGFloat = 1
    private var isContinuousAutoFocusPreferred = true
    private var supportedPhotoDimensions: [CMVideoDimensions] = []
    private var highResolutionDimensions: CMVideoDimensions?
    private var standardPhotoDimensions: CMVideoDimensions?
    
    // Keep reference to the delegate to prevent premature deallocation
    private var activePhotoDelegate: CaptureManagerPhotoDelegate?
    // Default ON for troubleshooting; set env LOG_LUT_DEBUG=0 to silence.
    nonisolated(unsafe) private let debugLoggingEnabled = ProcessInfo.processInfo.environment["LOG_LUT_DEBUG"] != "1"

    nonisolated(unsafe) private func debugLog(_ message: String) {
        guard debugLoggingEnabled else { return }
        print(message)
    }

    func configureSession() {
        Task {
            let granted = await requestPermissionIfNeeded()
            guard granted else {
                self.authorizationStatus = .denied
                return
            }
            sessionQueue.async {
                self.setupSession()
                self.session.startRunning()
            }
        }
    }

    func stopSession() {
        sessionQueue.async {
            if self.session.isRunning {
                self.session.stopRunning()
            }
        }
    }

    func setContinuousAutoFocusEnabled(_ enabled: Bool) {
        isContinuousAutoFocusPreferred = enabled
        configureFocusMode()
    }

    func setPhotoResolutionMode(_ mode: PhotoResolutionMode) {
        guard availableResolutionModes.contains(mode), resolutionMode != mode else { return }
        resolutionMode = mode
        updatePhotoDimensionsForCurrentMode()
    }

    func setZoomFactor(_ factor: CGFloat) {
        desiredZoomFactor = factor
        applyZoomFactor(factor)
    }

    func focus(at devicePoint: CGPoint, allowAutoFocus: Bool) {
        sessionQueue.async { [weak self] in
            guard let self, let device = self.currentDevice else { return }
            do {
                try device.lockForConfiguration()
                if device.isFocusPointOfInterestSupported {
                    device.focusPointOfInterest = devicePoint
                }
                if device.isExposurePointOfInterestSupported {
                    device.exposurePointOfInterest = devicePoint
                }

                if allowAutoFocus {
                    if device.isFocusModeSupported(.autoFocus) {
                        device.focusMode = .autoFocus
                    }
                    if device.isExposureModeSupported(.autoExpose) {
                        device.exposureMode = .autoExpose
                    }
                } else if device.isFocusModeSupported(.locked) {
                    device.focusMode = .locked
                }

                device.unlockForConfiguration()

                if self.isContinuousAutoFocusPreferred && allowAutoFocus {
                    let delay = DispatchTime.now() + 1.0
                    self.sessionQueue.asyncAfter(deadline: delay) { [weak self] in
                        self?.configureFocusModeLocked()
                    }
                }
            } catch {
                DispatchQueue.main.async {
                    self.captureState = .failed(error)
                }
            }
        }
    }

    func capturePhoto() {
        guard authorizationStatus == .authorized else { return }
        captureState = .capturing
        
        let settings: AVCapturePhotoSettings
        if let rawFormat = photoOutput.availableRawPhotoPixelFormatTypes.first {
            settings = AVCapturePhotoSettings(rawPixelFormatType: rawFormat)
            debugLog("📸 [CaptureManager] Capturing RAW photo (format: \(rawFormat))")
        } else {
            settings = AVCapturePhotoSettings()
            debugLog("📸 [CaptureManager] Capturing standard processed photo (RAW not available)")
        }
        
        settings.isHighResolutionPhotoEnabled = true
        settings.photoQualityPrioritization = .quality
        if #available(iOS 17.0, *), isMaxPhotoDimensionSupported(activePhotoDimensions) {
            settings.maxPhotoDimensions = activePhotoDimensions
        }
        if photoOutput.supportedFlashModes.contains(.auto) {
            settings.flashMode = .auto
        }
        
        // Use a custom delegate to handle the photo capture completion
        let delegate = CaptureManagerPhotoDelegate(assumeAppleLog: false) { [weak self] image, wbGains in
            guard let self = self else { return }
            
            // Release the delegate reference
            self.activePhotoDelegate = nil
            
            if let wbGains {
                Task { @MainActor in
                    self.lastWBGains = wbGains
                }
            }
            
            DispatchQueue.main.async {
                self.capturedImage = image
                self.captureState = .idle
                if self.debugLoggingEnabled {
                    print("📸 [CaptureManager] Photo stored")
                }
            }
        }
        
        // Retain the delegate
        self.activePhotoDelegate = delegate
        
        photoOutput.capturePhoto(with: settings, delegate: delegate)
    }

    private func setupSession() {
        isAppleLogConfigured = false
        Task { @MainActor in self.isAppleLogActive = false }
        session.beginConfiguration()
        session.sessionPreset = .inputPriority

        guard let camera = AVCaptureDevice.default(.builtInWideAngleCamera,
                                                   for: .video,
                                                   position: .back),
              let input = try? AVCaptureDeviceInput(device: camera),
              session.canAddInput(input),
              session.canAddOutput(photoOutput) else {
            DispatchQueue.main.async {
                self.captureState = .failed(NSError(domain: "CaptureManager",
                                                    code: -1,
                                                    userInfo: [NSLocalizedDescriptionKey: "Unable to configure camera"]))
            }
            session.commitConfiguration()
            return
        }

        currentDevice = camera
        
        // User requested to prioritize RAW photo capture over Apple Log video.
        // Apple Log video formats often disable RAW capture on iPhone.
        // So we skip Apple Log configuration to ensure RAW is available.
        let appliedAppleLogVideo = false // applyAppleLogVideoFormatIfAvailable(camera)
        
        if !appliedAppleLogVideo {
            configureHighestResolutionFormat(for: camera, allowAppleLogColorSpace: false)
        } else {
            configurePhotoDimensions(using: camera.activeFormat)
        }
        session.addInput(input)
        session.addOutput(photoOutput)
        
        photoOutput.isHighResolutionCaptureEnabled = true
        if photoOutput.isAppleProRAWSupported {
            photoOutput.isAppleProRAWEnabled = true
            debugLog("✅ [CaptureManager] ProRAW enabled")
        } else {
            debugLog("⚠️ [CaptureManager] ProRAW NOT supported")
        }
        
        // Add video output for frame capture
        if session.canAddOutput(videoOutput) {
            session.addOutput(videoOutput)
            videoOutput.setSampleBufferDelegate(self, queue: sessionQueue)
            videoOutput.alwaysDiscardsLateVideoFrames = true
            
            // Configure for Apple Log color space if available
            let availableFormats = videoOutput.availableVideoPixelFormatTypes
            let desiredFormat: OSType
            
            if #available(iOS 17.0, *), availableFormats.contains(kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange) {
                desiredFormat = kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
            } else if availableFormats.contains(kCVPixelFormatType_420YpCbCr8BiPlanarFullRange) {
                desiredFormat = kCVPixelFormatType_420YpCbCr8BiPlanarFullRange
            } else if let firstFormat = availableFormats.first {
                desiredFormat = firstFormat
            } else {
                desiredFormat = kCVPixelFormatType_32BGRA
            }
            
            videoOutput.videoSettings = [
                kCVPixelBufferPixelFormatTypeKey as String: desiredFormat
            ]
            
            if let connection = videoOutput.connection(with: .video) {
                if connection.isVideoOrientationSupported {
                    connection.videoOrientation = .portrait
                }
                if connection.isVideoStabilizationSupported {
                    connection.preferredVideoStabilizationMode = .cinematic
                }
                if connection.responds(to: #selector(getter: AVCaptureConnection.videoRotationAngle)),
                   connection.isVideoRotationAngleSupported(90) {
                    connection.videoRotationAngle = 90
                }
            }
        }
        
        photoOutput.isHighResolutionCaptureEnabled = true
        photoOutput.maxPhotoQualityPrioritization = .quality
        if #available(iOS 17.0, *), isMaxPhotoDimensionSupported(activePhotoDimensions) {
            photoOutput.maxPhotoDimensions = activePhotoDimensions
        }
        session.commitConfiguration()
        applyZoomFactorLocked(desiredZoomFactor)
        configureFocusModeLocked()
    }

    private func requestPermissionIfNeeded() async -> Bool {
        let current = AVCaptureDevice.authorizationStatus(for: .video)
        authorizationStatus = current

        switch current {
        case .notDetermined:
            let granted = await AVCaptureDevice.requestAccess(for: .video)
            authorizationStatus = granted ? .authorized : .denied
            return granted
        case .authorized:
            return true
        default:
            return false
        }
    }
}

// Custom delegate to handle photo capture completion
private class CaptureManagerPhotoDelegate: NSObject, AVCapturePhotoCaptureDelegate {
    private let completion: (CIImage?, SIMD3<Float>?) -> Void
    private let assumeAppleLog: Bool
    private let debugLoggingEnabled = ProcessInfo.processInfo.environment["LOG_LUT_DEBUG"] != "1"
    private let pipeline = AppleLogPipeline() // Assuming pipeline is available or passed in

    init(assumeAppleLog: Bool, completion: @escaping (CIImage?, SIMD3<Float>?) -> Void) {
        self.assumeAppleLog = assumeAppleLog
        self.completion = completion
    }

    nonisolated private func debugLog(_ message: String) {
        guard debugLoggingEnabled else { return }
        print(message)
    }

    func photoOutput(_ output: AVCapturePhotoOutput,
                     didFinishProcessingPhoto photo: AVCapturePhoto,
                     error: Error?) {
        guard error == nil else {
            completion(nil, nil)
            return
        }

        // Extract White Balance Gains from DNG Metadata
        let wbGains = photo.extractWhiteBalanceGains()
        debugLog("🌡️ [Capture] Extracted WB Gains: R=\(String(format: "%.3f", wbGains.x)) G=\(String(format: "%.3f", wbGains.y)) B=\(String(format: "%.3f", wbGains.z))")

        // 1. Get the ISP's mathematical "Correct Exposure"
        let exposureInfo = photo.extractExposureInfo()

        let orientationKey = kCGImagePropertyOrientation as String
        var exifOrientation: CGImagePropertyOrientation? = {
            if let value = photo.metadata[orientationKey] as? UInt32 {
                return CGImagePropertyOrientation(rawValue: value)
            }
            if let value = photo.metadata[orientationKey] as? Int {
                return CGImagePropertyOrientation(rawValue: UInt32(value))
            }
            return nil
        }()
        if exifOrientation == nil, let alt = photo.metadata["Orientation"] as? NSNumber {
            exifOrientation = CGImagePropertyOrientation(rawValue: alt.uint32Value)
        }

        // Prefer raw pixel buffer so we keep Apple Log / HDR metadata intact
        var ciImage: CIImage?
        
        if photo.isRawPhoto {
            debugLog("📸 [CaptureManager] Processing RAW photo...")
            if let data = photo.fileDataRepresentation() {
                // Decode the RAW image (Linear P3)
                guard let rawCIImage = decodeProRAW(data) else {
                    print("❌ [CaptureManager] Failed to decode CIImage from RAW data via CIRAWFilter")
                    completion(nil, nil)
                    return
                }
                
                print("📸 [CaptureManager] Created CIImage:")
                print("   - ColorSpace: \(rawCIImage.colorSpace?.name as String? ?? "nil")")
                print("   - AppleLogEncoded: \(rawCIImage.appleLogEncoded)")

                // Capture orientation from the decoded image if metadata was missing.
                if exifOrientation == nil,
                   let orientationNum = rawCIImage.properties[orientationKey] as? NSNumber {
                    exifOrientation = CGImagePropertyOrientation(rawValue: orientationNum.uint32Value)
                }

                // Hand off to the pipeline; this image is linear P3 from CIRAWFilter (tone map off).
                // The pipeline will handle Auto-Exposure and Log encoding.
                ciImage = rawCIImage
                // self.lastPhotoIsScientificLog = false // This property is on CaptureManager, not PhotoCaptureDelegate
            }
        } else if let pixelBuffer = photo.pixelBuffer {
            ciImage = CIImage.appleLogImage(from: pixelBuffer,
                                            context: "CaptureManager.photoOutput",
                                            assumeAppleLog: false)
            // self.lastPhotoIsScientificLog = false // This property is on CaptureManager, not PhotoCaptureDelegate
        }

        // Fallback to encoded data (HEIC/JPEG) if not already created
        if ciImage == nil, let data = photo.fileDataRepresentation() {
            ciImage = CIImage(data: data)
            // If metadata says Apple Log, propagate the flag so the pipeline treats it as Log input
        }

        let transferString = photo.metadata[kCVImageBufferTransferFunctionKey as String] as? String
        let primariesString = photo.metadata[kCVImageBufferColorPrimariesKey as String] as? String

        let isAppleLog = transferString?.localizedCaseInsensitiveContains("applelog") ?? false

        guard var ciImage else {
            completion(nil, nil)
            return
        }

        // Fallback: check CIImage properties for orientation if metadata was missing.
        if exifOrientation == nil, let orientationNum = ciImage.properties[orientationKey] as? NSNumber {
            exifOrientation = CGImagePropertyOrientation(rawValue: orientationNum.uint32Value)
        }

        let finalOrientation: CGImagePropertyOrientation = exifOrientation ?? .up
        
        // Smart Rotation: Check if image is ALREADY rotated by the decoder.
        let isImagePortrait = ciImage.extent.width < ciImage.extent.height
        let isOrientationPortrait = (finalOrientation == .left || finalOrientation == .right ||
                                     finalOrientation == .leftMirrored || finalOrientation == .rightMirrored)
        
        if isImagePortrait == isOrientationPortrait {
            if debugLoggingEnabled {
                print("📐 [CaptureManager] Image dimensions match orientation (\(isImagePortrait ? "Portrait" : "Landscape")). Skipping rotation.")
            }
            // Already correct (or close enough). Do not double-rotate.
            // But we might need to handle Mirrored cases?
            // For now, assume if dimensions match, the decoder did its job.
        } else {
            if debugLoggingEnabled {
                print("📐 [CaptureManager] Applying EXIF orientation: \(finalOrientation.rawValue)")
            }
            ciImage = ciImage.oriented(forExifOrientation: Int32(finalOrientation.rawValue))
        }

        // Tag with appropriate working color space (prefer linear BT.2020 for Raw)
        if let transferString {
            if transferString == (kCVImageBufferTransferFunction_ITU_R_2100_HLG as String),
               let hlg = CGColorSpace(name: CGColorSpace.itur_2100_HLG) {
                ciImage = ciImage.settingProperties([CIImageOption.colorSpace: hlg])
            } else if transferString == (kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String),
                      let pq = CGColorSpace(name: CGColorSpace.itur_2100_PQ) {
                ciImage = ciImage.settingProperties([CIImageOption.colorSpace: pq])
            }
        } else if let primariesString,
                  primariesString == (kCVImageBufferColorPrimaries_ITU_R_2020 as String),
                  let bt2020 = CGColorSpace(name: CGColorSpace.itur_2020) {
            ciImage = ciImage.settingProperties([CIImageOption.colorSpace: bt2020])
        } else if let linear2020 = CGColorSpace(name: CGColorSpace.extendedLinearITUR_2020) {
            ciImage = ciImage.settingProperties([CIImageOption.colorSpace: linear2020])
        } else if let hlg = CGColorSpace(name: CGColorSpace.itur_2100_HLG) {
            ciImage = ciImage.settingProperties([CIImageOption.colorSpace: hlg])
        }

        ciImage = ciImage.settingAppleLogEncoded(isAppleLog)

        if debugLoggingEnabled {
            if let exif = photo.metadata["{Exif}"] as? [String: Any],
               let colorSpace = exif[kCGImagePropertyExifColorSpace as String] {
                print("   - Exif ColorSpace: \(colorSpace)")
            }

            print("📸 [CaptureManager] Created CIImage:")
            print("   - ColorSpace: \(ciImage.colorSpace?.name as String? ?? "nil")")
            print("   - AppleLogEncoded: \(ciImage.appleLogEncoded)")
        }

        // Pass the image and WB gains to the completion handler
        completion(ciImage, wbGains)
    }

    /// Decode ProRAW (DNG) data to a linear Display P3 CIImage with tone-mapping disabled.
    fileprivate func decodeProRAW(_ data: Data) -> CIImage? {
        // Prefer the typed CIRAWFilter API for stable property access.
        guard let rawFilter = CIRAWFilter(imageData: data, options: nil) else {
            debugLog("❌ [CaptureManager] CIRAWFilter(imageData:) failed")
            // Fallback: try generic CIFilter to inspect input keys for troubleshooting.
            if let generic = CIFilter(imageData: data, options: nil) {
                debugLog("⚠️ [CaptureManager] Generic CIFilter from RAW. Class: \(type(of: generic)), keys: \(generic.inputKeys)")
            }
            return nil
        }

        if debugLoggingEnabled {
            debugLog("🔧 [CIRAWFilter] class=\(type(of: rawFilter)) keys=\(rawFilter.inputKeys)")
        }

        // Disable tone mapping/boost/gamut mapping via supported keys on this implementation.
        setKeyIfSupported(rawFilter, key: "inputLocalToneMapAmount", value: 0)
        setKeyIfSupported(rawFilter, key: "inputDisableGamutMap", value: true)
        // Enable Sushi Mode (Deep Fusion / Noise Reduction)
        setKeyIfSupported(rawFilter, key: "inputRequestedSushiMode", value: true)
        
        // Revert: Do NOT force ignore orientation. Let decoder handle it if it wants.
        // setKeyIfSupported(rawFilter, key: "inputIgnoreOrientation", value: true)
        
        setKeyIfSupported(rawFilter, key: "inputEnableEDRMode", value: true)

        guard let output = rawFilter.outputImage else { return nil }

        // Log the raw values coming out of the decoder
        self.pipeline.logPixelValue(output, label: "Raw Input (Decoder Output)")

        // Force linear P3 for predictable P3 -> AWG matrix in the pipeline.
        if let p3 = CGColorSpace(name: CGColorSpace.linearDisplayP3) {
            // Tag as linear P3; avoid additional color matching here to keep RAW output intact.
            return output.settingProperties([CIImageOption.colorSpace: p3])
        }
        return output
    }

    private func setKeyIfSupported(_ filter: CIFilter, key: String, value: Any) {
        if filter.inputKeys.contains(key) {
            filter.setValue(value, forKey: key)
        } else if debugLoggingEnabled {
            debugLog("⚠️ [CIRAWFilter] Missing key \(key)")
        }
    }
}

extension CaptureManager {
    private func applyZoomFactor(_ factor: CGFloat) {
        sessionQueue.async { [weak self] in
            self?.applyZoomFactorLocked(factor)
        }
    }

    private func applyZoomFactorLocked(_ factor: CGFloat) {
        guard let device = currentDevice else { return }
        let minZoom = max(device.minAvailableVideoZoomFactor, 1)
        let maxZoom = device.maxAvailableVideoZoomFactor
        let clamped = min(max(factor, minZoom), maxZoom)

        do {
            try device.lockForConfiguration()
            device.videoZoomFactor = clamped
            device.isSubjectAreaChangeMonitoringEnabled = true
            device.unlockForConfiguration()
            DispatchQueue.main.async {
                self.currentZoomFactor = clamped
                self.maxZoomFactor = maxZoom
            }
        } catch {
            DispatchQueue.main.async {
                self.captureState = .failed(error)
            }
        }
    }

    private func configureFocusMode() {
        sessionQueue.async { [weak self] in
            self?.configureFocusModeLocked()
        }
    }

    private func configureFocusModeLocked() {
        guard let device = currentDevice else { return }
        do {
            try device.lockForConfiguration()
            if isContinuousAutoFocusPreferred,
               device.isFocusModeSupported(.continuousAutoFocus) {
                device.focusMode = .continuousAutoFocus
            } else if device.isFocusModeSupported(.locked) {
                device.focusMode = .locked
            }

            if device.isExposureModeSupported(.continuousAutoExposure) {
                device.exposureMode = .continuousAutoExposure
            }
            device.unlockForConfiguration()
        } catch {
            DispatchQueue.main.async {
                self.captureState = .failed(error)
            }
        }
    }

    private func configureHighestResolutionFormat(for device: AVCaptureDevice,
                                                  allowAppleLogColorSpace: Bool = true) {
        if debugLoggingEnabled {
            print("🔍 [CaptureManager] Configuring camera formats...")
            print("🔍 [CaptureManager] Total formats available: \(device.formats.count)")
        }

        // Don't filter by Apple Log for photo formats - we want highest resolution
        // Apple Log color space will be set separately on the device
        let formatCandidates = device.formats

        if #available(iOS 17.0, *) {
            let appleLogFormats = device.formats.filter {
                $0.supportedColorSpaces.contains(.appleLog)
            }
            if debugLoggingEnabled {
                print("🎬 [CaptureManager] Found \(appleLogFormats.count) Apple Log capable formats (will enable separately)")
            }
        }

        // For iOS 17+, use supportedMaxPhotoDimensions; for older iOS, use highResolutionStillImageDimensions
        let bestFormat: AVCaptureDevice.Format?

        if #available(iOS 17.0, *) {
            // Find format with the highest supported max photo dimension
            bestFormat = formatCandidates.max(by: { lhs, rhs in
                let lhsMax = lhs.supportedMaxPhotoDimensions.max(by: { pixelCount($0) < pixelCount($1) })
                let rhsMax = rhs.supportedMaxPhotoDimensions.max(by: { pixelCount($0) < pixelCount($1) })

                let lhsPixels = lhsMax.map { pixelCount($0) } ?? 0
                let rhsPixels = rhsMax.map { pixelCount($0) } ?? 0

                return lhsPixels < rhsPixels
            })

            if debugLoggingEnabled,
               let format = bestFormat,
               let maxDims = format.supportedMaxPhotoDimensions.max(by: { pixelCount($0) < pixelCount($1) }) {
                print("✅ [CaptureManager] Best format (iOS 17+): \(maxDims.width)x\(maxDims.height) (\(String(format: "%.1f", megapixels(for: maxDims)))MP)")
            }
        } else {
            // Legacy: use highResolutionStillImageDimensions for older iOS
            let eligibleFormats = formatCandidates.filter { format in
                let dimensions = format.highResolutionStillImageDimensions
                let pixelCount = Double(dimensions.width * dimensions.height)
                return pixelCount >= 12_000_000
            }

            bestFormat = eligibleFormats.max(by: { lhs, rhs in
                let lhsDims = lhs.highResolutionStillImageDimensions
                let rhsDims = rhs.highResolutionStillImageDimensions
                let lhsPixels = pixelCount(lhsDims)
                let rhsPixels = pixelCount(rhsDims)
                return lhsPixels < rhsPixels
            })

            if debugLoggingEnabled, let format = bestFormat {
                let dims = format.highResolutionStillImageDimensions
                print("✅ [CaptureManager] Best format (legacy): \(dims.width)x\(dims.height) (\(String(format: "%.1f", megapixels(for: dims)))MP)")
            }
        }

        guard let selectedFormat = bestFormat else {
            if debugLoggingEnabled {
                print("⚠️ [CaptureManager] No eligible format found! Using active format.")
            }
            if #available(iOS 17.0, *) {
                supportedPhotoDimensions = device.activeFormat.supportedMaxPhotoDimensions.sorted(by: { pixelCount($0) < pixelCount($1) })
            } else {
                supportedPhotoDimensions = [device.activeFormat.highResolutionStillImageDimensions]
            }
            highResolutionDimensions = supportedPhotoDimensions.last
            standardPhotoDimensions = supportedPhotoDimensions.first
            updateResolutionAvailability()
            publishActivePhotoDimensions(standardPhotoDimensions ?? .init(width: 0, height: 0))
            return
        }

        configurePhotoDimensions(using: selectedFormat)

        // Apply the best format to the device
        do {
            try device.lockForConfiguration()
            if device.activeFormat != selectedFormat {
                device.activeFormat = selectedFormat
            }
            // Enable Apple Log color space only if supported by the selected format
            if allowAppleLogColorSpace, #available(iOS 17.0, *) {
                if selectedFormat.supportedColorSpaces.contains(.appleLog) {
                    do {
                        device.activeColorSpace = .appleLog
                        debugLog("🎬 [CaptureManager] Active color space set to Apple Log")
                    } catch {
                        debugLog("⚠️ [CaptureManager] Could not set Apple Log color space: \(error)")
                        // Fall back to P3_D65
                        if selectedFormat.supportedColorSpaces.contains(.P3_D65) {
                            device.activeColorSpace = .P3_D65
                            debugLog("🎬 [CaptureManager] Falling back to P3_D65 color space")
                        }
                    }
                } else if selectedFormat.supportedColorSpaces.contains(.P3_D65) {
                    device.activeColorSpace = .P3_D65
                    debugLog("🎬 [CaptureManager] Using P3_D65 color space")
                }
            } else if #available(iOS 17.0, *),
                      selectedFormat.supportedColorSpaces.contains(.P3_D65) {
                // When not using Apple Log video, prefer P3_D65 and avoid Apple Log to reduce Fig errors.
                device.activeColorSpace = .P3_D65
            }

            // Don't force video HDR settings - let the system handle it automatically
            // This avoids Fig errors from incompatible settings
            device.unlockForConfiguration()
        } catch {
            DispatchQueue.main.async {
                self.captureState = .failed(error)
            }
        }
    }

    private func publishActivePhotoDimensions(_ dimensions: CMVideoDimensions) {
        DispatchQueue.main.async {
            self.activePhotoDimensions = dimensions
        }
    }

    private func configurePhotoDimensions(using format: AVCaptureDevice.Format) {
        if #available(iOS 17.0, *) {
            let supported = format.supportedMaxPhotoDimensions
            if debugLoggingEnabled {
                print("🔍 [CaptureManager] Supported max photo dimensions for current format: \(supported.count)")
            }
            if !supported.isEmpty {
                supportedPhotoDimensions = supported.sorted(by: { pixelCount($0) < pixelCount($1) })
                if debugLoggingEnabled {
                    for dims in supportedPhotoDimensions {
                        print("   - \(dims.width)x\(dims.height) (\(String(format: "%.1f", megapixels(for: dims)))MP)")
                    }
                }
            } else {
                supportedPhotoDimensions = [format.highResolutionStillImageDimensions]
                debugLog("   - Using highResolutionStillImageDimensions: \(format.highResolutionStillImageDimensions.width)x\(format.highResolutionStillImageDimensions.height)")
            }
        } else {
            supportedPhotoDimensions = [format.highResolutionStillImageDimensions]
            debugLog("🔍 [CaptureManager] Legacy supported dimension: \(format.highResolutionStillImageDimensions.width)x\(format.highResolutionStillImageDimensions.height)")
        }

        highResolutionDimensions = supportedPhotoDimensions.last
        standardPhotoDimensions = selectStandardDimensions()

        if let high = highResolutionDimensions {
            debugLog("📸 [CaptureManager] High resolution: \(high.width)x\(high.height) (\(String(format: "%.1f", megapixels(for: high)))MP)")
        }
        if let standard = standardPhotoDimensions {
            debugLog("📸 [CaptureManager] Standard resolution: \(standard.width)x\(standard.height) (\(String(format: "%.1f", megapixels(for: standard)))MP)")
        }

        updateResolutionAvailability()
        if !availableResolutionModes.contains(resolutionMode) {
            resolutionMode = .standard24
        }
    }

    @discardableResult
    private func applyAppleLogVideoFormatIfAvailable(_ device: AVCaptureDevice) -> Bool {
        guard #available(iOS 17.0, *) else { return false }

        let appleLogFormats = device.formats.filter { format in
            return format.supportedColorSpaces.contains(.appleLog)
        }
        debugLog("🔍 [CaptureManager] Total formats: \(device.formats.count). Apple Log formats: \(appleLogFormats.count)")
        
        if appleLogFormats.isEmpty {
            return false
        }
        
        if debugLoggingEnabled {
            for (index, format) in appleLogFormats.enumerated() {
                let subType = CMFormatDescriptionGetMediaSubType(format.formatDescription)
                let dims = CMVideoFormatDescriptionGetDimensions(format.formatDescription)
                print("   [\(index)] Subtype: \(subType.toString()), Dims: \(dims.width)x\(dims.height)")
            }
        }

        // Strictly require 10-bit formats.
        // We allow 4:2:0 (x420) and 4:2:2 (x422) YUV formats.
        // We DO NOT support btp2 (ProRes Raw/422) as it causes CIImage crashes and forces ProRes recording.
        let validFormats = appleLogFormats.filter { format in
            let subType = CMFormatDescriptionGetMediaSubType(format.formatDescription)
            return subType == kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange ||
                   subType == kCVPixelFormatType_420YpCbCr10BiPlanarFullRange ||
                   subType == kCVPixelFormatType_422YpCbCr10BiPlanarVideoRange ||
                   subType == kCVPixelFormatType_422YpCbCr10BiPlanarFullRange
        }

        let candidates: [AVCaptureDevice.Format]
        if !validFormats.isEmpty {
            // Filter out high frame rate formats (> 30fps) to avoid external storage requirements (e.g. 4k60 ProRes)
            candidates = validFormats.filter { format in
                let maxFps = format.videoSupportedFrameRateRanges.first?.maxFrameRate ?? 0
                return maxFps <= 30
            }
            debugLog("🔍 [CaptureManager] Found \(validFormats.count) valid formats. After FPS cap (<=30): \(candidates.count).")
            
            if debugLoggingEnabled {
                for (i, _) in candidates.enumerated() {
                    debugLog("   Candidate [\(i)]")
                }
            }
        } else {
            print("⚠️ [CaptureManager] No valid 10-bit Apple Log formats found. Aborting Apple Log configuration to avoid crashes.")
            return false
        }
        // tenBitFormats removed

        guard let best = candidates.max(by: { lhs, rhs in
            let lDims = CMVideoFormatDescriptionGetDimensions(lhs.formatDescription)
            let rDims = CMVideoFormatDescriptionGetDimensions(rhs.formatDescription)
            let lArea = Int(lDims.width) * Int(lDims.height)
            let rArea = Int(rDims.width) * Int(rDims.height)
            if lArea == rArea {
                let lFps = lhs.videoSupportedFrameRateRanges.first?.maxFrameRate ?? 0
                let rFps = rhs.videoSupportedFrameRateRanges.first?.maxFrameRate ?? 0
                return lFps < rFps
            }
            return lArea < rArea
        }) else {
            print("⚠️ [CaptureManager] No Apple Log video format available; falling back to photo preset.")
            return false
        }

        do {
            try device.lockForConfiguration()
            device.activeFormat = best
            if let range = best.videoSupportedFrameRateRanges.sorted(by: { $0.maxFrameRate < $1.maxFrameRate }).last {
                let preferred = max(24.0, min(30.0, Double(range.maxFrameRate)))
                let duration = CMTime(value: 1, timescale: CMTimeScale(max(1, Int32(preferred))))
                device.activeVideoMinFrameDuration = duration
                device.activeVideoMaxFrameDuration = duration
            }
            
            // Explicitly set the color space
            device.activeColorSpace = .appleLog
            
            device.unlockForConfiguration()
            
            print("✅ [CaptureManager] Applied Apple Log video format: \(best)")
            print("   -> Active Color Space: \(device.activeColorSpace == .appleLog ? "Apple Log" : "Other (\(device.activeColorSpace.rawValue))")")
            
            // Store the configured format for reference
            isAppleLogConfigured = true
            Task { @MainActor in self.isAppleLogActive = true }
            return true
        } catch {
            print("⚠️ [CaptureManager] Failed to set Apple Log video format: \(error)")
            return false
        }
    }

    @available(iOS 17.0, *)
    private func isMaxPhotoDimensionSupported(_ dimensions: CMVideoDimensions) -> Bool {
        guard dimensions.width > 0,
              let supported = currentDevice?.activeFormat.supportedMaxPhotoDimensions else {
            return false
        }
        return supported.contains(where: { $0.width == dimensions.width && $0.height == dimensions.height })
    }

    private func selectStandardDimensions() -> CMVideoDimensions? {
        guard !supportedPhotoDimensions.isEmpty else { return nil }

        // Prefer 24MP if available, otherwise use 12MP, or the lowest resolution available
        let targetMP = 24.0
        let fallbackMP = 12.0

        // Find dimension closest to 24MP
        let closest24 = supportedPhotoDimensions.min(by: {
            abs(megapixels(for: $0) - targetMP) < abs(megapixels(for: $1) - targetMP)
        })

        // If we have a dimension close to 24MP (within 3MP), use it
        if let dims = closest24, abs(megapixels(for: dims) - targetMP) < 3.0 {
            return dims
        }

        // Otherwise, find dimension closest to 12MP
        let closest12 = supportedPhotoDimensions.min(by: {
            abs(megapixels(for: $0) - fallbackMP) < abs(megapixels(for: $1) - fallbackMP)
        })

        return closest12 ?? supportedPhotoDimensions.first
    }

    private func updateResolutionAvailability() {
        var modes: [PhotoResolutionMode] = [.standard24]
        if let high = highResolutionDimensions, megapixels(for: high) >= 40 {
            modes.append(.high48)
            debugLog("✅ [CaptureManager] 48MP mode is available!")
        } else {
            debugLog("⚠️ [CaptureManager] 48MP mode NOT available (high res: \(highResolutionDimensions != nil ? String(format: "%.1f", megapixels(for: highResolutionDimensions!)) : "nil")MP)")
        }
        let preferred: PhotoResolutionMode = modes.contains(.high48) ? .high48 : .standard24
        debugLog("📸 [CaptureManager] Preferred resolution mode: \(preferred.displayLabel)")
        debugLog("📸 [CaptureManager] Available modes: \(modes.map { $0.displayLabel }.joined(separator: ", "))")
        DispatchQueue.main.async {
            self.availableResolutionModes = modes
            if self.resolutionMode != preferred {
                self.resolutionMode = preferred
            }
            self.updatePhotoDimensionsForCurrentMode()
        }
    }

    private func updatePhotoDimensionsForCurrentMode() {
        let target = targetDimensions(for: resolutionMode)
        debugLog("🎯 [CaptureManager] Setting active dimensions for mode: \(resolutionMode.displayLabel)")
        if let dims = target {
            debugLog("🎯 [CaptureManager] Target dimensions: \(dims.width)x\(dims.height) (\(String(format: "%.1f", megapixels(for: dims)))MP)")
        } else {
            debugLog("⚠️ [CaptureManager] No target dimensions found!")
        }

        if #available(iOS 17.0, *), let dims = target {
            sessionQueue.async { [weak self] in
                guard let self else { return }
                if self.isMaxPhotoDimensionSupported(dims) {
                    self.photoOutput.maxPhotoDimensions = dims
                    self.debugLog("✅ [CaptureManager] Set photoOutput.maxPhotoDimensions to \(dims.width)x\(dims.height)")
                } else {
                    self.debugLog("⚠️ [CaptureManager] Dimensions \(dims.width)x\(dims.height) NOT supported by this device!")
                }
                self.publishActivePhotoDimensions(dims)
            }
        } else if let dims = target {
            publishActivePhotoDimensions(dims)
        } else {
            publishActivePhotoDimensions(.init(width: 0, height: 0))
        }
    }

    private func targetDimensions(for mode: PhotoResolutionMode) -> CMVideoDimensions? {
        switch mode {
        case .standard24:
            return standardPhotoDimensions ?? highResolutionDimensions
        case .high48:
            return highResolutionDimensions ?? standardPhotoDimensions
        }
    }

    private func pixelCount(_ dimensions: CMVideoDimensions) -> Int {
        Int(dimensions.width) * Int(dimensions.height)
    }

    private func megapixels(for dimensions: CMVideoDimensions) -> Double {
        Double(pixelCount(dimensions)) / 1_000_000
    }

    func resolutionLabel(for mode: PhotoResolutionMode) -> String {
        if let dims = targetDimensions(for: mode), dims.width > 0, dims.height > 0 {
            let value = Int(megapixels(for: dims).rounded())
            return "\(value) MP"
        }
        return mode.displayLabel
    }

}

extension CaptureManager {
    enum PhotoResolutionMode: String, CaseIterable, Hashable {
        case standard24
        case high48

        var shortLabel: String {
            switch self {
            case .standard24: return "24"
            case .high48: return "48"
            }
        }

        var displayLabel: String {
            switch self {
            case .standard24: return "24MP"
            case .high48: return "48MP"
            }
        }
    }
}

extension CaptureManager: AVCaptureVideoDataOutputSampleBufferDelegate {
    nonisolated func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        guard let pixelBuffer = CMSampleBufferGetImageBuffer(sampleBuffer) else { return }
        var ciImage = CIImage.appleLogImage(from: pixelBuffer,
                                            context: "CaptureManager.videoOutput",
                                            assumeAppleLog: isAppleLogConfigured)
        let orientation = connection.videoOrientation.cgImageOrientation(isMirrored: connection.isVideoMirrored)
        
        // If we explicitly configured Apple Log, trust it even if metadata is missing
        let isAppleLog = ciImage.appleLogEncoded || isAppleLogConfigured

        // Debug logging (throttled)
        if debugLoggingEnabled && Int.random(in: 0...60) == 0 {
            let transferFunction = CVBufferGetAttachment(pixelBuffer, kCVImageBufferTransferFunctionKey, nil)
            let colorPrimaries = CVBufferGetAttachment(pixelBuffer, kCVImageBufferColorPrimariesKey, nil)
            // print("🎥 [Capture] Frame metadata - Transfer: \(String(describing: transferFunction)), Primaries: \(String(describing: colorPrimaries))")
            print("   -> Configured: \(isAppleLogConfigured), CIImage.appleLogEncoded: \(ciImage.appleLogEncoded) -> Final: \(isAppleLog)")
        }
        
        ciImage = ciImage.oriented(forExifOrientation: Int32(orientation.rawValue))
            .settingAppleLogEncoded(isAppleLog)
        
        // Update latest frame on MainActor
        Task { @MainActor in
            self.latestVideoFrame = ciImage
        }
    }
}

extension AVCaptureVideoOrientation {
    func cgImageOrientation(isMirrored: Bool) -> CGImagePropertyOrientation {
        switch (self, isMirrored) {
        case (.portrait, false):
            return .right
        case (.portrait, true):
            return .leftMirrored
        case (.portraitUpsideDown, false):
            return .left
        case (.portraitUpsideDown, true):
            return .rightMirrored
        case (.landscapeRight, false):
            return .down
        case (.landscapeRight, true):
            return .downMirrored
        case (.landscapeLeft, false):
            return .up
        case (.landscapeLeft, true):
            return .upMirrored
        @unknown default:
            return .right
        }
    }
}

extension OSType {
    func toString() -> String {
        let subType = self
        // Handle 4-char codes
        var code = subType.bigEndian
        let bytes = withUnsafeBytes(of: &code) { Array($0) }
        if let string = String(bytes: bytes, encoding: .ascii) {
            return string
        }
        return "\(subType)"
    }
}

extension AVCapturePhoto {
    struct ExposureInfo {
        let baseline: Float
        let bias: Float
        let totalGain: Float
    }
    
    func extractExposureInfo() -> ExposureInfo? {
        // 1. Get the top-level metadata dictionary
        guard let metadata = self.metadata as? [String: Any] else {
            return nil
        }
        
        // 2. Extract Baseline Exposure
        var baseline: Float = 0.0
        if let dngDict = metadata["{DNG}"] as? [String: Any] {
            if let dngBaseline = dngDict["BaselineExposure"] as? NSNumber {
                baseline = dngBaseline.floatValue
            }
        }
        
        // 3. Extract Exposure Bias
        var bias: Float = 0.0
        if let exifDict = metadata["{Exif}"] as? [String: Any],
           let exifBias = exifDict["ExposureBiasValue"] as? NSNumber {
            bias = exifBias.floatValue
        }
        
        // 4. Calculate Total Gain
        let totalEV = baseline + bias
        let totalGain = pow(2.0, totalEV)
        
        print("💡 [ISP Opinion] Baseline: \(baseline) + Bias: \(bias) = Total EV: \(totalEV) -> Gain: \(totalGain)x")
        
        // Safety: If ISP says 0 EV (Gain 1.0), it's likely wrong/missing for a Raw.
        // Fallback to Auto-Exposure.
        if totalGain <= 1.01 {
            print("⚠️ [ISP Opinion] Gain is 1.0 (Dark). Falling back to Auto-Exposure.")
            return nil
        }
        
        return ExposureInfo(baseline: baseline, bias: bias, totalGain: totalGain)
    }
}

extension AVCapturePhoto {
    func extractWhiteBalanceGains() -> SIMD3<Float> {
        // 1. Get DNG Metadata
        guard let metadata = self.metadata as? [String: Any],
              let dng = metadata["{DNG}"] as? [String: Any],
              let neutral = dng["AsShotNeutral"] as? [NSNumber],
              neutral.count == 3 else {
            // Fallback (1,1,1) means "Don't change anything"
            return SIMD3<Float>(1.0, 1.0, 1.0)
        }
        
        // 2. Read the ISP's calculated "White Point"
        let r = neutral[0].floatValue
        let g = neutral[1].floatValue
        let b = neutral[2].floatValue
        
        // 3. Convert to GAINS
        // The DNG tag describes the "White Color".
        // To fix it, we must DIVIDE the image by this color (or multiply by inverse).
        // Standard DNG Math: Output = Input / Neutral
        
        let redGain   = 1.0 / r
        let greenGain = 1.0 / g
        let blueGain  = 1.0 / b
        
        return SIMD3<Float>(redGain, greenGain, blueGain)
    }
}
