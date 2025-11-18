import SwiftUI

struct PreviewPanelView: View {
    @EnvironmentObject private var pipeline: PipelineViewModel
    @EnvironmentObject private var lutManager: LUTManager

    @Binding var showDocumentPicker: Bool
    @State private var showOriginal = false

    private var displayImage: UIImage? {
        if showOriginal {
            return pipeline.beforeImage
        }
        return pipeline.previewImage ?? pipeline.beforeImage
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Group {
                if let image = displayImage {
                    Image(uiImage: image)
                        .resizable()
                        .scaledToFit()
                        .cornerRadius(12)
                        .overlay(
                            RoundedRectangle(cornerRadius: 12)
                                .strokeBorder(Color.white.opacity(0.2), lineWidth: 1)
                        )
                        .animation(.easeInOut, value: showOriginal)
                } else {
                    ZStack {
                        RoundedRectangle(cornerRadius: 12)
                            .fill(Color.secondary.opacity(0.2))
                        Text("Capture or import a photo to begin")
                            .foregroundColor(.secondary)
                    }
                    .frame(height: 240)
                }
            }

            HStack {
                Toggle("Show Original", isOn: $showOriginal)
                Spacer()
                if pipeline.isProcessing {
                    ProgressView()
                }
            }

            VStack(alignment: .leading) {
                Text("LUT Intensity")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                Slider(value: Binding(get: {
                    Double(pipeline.intensity)
                }, set: { newValue in
                    pipeline.intensity = Float(newValue)
                }), in: 0...1)
            }

            HStack {
                Button {
                    showDocumentPicker = true
                } label: {
                    Label(lutManager.activeLUT?.name ?? "Load LUT", systemImage: "square.and.arrow.down")
                }

                Spacer()

                Button {
                    Task { await pipeline.saveCurrentImageToPhotos() }
                } label: {
                    Label("Save", systemImage: "square.and.arrow.up")
                }
                .disabled(pipeline.previewImage == nil && pipeline.beforeImage == nil)
            }
        }
    }
}
