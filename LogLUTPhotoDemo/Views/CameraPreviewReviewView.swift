import SwiftUI
import PhotosUI

struct CameraPreviewReviewView: View {
    @EnvironmentObject private var pipeline: PipelineViewModel
    @EnvironmentObject private var lutManager: LUTManager
    @Environment(\.dismiss) private var dismiss

    @State private var isSaving = false
    @State private var showDebugInfo = true

    private var displayImage: UIImage? {
        pipeline.previewImage ?? pipeline.beforeImage
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            // Main image area (Full Screen)
            GeometryReader { geometry in
                ZStack {
                    if let image = displayImage {
                        Image(uiImage: image)
                            .resizable()
                            .aspectRatio(contentMode: .fit)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    } else {
                        Text("No Image")
                            .foregroundColor(.white)
                    }
                    
                    // Debug Info Overlay
                    if showDebugInfo, let image = displayImage {
                        VStack(alignment: .leading, spacing: 4) {
                            Text("LUT: \(lutManager.activeLUT?.name ?? "None")")
                            Text("Intensity: \(Int(pipeline.intensity * 100))%")
                            Text("Size: \(Int(image.size.width)) x \(Int(image.size.height))")
                        }
                        .font(.caption2.monospaced())
                        .foregroundColor(.green)
                        .padding(8)
                        .background(.black.opacity(0.6))
                        .cornerRadius(4)
                        .padding()
                        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
                        .padding(.top, 100) // Avoid header
                    }
                }
            }
            .ignoresSafeArea()

            // UI Overlays
            VStack(spacing: 0) {
                // Header
                header
                
                Spacer()

                // Controls
                controlBar
            }

            // Processing indicator
            if pipeline.isProcessing {
                Color.black.opacity(0.5)
                    .ignoresSafeArea()
                ProgressView()
                    .scaleEffect(1.5)
                    .tint(.white)
            }

            // Saving indicator
            if isSaving {
                Color.black.opacity(0.7)
                    .ignoresSafeArea()
                VStack(spacing: 16) {
                    ProgressView()
                        .scaleEffect(1.5)
                        .tint(.white)
                    Text("Saving to Photos...")
                        .foregroundColor(.white)
                        .font(.headline)
                }
            }
        }
        .statusBarHidden(true)
    }

    private var header: some View {
        HStack {
            Button(action: { dismiss() }) {
                Image(systemName: "xmark")
                    .font(.title3)
                    .foregroundColor(.white)
                    .padding(12)
                    .background(.ultraThinMaterial, in: Circle())
            }

            Spacer()

            Text("Photo Review")
                .font(.headline)
                .foregroundColor(.white)

            Spacer()
            
            // Toggle Debug Info
            Button(action: { showDebugInfo.toggle() }) {
                Image(systemName: "info.circle")
                    .font(.title3)
                    .foregroundColor(showDebugInfo ? .yellow : .white)
                    .padding(12)
                    .background(.ultraThinMaterial, in: Circle())
            }
        }
        .padding()
        .background(
            LinearGradient(
                colors: [.black.opacity(0.7), .clear],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: 100)
        )
    }

    private var controlBar: some View {
        VStack(spacing: 16) {
            // Exposure Slider
            VStack(spacing: 8) {
                HStack {
                    Text("Exposure")
                        .font(.caption)
                        .foregroundColor(.white.opacity(0.7))
                    
                    Spacer()
                    
                    Text(String(format: "%+.1f EV", pipeline.manualExposureEV))
                        .font(.caption.monospacedDigit())
                        .foregroundColor(.white)
                        .frame(width: 60, alignment: .trailing)
                }
                
                Slider(value: $pipeline.manualExposureEV, in: -3...3)
                    .tint(.white)
            }
            .padding(.horizontal, 24)

            // LUT Intensity control
            VStack(spacing: 8) {
                HStack {
                    Text("LUT Intensity")
                        .font(.caption)
                        .foregroundColor(.white.opacity(0.7))

                    Spacer()

                    Text("\(Int(pipeline.intensity * 100))%")
                        .font(.caption.monospacedDigit())
                        .foregroundColor(.white)
                        .frame(width: 50)
                }

                Slider(value: $pipeline.intensity, in: 0...1)
                    .tint(.white)
            }
            .padding(.horizontal, 24)

            // Action buttons
            HStack(spacing: 20) {
                Button {
                    shareImage()
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: "square.and.arrow.up")
                            .font(.title2)
                        Text("Share")
                            .font(.caption)
                    }
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                }

                Button {
                    saveImage()
                } label: {
                    VStack(spacing: 4) {
                        Image(systemName: "arrow.down.to.line")
                            .font(.title2)
                        Text("Save")
                            .font(.caption)
                    }
                    .foregroundColor(.white)
                    .frame(maxWidth: .infinity)
                }
                .disabled(displayImage == nil)
            }
            .padding(.horizontal, 24)
            .padding(.bottom, 32)
        }
        .background(
            LinearGradient(
                colors: [.clear, .black.opacity(0.8)],
                startPoint: .top,
                endPoint: .bottom
            )
            .frame(height: 220)
        )
    }

    // MARK: - Actions

    private func saveImage() {
        Task {
            isSaving = true
            await pipeline.saveCurrentImageToPhotos()
            try? await Task.sleep(for: .seconds(0.5))
            isSaving = false
        }
    }

    private func shareImage() {
        guard let image = displayImage else { return }

        let activityVC = UIActivityViewController(
            activityItems: [image],
            applicationActivities: nil
        )

        if let windowScene = UIApplication.shared.connectedScenes.first as? UIWindowScene,
           let window = windowScene.windows.first,
           let rootVC = window.rootViewController {
            activityVC.popoverPresentationController?.sourceView = window
            rootVC.present(activityVC, animated: true)
        }
    }
}
