import SwiftUI
import UIKit

struct CameraPreviewReviewView: View {
    @EnvironmentObject private var pipeline: PipelineViewModel
    @Environment(\.dismiss) private var dismiss

    private var displayImage: UIImage? {
        pipeline.previewImage ?? pipeline.beforeImage
    }

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            if let image = displayImage {
                Image(uiImage: image)
                    .resizable()
                    .scaledToFit()
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                    .ignoresSafeArea()
            } else {
                placeholder
            }

            VStack {
                HStack {
                    Button {
                        dismiss()
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 32, weight: .semibold))
                            .foregroundColor(.white)
                            .shadow(radius: 6)
                    }
                    Spacer()
                }
                .padding(.horizontal, 20)
                .padding(.top, 28)

                Spacer()

                if displayImage != nil {
                    Button {
                        Task { await pipeline.saveCurrentImageToPhotos() }
                    } label: {
                        Text("Save Photo")
                            .font(.title3.weight(.semibold))
                            .foregroundColor(.black)
                            .frame(maxWidth: .infinity)
                            .padding(.vertical, 16)
                            .background(Color.white, in: Capsule())
                            .shadow(color: .black.opacity(0.3), radius: 12, x: 0, y: 6)
                    }
                    .padding(.horizontal, 40)
                    .padding(.bottom, 36)
                } else {
                    Text("Capture a photo to preview it here.")
                        .font(.footnote)
                        .foregroundColor(.white.opacity(0.65))
                        .padding(.bottom, 48)
                }
            }
        }
        .statusBarHidden(true)
    }

    private var placeholder: some View {
        VStack(spacing: 16) {
            Image(systemName: "photo")
                .font(.system(size: 48))
                .foregroundColor(.white.opacity(0.45))
            Text("No photo captured yet")
                .font(.subheadline)
                .foregroundColor(.white.opacity(0.6))
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
