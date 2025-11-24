import SwiftUI
import AVFoundation
import CoreMedia
import CoreVideo

struct DebugOverlay: View {
    @ObservedObject var captureManager: CaptureManager
    @ObservedObject var videoManager: VideoRecordingManager
    @ObservedObject var pipeline: PipelineViewModel
    @ObservedObject var lutManager: LUTManager

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Spacer()

            VStack(alignment: .leading, spacing: 8) {
                // Header
                HStack {
                    Text("🐛 Debug Info")
                        .font(.headline)
                        .foregroundColor(.white)
                    Spacer()
                    Text("Tap to scroll")
                        .font(.caption2)
                        .foregroundColor(.white.opacity(0.6))
                }
                .padding(.bottom, 4)

                Divider()
                    .background(Color.white.opacity(0.3))

                ScrollView {
                    VStack(alignment: .leading, spacing: 12) {
                        // Photo Settings
                        debugSection(title: "📸 Photo Settings") {
                            debugRow("Resolution Mode", captureManager.resolutionMode.displayLabel)
                            debugRow("Available Modes", captureManager.availableResolutionModes.map { $0.displayLabel }.joined(separator: ", "))
                            debugRow("Active Dimensions", formatDimensions(captureManager.activePhotoDimensions))
                            debugRow("Zoom Factor", String(format: "%.2f×", captureManager.currentZoomFactor))
                            debugRow("Max Zoom", String(format: "%.2f×", captureManager.maxZoomFactor))
                            debugRow("Auth Status", "\(captureManager.authorizationStatus.rawValue)")
                        }

                        // Video Settings
                        debugSection(title: "🎥 Video Settings") {
                            debugRow("Recording State", stateText(videoManager.recordingState))
                            debugRow("Recording Duration", String(format: "%.1fs", videoManager.recordingDuration))
                            debugRow("Video Frame", videoManager.videoFrameImage != nil ? "✅ Available" : "❌ None")
                            debugRow("Pipeline Photo", videoManager.photoPipelineImage != nil ? "✅ Available" : "❌ None")
                        }

                        // Session Info
                        debugSection(title: "⚙️ Session Info") {
                            debugRow("Session Running", captureManager.session.isRunning ? "✅ Yes" : "❌ No")
                            debugRow("Session Preset", "\(captureManager.session.sessionPreset.rawValue)")
                            debugRow("Inputs", "\(captureManager.session.inputs.count)")
                            debugRow("Outputs", "\(captureManager.session.outputs.count)")
                        }

                        // Device Info
                        if let device = getCurrentDevice() {
                            debugSection(title: "📱 Device Info") {
                                debugRow("Device Type", device.deviceType.rawValue)
                                debugRow("Position", device.position == .back ? "Back" : "Front")
                                debugRow("Formats Available", "\(device.formats.count)")
                                debugRow("Focus Mode", focusModeText(device.focusMode))
                                debugRow("Exposure Mode", exposureModeText(device.exposureMode))

                                if #available(iOS 17.0, *) {
                                    let dims = device.activeFormat.supportedMaxPhotoDimensions
                                    debugRow("Supported Dimensions", "\(dims.count)")
                                    ForEach(Array(dims.enumerated()), id: \.offset) { index, dim in
                                        debugRow("  [\(index)]", formatDimensions(dim))
                                    }
                                }
                            }
                        }

                        // Active Format Info
                        if let device = getCurrentDevice() {
                            debugSection(title: "🎬 Active Format") {
                                let format = device.activeFormat
                                debugRow("Media Type", format.mediaType.rawValue)
                                debugRow("Pixel Format", formatName(for: format.formatDescription.mediaSubType.rawValue))
                                debugRow("Color Space", "\(format.supportedColorSpaces.map { "\($0.rawValue)" }.joined(separator: ", "))")
                                
                                let dims = format.formatDescription.dimensions
                                debugRow("Video Dimensions", "\(dims.width)×\(dims.height)")

                                if #available(iOS 17.0, *) {
                                    let maxDims = format.supportedMaxPhotoDimensions.max(by: {
                                        ($0.width * $0.height) < ($1.width * $1.height)
                                    })
                                    if let maxDims = maxDims {
                                        debugRow("Max Photo Dims", formatDimensions(maxDims))
                                    }
                                }
                            }
                        }

                        // Pipeline Info
                        debugSection(title: "🎨 Pipeline Info") {
                            if let lut = lutManager.activeLUT {
                                debugRow("LUT Name", lut.name)
                                debugRow("LUT Size", "\(lut.size)³")
                                debugRow("LUT Output", "\(lut.outputSpace)")
                            } else {
                                debugRow("LUT Active", "None")
                            }
                            debugRow("Intensity", String(format: "%.0f%%", pipeline.intensity * 100))
                            debugRow("Preview Image", pipeline.previewImage != nil ? "✅ Available" : "❌ None")
                            debugRow("Before Image", pipeline.beforeImage != nil ? "✅ Available" : "❌ None")
                            debugRow("Processing", pipeline.isProcessing ? "✅ Yes" : "❌ No")
                            if let error = pipeline.lastError {
                                debugRow("Last Error", error.localizedDescription)
                            }
                        }

                        // Color Pipeline Details
                        debugSection(title: "🎨 Color Pipeline") {
                            let isLog = captureManager.latestVideoFrame?.appleLogEncoded ?? false
                            debugRow("Input Signal", isLog ? "Apple Log (Native)" : "Rec.709 (SDR)")
                            
                            if let lut = lutManager.activeLUT {
                                debugRow("LUT Input", "\(lut.inputSpace)")
                                debugRow("LUT Output", "\(lut.outputSpace)")
                                
                                if !isLog {
                                    debugRow("Conversion", "SDR → AWG Linear → Apple Log")
                                } else {
                                    debugRow("Conversion", "Log → Linear → Log (Pass-through)")
                                }
                            } else {
                                debugRow("Pipeline", "Passthrough")
                            }
                            
                            debugRow("Working Space", "Linear P3 / AWG")
                            debugRow("Output Space", "Display P3")
                        }
                    }
                    .padding(.vertical, 8)
                }
                .frame(maxHeight: 400)
            }
            .padding(16)
            .background(Color.black.opacity(0.85))
            .cornerRadius(12)
            .overlay(
                RoundedRectangle(cornerRadius: 12)
                    .stroke(Color.white.opacity(0.2), lineWidth: 1)
            )
            .padding(.horizontal, 12)
            .padding(.bottom, 12)
        }
    }

    private func debugSection<Content: View>(title: String, @ViewBuilder content: () -> Content) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundColor(.yellow)

            content()
        }
    }

    private func debugRow(_ label: String, _ value: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Text(label + ":")
                .font(.caption)
                .foregroundColor(.white.opacity(0.7))
                .frame(width: 140, alignment: .leading)

            Text(value)
                .font(.caption.monospacedDigit())
                .foregroundColor(.white)
                .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private func formatDimensions(_ dimensions: CMVideoDimensions) -> String {
        if dimensions.width == 0 && dimensions.height == 0 {
            return "Not set"
        }
        let mp = Double(dimensions.width * dimensions.height) / 1_000_000
        return "\(dimensions.width)×\(dimensions.height) (\(String(format: "%.1f", mp))MP)"
    }

    private func stateText(_ state: VideoRecordingManager.RecordingState) -> String {
        switch state {
        case .idle: return "Idle"
        case .recording: return "🔴 Recording"
        case .paused: return "⏸ Paused"
        }
    }

    private func focusModeText(_ mode: AVCaptureDevice.FocusMode) -> String {
        switch mode {
        case .locked: return "Locked"
        case .autoFocus: return "Auto"
        case .continuousAutoFocus: return "Continuous"
        @unknown default: return "Unknown"
        }
    }

    private func exposureModeText(_ mode: AVCaptureDevice.ExposureMode) -> String {
        switch mode {
        case .locked: return "Locked"
        case .autoExpose: return "Auto"
        case .continuousAutoExposure: return "Continuous"
        case .custom: return "Custom"
        @unknown default: return "Unknown"
        }
    }

    private func getCurrentDevice() -> AVCaptureDevice? {
        // Access the current device from the session
        guard let input = captureManager.session.inputs.first as? AVCaptureDeviceInput else {
            return nil
        }
        return input.device
    }

    private func getMemoryUsage() -> UInt64 {
        var info = mach_task_basic_info()
        var count = mach_msg_type_number_t(MemoryLayout<mach_task_basic_info>.size)/4
        let kerr: kern_return_t = withUnsafeMutablePointer(to: &info) {
            $0.withMemoryRebound(to: integer_t.self, capacity: 1) {
                task_info(mach_task_self_, task_flavor_t(MACH_TASK_BASIC_INFO), $0, &count)
            }
        }
        return kerr == KERN_SUCCESS ? info.resident_size : 0
    }

    private func formatName(for type: FourCharCode) -> String {
        let code = type
        let result = String(format: "%c%c%c%c",
                            (code >> 24) & 0xff,
                            (code >> 16) & 0xff,
                            (code >> 8) & 0xff,
                            code & 0xff)
        let trimmed = result.trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? "\(type)" : trimmed
    }
}
