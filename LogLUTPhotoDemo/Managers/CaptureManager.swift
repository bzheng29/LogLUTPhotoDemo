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

    let session = AVCaptureSession()

    private let sessionQueue = DispatchQueue(label: "LogLUTPhotoDemo.capture.session")
    private let photoOutput = AVCapturePhotoOutput()
    private var currentDevice: AVCaptureDevice?
    private var desiredZoomFactor: CGFloat = 1
    private var isContinuousAutoFocusPreferred = true
    private var supportedPhotoDimensions: [CMVideoDimensions] = []
    private var highResolutionDimensions: CMVideoDimensions?
    private var standardPhotoDimensions: CMVideoDimensions?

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
        let settings = AVCapturePhotoSettings()
        settings.isHighResolutionPhotoEnabled = true
        settings.photoQualityPrioritization = .quality
        if #available(iOS 17.0, *), isMaxPhotoDimensionSupported(activePhotoDimensions) {
            settings.maxPhotoDimensions = activePhotoDimensions
        }
        if photoOutput.supportedFlashModes.contains(.auto) {
            settings.flashMode = .auto
        }
        photoOutput.capturePhoto(with: settings, delegate: self)
    }

    private func setupSession() {
        session.beginConfiguration()
        session.sessionPreset = .photo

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

        configureHighestResolutionFormat(for: camera)
        session.addInput(input)
        currentDevice = camera
        session.addOutput(photoOutput)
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

extension CaptureManager: AVCapturePhotoCaptureDelegate {
    func photoOutput(_ output: AVCapturePhotoOutput,
                     didFinishProcessingPhoto photo: AVCapturePhoto,
                     error: Error?) {
        if let error = error {
            DispatchQueue.main.async {
                self.captureState = .failed(error)
            }
            return
        }

        guard let data = photo.fileDataRepresentation(),
              var ciImage = CIImage(data: data) else {
            DispatchQueue.main.async {
                self.captureState = .failed(NSError(domain: "CaptureManager",
                                                    code: -2,
                                                    userInfo: [NSLocalizedDescriptionKey: "Unable to decode photo"]))
            }
            return
        }

        let orientationKey = kCGImagePropertyOrientation as String
        if let orientationValue = photo.metadata[orientationKey] as? UInt32,
           let orientation = CGImagePropertyOrientation(rawValue: orientationValue) {
            ciImage = ciImage.oriented(forExifOrientation: Int32(orientation.rawValue))
        } else if let orientationValue = photo.metadata[orientationKey] as? Int,
                  let orientation = CGImagePropertyOrientation(rawValue: UInt32(orientationValue)) {
            ciImage = ciImage.oriented(forExifOrientation: Int32(orientation.rawValue))
        }

        DispatchQueue.main.async {
            self.capturedImage = ciImage
            self.captureState = .idle
        }
    }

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

    private func configureHighestResolutionFormat(for device: AVCaptureDevice) {
        let eligibleFormats = device.formats.filter { format in
            let dimensions = format.highResolutionStillImageDimensions
            return dimensions.width > 0 && dimensions.height > 0
        }

        guard let bestFormat = eligibleFormats.max(by: { lhs, rhs in
            let lhsDims = lhs.highResolutionStillImageDimensions
            let rhsDims = rhs.highResolutionStillImageDimensions
            let lhsPixels = pixelCount(lhsDims)
            let rhsPixels = pixelCount(rhsDims)
            return lhsPixels < rhsPixels
        }) else {
            supportedPhotoDimensions = [device.activeFormat.highResolutionStillImageDimensions]
            highResolutionDimensions = supportedPhotoDimensions.last
            standardPhotoDimensions = supportedPhotoDimensions.first
            updateResolutionAvailability()
            publishActivePhotoDimensions(standardPhotoDimensions ?? .init(width: 0, height: 0))
            return
        }

        if #available(iOS 17.0, *) {
            let supported = bestFormat.supportedMaxPhotoDimensions
            if !supported.isEmpty {
                supportedPhotoDimensions = supported.sorted(by: { pixelCount($0) < pixelCount($1) })
            } else {
                supportedPhotoDimensions = [bestFormat.highResolutionStillImageDimensions]
            }
        } else {
            supportedPhotoDimensions = [bestFormat.highResolutionStillImageDimensions]
        }

        highResolutionDimensions = supportedPhotoDimensions.last
        standardPhotoDimensions = selectStandardDimensions()
        updateResolutionAvailability()
        if !availableResolutionModes.contains(resolutionMode) {
            resolutionMode = .standard24
        }

        do {
            try device.lockForConfiguration()
            if device.activeFormat != bestFormat {
                device.activeFormat = bestFormat
            }
            device.unlockForConfiguration()
            updatePhotoDimensionsForCurrentMode()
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
        let targetMP = 24.0
        return supportedPhotoDimensions.min(by: { abs(megapixels(for: $0) - targetMP) < abs(megapixels(for: $1) - targetMP) })
    }

    private func updateResolutionAvailability() {
        var modes: [PhotoResolutionMode] = [.standard24]
        if let high = highResolutionDimensions, megapixels(for: high) >= 40 {
            modes.append(.high48)
        }
        DispatchQueue.main.async {
            self.availableResolutionModes = modes
        }
    }

    private func updatePhotoDimensionsForCurrentMode() {
        let target = targetDimensions(for: resolutionMode)
        if #available(iOS 17.0, *), let dims = target {
            sessionQueue.async { [weak self] in
                guard let self else { return }
                if self.isMaxPhotoDimensionSupported(dims) {
                    self.photoOutput.maxPhotoDimensions = dims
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
