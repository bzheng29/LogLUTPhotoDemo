import SwiftUI
import Combine
import PhotosUI

struct CameraTabView: View {
    @EnvironmentObject private var captureManager: CaptureManager
    @EnvironmentObject private var pipeline: PipelineViewModel
    @EnvironmentObject private var lutManager: LUTManager
    @StateObject private var videoManager = VideoRecordingManager()
    @State private var showLUTSelector = false
    @State private var showPreviewSheet = false
    @State private var showVideoPreview = false
    @State private var pickerItem: PhotosPickerItem?
    @State private var selectedMode: CameraMode = .photo
    @State private var selectedLens: CameraLens = .oneX
    @State private var focusIndicatorPoint: CGPoint?
    @State private var focusIndicatorVisible = false
    @State private var focusIndicatorWorkItem: DispatchWorkItem?
    @State private var showDebugOverlay = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            GeometryReader { proxy in
                ZStack {
                    CameraPreviewView(session: captureManager.session,
                                      onDeviceFocus: { point in
                                          captureManager.focus(at: point,
                                                               allowAutoFocus: selectedLens.supportsAutoFocus)
                                      }, onIndicatorUpdate: { normalized in
                                          displayFocusIndicator(at: normalized)
                                      })
                        .ignoresSafeArea()

                    if focusIndicatorVisible, let indicator = focusIndicatorPoint {
                        FocusIndicatorView()
                            .frame(width: 90, height: 90)
                            .position(x: indicator.x * proxy.size.width,
                                      y: indicator.y * proxy.size.height)
                            .transition(.scale.combined(with: .opacity))
                    }
                }
            }
            .ignoresSafeArea()

            VStack(spacing: 0) {
                topBar
                Spacer()
                bottomBar
            }
            .padding(.horizontal, 24)
            .padding(.vertical, 32)

            // Recording indicator
            if videoManager.recordingState == .recording {
                VStack {
                    HStack(spacing: 8) {
                        Circle()
                            .fill(Color.red)
                            .frame(width: 12, height: 12)
                        Text("REC \(formatDuration(videoManager.recordingDuration))")
                            .font(.system(.body, design: .monospaced))
                            .fontWeight(.semibold)
                            .foregroundColor(.white)
                    }
                    .padding(.horizontal, 16)
                    .padding(.vertical, 8)
                    .background(Color.black.opacity(0.6), in: Capsule())
                    .padding(.top, 60)

                    Spacer()
                }
            }

            // Debug overlay
            if showDebugOverlay {
                DebugOverlay(
                    captureManager: captureManager,
                    videoManager: videoManager,
                    pipeline: pipeline,
                    lutManager: lutManager
                )
                .transition(.move(edge: .bottom).combined(with: .opacity))
            }

            if videoManager.isProcessingVideo {
                VideoProcessingHUD()
            }
        }
        .overlay(alignment: .top) {
            LinearGradient(colors: [.black.opacity(0.65), .clear], startPoint: .top, endPoint: .bottom)
                .frame(height: 220)
                .allowsHitTesting(false)
        }
        .overlay(alignment: .bottom) {
            LinearGradient(colors: [.clear, .black.opacity(0.85)], startPoint: .top, endPoint: .bottom)
                .frame(height: 280)
                .allowsHitTesting(false)
        }
        .sheet(isPresented: $showLUTSelector) {
            LUTSelectorView()
                .environmentObject(lutManager)
        }
        .fullScreenCover(isPresented: $showPreviewSheet) {
            CameraPreviewReviewView()
                .environmentObject(pipeline)
                .environmentObject(lutManager)
        }
        .fullScreenCover(isPresented: $showVideoPreview) {
            if let url = videoManager.processedVideoURL {
                VideoPreviewView(
                    url: url,
                    onDismiss: { showVideoPreview = false },
                    onSave: {
                        Task {
                            await videoManager.saveProcessedVideoToPhotos()
                        }
                    }
                )
            } else {
                Color.black
                    .ignoresSafeArea()
                    .overlay(ProgressView("Preparing video…").foregroundColor(.white))
            }
        }
        .onAppear {
            captureManager.configureSession()
            captureManager.setContinuousAutoFocusEnabled(selectedLens.supportsAutoFocus)
            captureManager.setZoomFactor(selectedLens.zoomFactor)

            // Setup video recording
            videoManager.captureSession = captureManager.session
            videoManager.photoOutput = captureManager.photoOutput
            videoManager.setupVideoOutput(for: captureManager.session)
            videoManager.intensity = pipeline.intensity
            videoManager.activeLUT = lutManager.activeLUT
            videoManager.isAppleLogEnabled = captureManager.isAppleLogActive
        }
        .onDisappear {
            captureManager.stopSession()
        }
        .onChange(of: pickerItem) { newValue in
            pipeline.handlePhotoPickerSelection(newValue)
        }
        .onReceive(captureManager.$capturedImage.compactMap { $0 }) { image in
            print("📱 [CameraTabView] Received captured image. Presenting Review Sheet.")
            pipeline.setSourceImage(image,
                                    isAppleLogEncoded: captureManager.lastPhotoIsScientificLog,
                                    inputGain: captureManager.lastExposureGain,
                                    wbGains: captureManager.lastWBGains)
            showPreviewSheet = true
        }
        .onReceive(captureManager.$latestVideoFrame) { image in
            if let image {
                videoManager.handleVideoFrame(image)
            }
        }
        .onReceive(lutManager.$activeLUT) { lut in
            pipeline.setActiveLUT(lut)
            videoManager.activeLUT = lut
        }
        .onChange(of: pipeline.intensity) { newValue in
            videoManager.intensity = newValue
        }
        .onReceive(videoManager.$processedVideoURL.compactMap { $0 }) { url in
            print("📱 [CameraTabView] Received processed video URL: \(url.lastPathComponent)")
            showVideoPreview = true
        }
        .onChange(of: selectedLens) { newValue in
            captureManager.setZoomFactor(newValue.zoomFactor)
            captureManager.setContinuousAutoFocusEnabled(newValue.supportsAutoFocus)
        }
        .onChange(of: captureManager.isAppleLogActive) { newValue in
            videoManager.isAppleLogEnabled = newValue
        }
    }

    private var topBar: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Button {
                    showLUTSelector = true
                } label: {
                    Image(systemName: "cube.transparent")
                        .font(.title3)
                        .foregroundColor(.white)
                        .padding(10)
                        .background(.ultraThinMaterial, in: Circle())
                }

                Spacer()

                Text(selectedMode.displayName)
                    .font(.caption)
                    .fontWeight(.semibold)
                    .foregroundColor(.white)
                    .padding(.horizontal, 16)
                    .padding(.vertical, 6)
                    .background(Color.white.opacity(0.2), in: Capsule())

                Spacer()

                // Debug toggle
                Button {
                    withAnimation(.easeInOut(duration: 0.3)) {
                        showDebugOverlay.toggle()
                    }
                } label: {
                    Image(systemName: showDebugOverlay ? "ladybug.fill" : "ladybug")
                        .font(.title3)
                        .foregroundColor(showDebugOverlay ? .yellow : .white)
                        .padding(10)
                        .background(.ultraThinMaterial, in: Circle())
                }

                PhotosPicker(selection: $pickerItem, matching: .images) {
                    Image(systemName: "photo.on.rectangle.angled")
                        .font(.title3)
                        .foregroundColor(.white)
                        .padding(10)
                        .background(.ultraThinMaterial, in: Circle())
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                Text(lutManager.activeLUT?.name ?? "No LUT Loaded")
                    .font(.headline)
                    .foregroundColor(.white)
                Text("Intensity \(Int(pipeline.intensity * 100))%")
                    .font(.caption)
                    .foregroundColor(.white.opacity(0.75))
                Text(shootingSpecsDescription)
                    .font(.caption2)
                    .foregroundColor(.white.opacity(0.7))
                resolutionSelector
            }
        }
    }

    private var bottomBar: some View {
        VStack(spacing: 16) {
            Text(selectedMode.displayName)
                .font(.title2.weight(.semibold))
                .foregroundColor(.white)
                .tracking(4)

            lensSelector

            if !selectedLens.supportsAutoFocus {
                Text("Manual focus only at \(selectedLens.label). Tap the frame to focus.")
                    .font(.caption2)
                    .foregroundColor(.white.opacity(0.75))
            }

            captureControls

            modeSelector
        }
    }

    private var captureControls: some View {
        HStack {
            // Left button - Preview or Comparison
            Button {
                if selectedMode == .video && videoManager.recordingState == .recording {
                    showPreviewSheet = true
                } else if latestPreviewImage != nil {
                    showPreviewSheet = true
                }
            } label: {
                Group {
                    if let image = latestPreviewImage {
                        Image(uiImage: image)
                            .resizable()
                            .scaledToFill()
                    } else {
                        Image(systemName: selectedMode == .video ? "photo.stack" : "photo")
                            .font(.headline)
                            .foregroundColor(.white.opacity(0.8))
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }
                .frame(width: 64, height: 64)
                .background(Color.white.opacity(latestPreviewImage == nil ? 0.15 : 0))
                .clipShape(RoundedRectangle(cornerRadius: 12))
                .overlay(
                    RoundedRectangle(cornerRadius: 12)
                        .stroke(Color.white.opacity(0.4), lineWidth: 1)
                )
            }
            .buttonStyle(.plain)

            Spacer()

            // Center button - Capture (photo/video)
            if selectedMode == .photo {
                Button(action: captureManager.capturePhoto) {
                    ZStack {
                        Circle()
                            .stroke(Color.white.opacity(0.6), lineWidth: 4)
                            .frame(width: 82, height: 82)
                        Circle()
                            .fill(Color.white)
                            .frame(width: 68, height: 68)
                    }
                }
            } else {
                Button(action: handleVideoButton) {
                    ZStack {
                        Circle()
                            .stroke(Color.white.opacity(0.6), lineWidth: 4)
                            .frame(width: 82, height: 82)
                        RoundedRectangle(cornerRadius: videoManager.recordingState == .recording ? 8 : 34)
                            .fill(Color.red)
                            .frame(width: videoManager.recordingState == .recording ? 32 : 68,
                                   height: videoManager.recordingState == .recording ? 32 : 68)
                    }
                }
                .animation(.easeInOut(duration: 0.2), value: videoManager.recordingState)
            }

            Spacer()

            // Right button - Settings
            Button {
                showPreviewSheet = true
            } label: {
                Image(systemName: "slider.horizontal.3")
                    .font(.title3.weight(.semibold))
                    .foregroundColor(.white)
                    .frame(width: 64, height: 64)
                    .background(Color.white.opacity(0.12), in: RoundedRectangle(cornerRadius: 16))
            }
        }
    }

    private var resolutionSelector: some View {
        Group {
            if captureManager.availableResolutionModes.count > 1 {
                HStack(spacing: 12) {
                    ForEach(captureManager.availableResolutionModes, id: \.self) { mode in
                        let isSelected = captureManager.resolutionMode == mode
                        Button {
                            captureManager.setPhotoResolutionMode(mode)
                        } label: {
                            Text(captureManager.resolutionLabel(for: mode))
                                .font(.caption.weight(.semibold))
                                .foregroundColor(isSelected ? .black : .white)
                                .padding(.horizontal, 14)
                                .padding(.vertical, 6)
                                .background(isSelected ? Color.white : Color.white.opacity(0.15), in: Capsule())
                        }
                    }
                }
            }
        }
    }

    private var lensSelector: some View {
        HStack(spacing: 14) {
            ForEach(CameraLens.allCases, id: \.self) { lens in
                let isSelected = lens == selectedLens
                let supported = captureManager.maxZoomFactor + 0.05 >= lens.zoomFactor

                Button {
                    if supported {
                        selectedLens = lens
                    }
                } label: {
                    Text(lens.label)
                        .font(.headline.weight(.semibold))
                        .foregroundColor(isSelected ? .black : .white)
                        .frame(width: 54, height: 54)
                        .background(
                            Circle()
                                .fill(isSelected ? Color.white : Color.white.opacity(supported ? 0.15 : 0.05))
                        )
                        .overlay(
                            Circle()
                                .stroke(Color.white.opacity(isSelected ? 0 : 0.4), lineWidth: 1)
                        )
                        .opacity(supported ? 1 : 0.25)
                }
                .disabled(!supported)
            }
        }
    }

    private var modeSelector: some View {
        HStack(spacing: 12) {
            ForEach(CameraMode.allCases, id: \.self) { mode in
                Button {
                    selectMode(mode)
                } label: {
                    Text(mode.displayName)
                        .font(.footnote.weight(mode == selectedMode ? .semibold : .regular))
                        .foregroundColor(mode == selectedMode ? .black : .white.opacity(0.75))
                        .padding(.horizontal, 18)
                        .padding(.vertical, 6)
                        .background(
                            Capsule()
                                .fill(mode == selectedMode ? Color.white : Color.clear)
                        )
                }
                .buttonStyle(.plain)
            }
        }
        .padding(6)
        .background(Color.white.opacity(0.12), in: Capsule())
    }

    private var latestPreviewImage: UIImage? {
        pipeline.previewImage ?? pipeline.beforeImage
    }

    private var shootingSpecsDescription: String {
        let components = [resolutionText, "HEIF", String(format: "%.1f×", captureManager.currentZoomFactor)]
        return components.joined(separator: " • ")
    }

    private var resolutionText: String {
        let dims = captureManager.activePhotoDimensions
        if dims.width > 0 && dims.height > 0 {
            let mp = Double(dims.width * dims.height) / 1_000_000
            return "\(Int(mp.rounded()))MP"
        }
        return captureManager.resolutionMode.displayLabel
    }

    private func displayFocusIndicator(at normalizedPoint: CGPoint) {
        focusIndicatorPoint = normalizedPoint
        focusIndicatorVisible = true
        focusIndicatorWorkItem?.cancel()
        let workItem = DispatchWorkItem {
            withAnimation(.easeOut(duration: 0.2)) {
                focusIndicatorVisible = false
            }
        }
        focusIndicatorWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.2, execute: workItem)
    }

    private func handleVideoButton() {
        if videoManager.recordingState == .recording {
            videoManager.stopRecording()
        } else {
            videoManager.startRecording()
        }
    }

    private func selectMode(_ mode: CameraMode) {
        guard selectedMode != mode else { return }

        if selectedMode == .video && videoManager.recordingState == .recording {
            videoManager.stopRecording()
        }

        withAnimation(.easeInOut(duration: 0.2)) {
            selectedMode = mode
        }
    }

    private func formatDuration(_ duration: TimeInterval) -> String {
        let minutes = Int(duration) / 60
        let seconds = Int(duration) % 60
        return String(format: "%d:%02d", minutes, seconds)
    }

}

extension CameraTabView {
    enum CameraLens: CaseIterable {
        case oneX, twoX, fourX, eightX

        var label: String {
            switch self {
            case .oneX: "1×"
            case .twoX: "2×"
            case .fourX: "4×"
            case .eightX: "8×"
            }
        }

        var zoomFactor: CGFloat {
            switch self {
            case .oneX: 1
            case .twoX: 2
            case .fourX: 4
            case .eightX: 8
            }
        }

        var supportsAutoFocus: Bool {
            switch self {
            case .oneX, .twoX:
                return true
            case .fourX, .eightX:
                return false
            }
        }
    }

    enum CameraMode: String, CaseIterable {
        case photo, video

        var displayName: String {
            rawValue.uppercased()
        }
    }
}

private struct FocusIndicatorView: View {
    var body: some View {
        ZStack {
            Circle()
                .stroke(Color.white.opacity(0.9), lineWidth: 1.5)
            Circle()
                .stroke(Color.white.opacity(0.4), style: StrokeStyle(lineWidth: 1, dash: [4, 4]))
                .scaleEffect(1.2)
            Circle()
                .fill(Color.white.opacity(0.15))
                .frame(width: 6, height: 6)
        }
        .shadow(color: .black.opacity(0.5), radius: 8)
    }
}

private struct VideoProcessingHUD: View {
    var body: some View {
        ZStack {
            Color.black.opacity(0.65)
                .ignoresSafeArea()

            VStack(spacing: 12) {
                ProgressView()
                    .progressViewStyle(.circular)
                    .tint(.white)
                Text("Rendering graded video…")
                    .font(.headline)
                    .foregroundColor(.white)
            }
            .padding(24)
            .background(Color.black.opacity(0.75), in: RoundedRectangle(cornerRadius: 18))
        }
        .transition(.opacity)
    }
}
