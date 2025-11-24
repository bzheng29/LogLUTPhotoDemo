import SwiftUI
import CoreImage

struct PhotoComparisonView: View {
    let videoFrameImage: CIImage?
    let photoPipelineImage: CIImage?
    let onDismiss: () -> Void

    @State private var showingVideoFrame = true
    @State private var sliderPosition: CGFloat = 0.5

    private static let displayColorSpace = CGColorSpace(name: CGColorSpace.displayP3) ?? CGColorSpaceCreateDeviceRGB()
    private static let sharedContext: CIContext = {
        CIContext(options: [
            .workingColorSpace: PhotoComparisonView.displayColorSpace,
            .outputColorSpace: PhotoComparisonView.displayColorSpace
        ])
    }()

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VStack(spacing: 0) {
                // Header
                header

                // Main comparison area
                GeometryReader { geometry in
                    ZStack {
                        // Comparison modes
                        if comparisonMode == .sideBySide {
                            sideBySideView(geometry: geometry)
                        } else if comparisonMode == .slider {
                            sliderComparisonView(geometry: geometry)
                        } else {
                            toggleView(geometry: geometry)
                        }
                    }
                }

                // Controls
                controls
            }
        }
    }

    private var header: some View {
        HStack {
            Button(action: onDismiss) {
                Image(systemName: "xmark")
                    .font(.title3)
                    .foregroundColor(.white)
                    .padding(12)
                    .background(.ultraThinMaterial, in: Circle())
            }

            Spacer()

            Text("Photo Comparison")
                .font(.headline)
                .foregroundColor(.white)

            Spacer()

            Menu {
                Button("Side by Side") { comparisonMode = .sideBySide }
                Button("Slider") { comparisonMode = .slider }
                Button("Toggle") { comparisonMode = .toggle }
            } label: {
                Image(systemName: "square.split.2x1")
                    .font(.title3)
                    .foregroundColor(.white)
                    .padding(12)
                    .background(.ultraThinMaterial, in: Circle())
            }
        }
        .padding()
    }

    @State private var comparisonMode: ComparisonMode = .sideBySide

    enum ComparisonMode {
        case sideBySide
        case slider
        case toggle
    }

    private func sideBySideView(geometry: GeometryProxy) -> some View {
        HStack(spacing: 2) {
            // Video Frame
            ZStack {
                if let image = videoFrameImage {
                    Image(uiImage: renderImage(image))
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                } else {
                    placeholderView(text: "No Video Frame")
                }

                VStack {
                    Text("Video Frame")
                        .font(.caption)
                        .fontWeight(.semibold)
                        .foregroundColor(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.ultraThinMaterial, in: Capsule())
                    Spacer()
                }
                .padding()
            }
            .frame(width: geometry.size.width / 2)

            // Photo Pipeline
            ZStack {
                if let image = photoPipelineImage {
                    Image(uiImage: renderImage(image))
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                } else {
                    placeholderView(text: "No Photo")
                }

                VStack {
                    Text("Photo Pipeline")
                        .font(.caption)
                        .fontWeight(.semibold)
                        .foregroundColor(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.ultraThinMaterial, in: Capsule())
                    Spacer()
                }
                .padding()
            }
            .frame(width: geometry.size.width / 2)
        }
    }

    private func sliderComparisonView(geometry: GeometryProxy) -> some View {
        ZStack {
            // Bottom image (Photo Pipeline)
            if let image = photoPipelineImage {
                Image(uiImage: renderImage(image))
                    .resizable()
                    .aspectRatio(contentMode: .fit)
            }

            // Top image (Video Frame) with mask
            if let image = videoFrameImage {
                Image(uiImage: renderImage(image))
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .mask(
                        Rectangle()
                            .frame(width: geometry.size.width * sliderPosition)
                            .frame(maxWidth: .infinity, alignment: .leading)
                    )
            }

            // Slider line
            Rectangle()
                .fill(Color.white)
                .frame(width: 2)
                .frame(maxWidth: .infinity, alignment: .leading)
                .offset(x: geometry.size.width * sliderPosition)

            // Labels
            VStack {
                HStack {
                    Text("Video Frame")
                        .font(.caption)
                        .fontWeight(.semibold)
                        .foregroundColor(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.ultraThinMaterial, in: Capsule())

                    Spacer()

                    Text("Photo Pipeline")
                        .font(.caption)
                        .fontWeight(.semibold)
                        .foregroundColor(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.ultraThinMaterial, in: Capsule())
                }
                Spacer()
            }
            .padding()
        }
        .gesture(
            DragGesture(minimumDistance: 0)
                .onChanged { value in
                    sliderPosition = max(0, min(1, value.location.x / geometry.size.width))
                }
        )
    }

    private func toggleView(geometry: GeometryProxy) -> some View {
        ZStack {
            if showingVideoFrame {
                if let image = videoFrameImage {
                    Image(uiImage: renderImage(image))
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                } else {
                    placeholderView(text: "No Video Frame")
                }

                VStack {
                    Text("Video Frame")
                        .font(.caption)
                        .fontWeight(.semibold)
                        .foregroundColor(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.ultraThinMaterial, in: Capsule())
                    Spacer()
                }
                .padding()
            } else {
                if let image = photoPipelineImage {
                    Image(uiImage: renderImage(image))
                        .resizable()
                        .aspectRatio(contentMode: .fit)
                } else {
                    placeholderView(text: "No Photo")
                }

                VStack {
                    Text("Photo Pipeline")
                        .font(.caption)
                        .fontWeight(.semibold)
                        .foregroundColor(.white)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 6)
                        .background(.ultraThinMaterial, in: Capsule())
                    Spacer()
                }
                .padding()
            }
        }
        .onTapGesture {
            withAnimation(.easeInOut(duration: 0.3)) {
                showingVideoFrame.toggle()
            }
        }
    }

    private func placeholderView(text: String) -> some View {
        VStack {
            Image(systemName: "photo")
                .font(.system(size: 60))
                .foregroundColor(.gray)
            Text(text)
                .font(.headline)
                .foregroundColor(.gray)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .background(Color.black)
    }

    private var controls: some View {
        VStack(spacing: 16) {
            if comparisonMode == .slider {
                HStack {
                    Text("Slider Position")
                        .font(.caption)
                        .foregroundColor(.white.opacity(0.7))

                    Slider(value: $sliderPosition, in: 0...1)
                        .tint(.white)

                    Text("\(Int(sliderPosition * 100))%")
                        .font(.caption)
                        .foregroundColor(.white.opacity(0.7))
                        .frame(width: 50)
                }
                .padding(.horizontal, 24)
            }

            if comparisonMode == .toggle {
                Text("Tap image to toggle")
                    .font(.caption)
                    .foregroundColor(.white.opacity(0.7))
            }
        }
        .padding(.bottom, 32)
    }

    private func renderImage(_ ciImage: CIImage) -> UIImage {
        guard let cgImage = PhotoComparisonView.sharedContext.createCGImage(ciImage,
                                                    from: ciImage.extent,
                                                    format: .RGBAh,
                                                    colorSpace: PhotoComparisonView.displayColorSpace) else {
            return UIImage()
        }
        return UIImage(cgImage: cgImage, scale: UIScreen.main.scale, orientation: .up)
    }
}
