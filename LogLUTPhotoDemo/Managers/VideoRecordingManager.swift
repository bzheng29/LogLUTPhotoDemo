import AVFoundation
import CoreImage
import CoreVideo
import ImageIO
import UIKit

@MainActor
final class VideoRecordingManager: NSObject, ObservableObject {
    enum RecordingState {
        case idle
        case recording
        case paused
    }

    @Published private(set) var recordingState: RecordingState = .idle
    @Published private(set) var recordingDuration: TimeInterval = 0
    @Published private(set) var videoFrameImage: CIImage?
    @Published private(set) var photoPipelineImage: CIImage?
    @Published private(set) var processedVideoURL: URL?
    @Published private(set) var isProcessingVideo = false
    @Published private(set) var lastError: Error?

    var activeLUT: CubeLUT?
    var intensity: Float = 1
    var isAppleLogEnabled: Bool = false
    // Default ON for troubleshooting; set LOG_LUT_DEBUG=0 to silence.
    nonisolated(unsafe) private let debugLoggingEnabled = ProcessInfo.processInfo.environment["LOG_LUT_DEBUG"] != "0"
    nonisolated(unsafe) private func debugLog(_ message: String) {
        guard debugLoggingEnabled else { return }
        print(message)
    }

    private let sessionQueue = DispatchQueue(label: "LogLUTPhotoDemo.video.session")
    private var movieFileOutput: AVCaptureMovieFileOutput?
    private var currentVideoURL: URL?
    private var recordingStartTime: Date?
    private var durationTimer: Timer?
    private let previewPipeline = AppleLogPipeline()
    private let photoLibraryService = PhotoLibraryService()

    weak var captureSession: AVCaptureSession?
    weak var photoOutput: AVCapturePhotoOutput?

    func setupVideoOutput(for session: AVCaptureSession) {
        sessionQueue.async { [weak self] in
            guard let self else { return }
            
            // User requested to prioritize RAW photo capture.
            // Adding AVCaptureMovieFileOutput often disables RAW capture on iPhone.
            // So we disable video output for now.
            debugLog("🚫 [VideoRecordingManager] Video output disabled to prioritize RAW photo capture.")
            return;

            /*
            session.beginConfiguration()

            let movieOutput = AVCaptureMovieFileOutput()
            if session.canAddOutput(movieOutput) {
                session.addOutput(movieOutput)
                self.movieFileOutput = movieOutput
                if let connection = movieOutput.connection(with: .video) {
                    if connection.isVideoOrientationSupported {
                        connection.videoOrientation = .portrait
                    }
                    if connection.isVideoStabilizationSupported {
                        connection.preferredVideoStabilizationMode = .cinematic
                    }
                    
                    // Force HEVC (H.265) to support internal storage and Apple Log
                    let codecs = movieOutput.availableVideoCodecTypes
                    debugLog("🎥 [VideoRecordingManager] Available codecs: \(codecs.map { $0.rawValue })")
                    
                    if codecs.contains(.hevc) {
                        movieOutput.setOutputSettings([AVVideoCodecKey: AVVideoCodecType.hevc], for: connection)
                        debugLog("✅ [VideoRecordingManager] Forced HEVC codec")
                    } else {
                        debugLog("⚠️ [VideoRecordingManager] HEVC not available! Falling back to default (likely ProRes).")
                    }
                }
            }

            session.commitConfiguration()
            */
        }
    }

    func startRecording() {
        guard recordingState == .idle,
              let movieOutput = movieFileOutput else { return }

        sessionQueue.async { [weak self] in
            guard let self else { return }

            let fileName = "video_\(Date().timeIntervalSince1970).mov"
            let tempURL = FileManager.default.temporaryDirectory.appendingPathComponent(fileName)
            try? FileManager.default.removeItem(at: tempURL)

            movieOutput.startRecording(to: tempURL, recordingDelegate: self)

            DispatchQueue.main.async {
                self.currentVideoURL = tempURL
                self.processedVideoURL = nil
                self.recordingState = .recording
                self.recordingStartTime = Date()
                self.startDurationTimer()
            }
        }
    }

    func stopRecording() {
        guard recordingState == .recording,
              let movieOutput = movieFileOutput else { return }

        sessionQueue.async {
            movieOutput.stopRecording()
        }

        stopDurationTimer()
    }

    func capturePhotosDuringVideo() async -> (videoFrame: CIImage?, photoPipeline: CIImage?) {
        guard recordingState == .recording else {
            return (nil, nil)
        }

        let videoFrame = await MainActor.run { self.videoFrameImage }
        let photoPipeline = await captureFromPhotoPipeline()

        await MainActor.run {
            self.videoFrameImage = videoFrame
            self.photoPipelineImage = photoPipeline
        }

        return (videoFrame, photoPipeline)
    }

    private func captureFromPhotoPipeline() async -> CIImage? {
        guard let photoOutput = photoOutput else { return nil }

        return await withCheckedContinuation { continuation in
            let settings = AVCapturePhotoSettings()
            settings.isHighResolutionPhotoEnabled = true
            settings.photoQualityPrioritization = .quality

            let delegate = PhotoCaptureDelegate(assumeAppleLog: false) { image in
                continuation.resume(returning: image)
            }

            photoOutput.capturePhoto(with: settings, delegate: delegate)
        }
    }

    private func startDurationTimer() {
        DispatchQueue.main.async {
            self.durationTimer = Timer.scheduledTimer(withTimeInterval: 0.1, repeats: true) { [weak self] _ in
                guard let self, let startTime = self.recordingStartTime else { return }
                self.recordingDuration = Date().timeIntervalSince(startTime)
            }
        }
    }

    private func stopDurationTimer() {
        DispatchQueue.main.async {
            self.durationTimer?.invalidate()
            self.durationTimer = nil
        }
    }

    func cleanup() {
        stopRecording()
        recordingDuration = 0
        recordingStartTime = nil
        currentVideoURL = nil
    }

    func saveProcessedVideoToPhotos() async {
        guard let url = processedVideoURL else { return }
        do {
            let authorized = await photoLibraryService.requestAuthorizationIfNeeded()
            guard authorized else { return }
            try await photoLibraryService.saveVideo(at: url)
        } catch {
            lastError = error
        }
    }
}

// MARK: - AVCaptureFileOutputRecordingDelegate

extension VideoRecordingManager: AVCaptureFileOutputRecordingDelegate {
    nonisolated func fileOutput(
        _ output: AVCaptureFileOutput,
        didStartRecordingTo fileURL: URL,
        from connections: [AVCaptureConnection]
    ) {
        debugLog("📹 [VideoRecording] Started recording to \(fileURL)")
    }

    nonisolated func fileOutput(
        _ output: AVCaptureFileOutput,
        didFinishRecordingTo outputFileURL: URL,
        from connections: [AVCaptureConnection],
        error: Error?
    ) {
        debugLog("📹 [VideoRecording] Finished recording to \(outputFileURL)")
        Task { @MainActor in
            self.recordingState = .idle
            self.recordingDuration = 0

            if let error = error {
                print("❌ [VideoRecording] Recording error: \(error)")
                self.lastError = error
                return
            }

            guard FileManager.default.fileExists(atPath: outputFileURL.path) else {
                print("❌ [VideoRecording] File not found at \(outputFileURL.path)")
                self.lastError = VideoProcessingError.exportFailed
                return
            }

            debugLog("🔄 [VideoRecording] Starting processing for \(outputFileURL.lastPathComponent)")
            self.processCapturedVideo(at: outputFileURL)
            self.currentVideoURL = nil
        }
    }
}

// MARK: - Video processing & preview frames

private extension VideoRecordingManager {
    func processCapturedVideo(at url: URL) {
        guard let lut = activeLUT else {
            processedVideoURL = url
            return
        }

        debugLog("🎨 [VideoRecording] Processing video with LUT: \(lut.name)")
        isProcessingVideo = true
        processedVideoURL = nil
        let intensity = intensity
        let sourceURL = url
        let isAppleLog = isAppleLogEnabled

        Task.detached(priority: .userInitiated) { [weak self] in
            let exporter = AppleLogVideoExporter(inputURL: url, lut: lut, intensity: intensity, isAppleLog: isAppleLog)
            let result: Result<URL, Error>

            do {
                let output = try await exporter.export()
                self?.debugLog("✅ [VideoRecording] Export successful: \(output)")
                result = .success(output)
            } catch {
                print("❌ [VideoRecording] Export failed: \(error)")
                result = .failure(error)
            }

            await MainActor.run {
                guard let self else { return }
                self.isProcessingVideo = false
                switch result {
                case .success(let outputURL):
                    try? FileManager.default.removeItem(at: sourceURL)
                    self.debugLog("✨ [VideoRecording] Setting processedVideoURL: \(outputURL)")
                    self.processedVideoURL = outputURL
                case .failure(let error):
                    self.lastError = error
                }
            }
        }
    }

    func processPreviewFrame(_ image: CIImage) -> CIImage {
        guard let lut = activeLUT else { return image }
        return previewPipeline.process(image, lut: lut, intensity: intensity) ?? image
    }
}

// MARK: - AVCaptureVideoDataOutputSampleBufferDelegate

extension VideoRecordingManager {
    func handleVideoFrame(_ image: CIImage) {
        Task { @MainActor in
            if self.recordingState == .recording {
                self.videoFrameImage = self.processPreviewFrame(image)
            }
        }
    }
}

// MARK: - Helper Photo Delegate

private class PhotoCaptureDelegate: NSObject, AVCapturePhotoCaptureDelegate {
    private let assumeAppleLog: Bool
    private let completion: (CIImage?) -> Void

    init(assumeAppleLog: Bool, completion: @escaping (CIImage?) -> Void) {
        self.assumeAppleLog = assumeAppleLog
        self.completion = completion
    }

    func photoOutput(
        _ output: AVCapturePhotoOutput,
        didFinishProcessingPhoto photo: AVCapturePhoto,
        error: Error?
    ) {
        guard error == nil else {
            completion(nil)
            return
        }

        let orientationKey = kCGImagePropertyOrientation as String
        let exifOrientation: CGImagePropertyOrientation? = {
            if let value = photo.metadata[orientationKey] as? UInt32 {
                return CGImagePropertyOrientation(rawValue: value)
            }
            if let value = photo.metadata[orientationKey] as? Int {
                return CGImagePropertyOrientation(rawValue: UInt32(value))
            }
            return nil
        }()

        var ciImage: CIImage?

        // Prefer the raw pixel buffer so we keep Apple Log metadata intact
        if let pixelBuffer = photo.pixelBuffer {
            ciImage = CIImage.appleLogImage(from: pixelBuffer,
                                            context: "VideoRecordingManager.photoDelegate",
                                            assumeAppleLog: assumeAppleLog)
        }

        // Fallback to encoded photo data
        if ciImage == nil, let data = photo.fileDataRepresentation() {
            ciImage = CIImage(data: data)
        }

        let transferString = photo.metadata[kCVImageBufferTransferFunctionKey as String] as? String
        let primariesString = photo.metadata[kCVImageBufferColorPrimariesKey as String] as? String

        guard var ciImage else {
            completion(nil)
            return
        }

        if let orientation = exifOrientation {
            ciImage = ciImage.oriented(forExifOrientation: Int32(orientation.rawValue))
        }

        // Preserve transfer/primaries for stills (likely HLG/PQ) so the pipeline decodes correctly.
        if let transferString {
            if transferString == (kCVImageBufferTransferFunction_ITU_R_2100_HLG as String),
               let hlg = CGColorSpace(name: CGColorSpace.itur_2100_HLG) {
                ciImage = ciImage.settingProperties([CIImageOption.colorSpace.rawValue: hlg])
            } else if transferString == (kCVImageBufferTransferFunction_SMPTE_ST_2084_PQ as String),
                      let pq = CGColorSpace(name: CGColorSpace.itur_2100_PQ) {
                ciImage = ciImage.settingProperties([CIImageOption.colorSpace.rawValue: pq])
            }
        } else if let primariesString,
                  primariesString == (kCVImageBufferColorPrimaries_ITU_R_2020 as String),
                  let bt2020 = CGColorSpace(name: CGColorSpace.itur_2020) {
            ciImage = ciImage.settingProperties([CIImageOption.colorSpace.rawValue: bt2020])
        }

        let isAppleLog = transferString?.localizedCaseInsensitiveContains("applelog") ?? false

        completion(ciImage.settingAppleLogEncoded(isAppleLog))
    }
}

// MARK: - Apple Log video exporter

private struct AppleLogVideoExporter {
    let inputURL: URL
    let lut: CubeLUT
    let intensity: Float
    let isAppleLog: Bool
    private let pipeline = AppleLogPipeline()
    // Default ON for troubleshooting; set LOG_LUT_DEBUG=0 to silence.
    private let debugLoggingEnabled = ProcessInfo.processInfo.environment["LOG_LUT_DEBUG"] != "0"

    private func debugLog(_ message: String) {
        guard debugLoggingEnabled else { return }
        print(message)
    }

    func export() async throws -> URL {
        debugLog("🎬 [VideoExport] Starting export:")
        debugLog("   - Input: \(inputURL.lastPathComponent)")
        debugLog("   - Intensity: \(intensity)")

        let asset = AVAsset(url: inputURL)
        guard let track = asset.tracks(withMediaType: .video).first else {
            throw VideoProcessingError.missingVideoTrack
        }

        debugLog("   - Track size: \(track.naturalSize)")
        debugLog("   - Estimated bitrate: \(track.estimatedDataRate / 1_000_000) Mbps")

        let reader = try AVAssetReader(asset: asset)
        // Configure reader to decode to 10-bit YUV if possible, to preserve Apple Log data
        let readerSettings: [String: Any] = [
            kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_420YpCbCr10BiPlanarVideoRange
        ]
        let readerOutput = AVAssetReaderTrackOutput(track: track, outputSettings: readerSettings)
        readerOutput.alwaysCopiesSampleData = false
        guard reader.canAdd(readerOutput) else {
            throw VideoProcessingError.readerFailed
        }
        reader.add(readerOutput)

        let outputURL = FileManager.default.temporaryDirectory.appendingPathComponent("graded_\(UUID().uuidString).mov")
        try? FileManager.default.removeItem(at: outputURL)

        let writer = try AVAssetWriter(outputURL: outputURL, fileType: .mov)
        
        // Use standard video settings based on input track
        let writerSettings: [String: Any] = [
            AVVideoCodecKey: AVVideoCodecType.hevc,
            AVVideoWidthKey: track.naturalSize.width,
            AVVideoHeightKey: track.naturalSize.height
        ]
        
        let writerInput = AVAssetWriterInput(mediaType: .video, outputSettings: writerSettings)
        writerInput.transform = track.preferredTransform
        writerInput.expectsMediaDataInRealTime = false
        
        guard writer.canAdd(writerInput) else {
            throw VideoProcessingError.exportFailed
        }
        writer.add(writerInput)

        let adaptor = AVAssetWriterInputPixelBufferAdaptor(assetWriterInput: writerInput,
                                                           sourcePixelBufferAttributes: [
                                                               kCVPixelBufferPixelFormatTypeKey as String: kCVPixelFormatType_32BGRA,
                                                               kCVPixelBufferWidthKey as String: track.naturalSize.width,
                                                               kCVPixelBufferHeightKey as String: track.naturalSize.height
                                                           ])

        guard reader.startReading(), writer.startWriting() else {
            throw VideoProcessingError.readerFailed
        }

        let colorSpace = CGColorSpace(name: CGColorSpace.displayP3)!
        var startTime: CMTime?
        var frameCount = 0

        exportLoop: while reader.status == .reading {
            var shouldContinue = true
            autoreleasepool {
                guard let sample = readerOutput.copyNextSampleBuffer() else {
                    shouldContinue = false
                    return
                }
                
                guard let sourceBuffer = CMSampleBufferGetImageBuffer(sample),
                      let pixelBufferPool = adaptor.pixelBufferPool else {
                    return
                }

                var renderBuffer: CVPixelBuffer?
                let status = CVPixelBufferPoolCreatePixelBuffer(nil, pixelBufferPool, &renderBuffer)
                guard status == kCVReturnSuccess, let outputBuffer = renderBuffer else {
                    print("⚠️ [VideoExport] Failed to create pixel buffer (status: \(status))")
                    return
                }

                var sourceImage = CIImage.appleLogImage(from: sourceBuffer,
                                                        context: "AppleLogVideoExporter.reader",
                                                        assumeAppleLog: isAppleLog)
                
                // Force Apple Log flag if we know it was recorded as such
                if isAppleLog {
                    sourceImage = sourceImage.settingAppleLogEncoded(true)
                }
                
                if debugLoggingEnabled, frameCount % 30 == 0 {
                    print("📸 [VideoExport] Frame \(frameCount): AppleLogEncoded=\(sourceImage.appleLogEncoded)")
                }

                guard let graded = pipeline.process(sourceImage, lut: lut, intensity: intensity) else {
                    print("⚠️ [VideoExport] Failed to process frame \(frameCount)")
                    return
                }

                pipeline.context.render(graded,
                                        to: outputBuffer,
                                        bounds: graded.extent,
                                        colorSpace: colorSpace)

                let timestamp = CMSampleBufferGetPresentationTimeStamp(sample)
                if startTime == nil {
                    startTime = timestamp
                    writer.startSession(atSourceTime: timestamp)
                }

                // Use Task.yield instead of Thread.sleep for async-friendly waiting
                var retryCount = 0
                while !writerInput.isReadyForMoreMediaData {
                    if writer.status == .failed {
                        shouldContinue = false
                        return
                    }
                    retryCount += 1
                    if retryCount > 500 {  // 1 second timeout
                        print("⚠️ [VideoExport] Writer not ready after timeout")
                        shouldContinue = false
                        return
                    }
                    usleep(2000)  // 2ms sleep
                }

                if !adaptor.append(outputBuffer, withPresentationTime: timestamp) {
                    print("⚠️ [VideoExport] Failed to append frame \(frameCount)")
                }

                frameCount += 1
                if debugLoggingEnabled, frameCount % 30 == 0 {
                    print("🎬 [VideoExport] Processed \(frameCount) frames")
                }
            }
            
            if !shouldContinue {
                break exportLoop
            }
        }

        writerInput.markAsFinished()
        reader.cancelReading()
        await writer.finishWriting()

        guard writer.status == .completed else {
            throw writer.error ?? VideoProcessingError.exportFailed
        }

        return outputURL
    }
}

enum VideoProcessingError: Error, LocalizedError {
    case missingVideoTrack
    case pixelBufferFailure
    case exportFailed
    case readerFailed

    var errorDescription: String? {
        switch self {
        case .missingVideoTrack:
            return "Video track missing from recording."
        case .pixelBufferFailure:
            return "Unable to allocate pixel buffer for export."
        case .exportFailed:
            return "Failed to export graded video."
        case .readerFailed:
            return "Unable to read recorded video samples."
        }
    }
}
