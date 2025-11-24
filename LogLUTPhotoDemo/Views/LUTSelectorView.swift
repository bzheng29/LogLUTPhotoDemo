import SwiftUI

struct LUTSelectorView: View {
    @EnvironmentObject private var lutManager: LUTManager
    @Environment(\.dismiss) private var dismiss
    @State private var showDocumentPicker = false

    var body: some View {
        NavigationView {
            ZStack {
                Color.black.ignoresSafeArea()

                ScrollView {
                    VStack(spacing: 24) {
                        // Header description
                        VStack(spacing: 8) {
                            Text("Choose Your Look")
                                .font(.title2.weight(.bold))
                                .foregroundColor(.white)

                            Text("Select a built-in LUT or import your own")
                                .font(.subheadline)
                                .foregroundColor(.white.opacity(0.7))
                        }
                        .padding(.top, 8)

                        // Built-in LUTs grid
                        LazyVGrid(columns: [
                            GridItem(.flexible(), spacing: 16),
                            GridItem(.flexible(), spacing: 16)
                        ], spacing: 16) {
                            ForEach(lutManager.availableBundledLUTs) { lut in
                                LUTCard(
                                    lut: lut,
                                    isSelected: lutManager.selectedBundledLUT == lut,
                                    onSelect: {
                                        Task {
                                            await lutManager.loadBundledLUT(lut)
                                        }
                                    }
                                )
                            }
                        }
                        .padding(.horizontal)

                        // Import custom LUT button
                        Button {
                            showDocumentPicker = true
                        } label: {
                            HStack(spacing: 12) {
                                Image(systemName: "square.and.arrow.down")
                                    .font(.title3)
                                VStack(alignment: .leading, spacing: 4) {
                                    Text("Import Custom LUT")
                                        .font(.headline)
                                    Text("Load your own .cube file")
                                        .font(.caption)
                                        .foregroundColor(.white.opacity(0.7))
                                }
                                Spacer()
                                Image(systemName: "chevron.right")
                                    .font(.caption)
                                    .foregroundColor(.white.opacity(0.5))
                            }
                            .foregroundColor(.white)
                            .padding(16)
                            .background(Color.white.opacity(0.1))
                            .cornerRadius(12)
                            .overlay(
                                RoundedRectangle(cornerRadius: 12)
                                    .stroke(Color.white.opacity(0.2), lineWidth: 1)
                            )
                        }
                        .padding(.horizontal)
                        .padding(.top, 8)
                    }
                    .padding(.bottom, 32)
                }
            }
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .navigationBarTrailing) {
                    Button("Done") {
                        dismiss()
                    }
                    .foregroundColor(.white)
                }
            }
            .sheet(isPresented: $showDocumentPicker) {
                LUTDocumentPicker { url in
                    Task {
                        await lutManager.loadLUT(from: url)
                        showDocumentPicker = false
                    }
                }
            }
        }
    }
}

// MARK: - LUT Card

private struct LUTCard: View {
    let lut: BundledLUT
    let isSelected: Bool
    let onSelect: () -> Void

    var body: some View {
        Button(action: onSelect) {
            VStack(spacing: 12) {
                // Icon
                ZStack {
                    Circle()
                        .fill(
                            LinearGradient(
                                colors: isSelected ?
                                    [Color.blue.opacity(0.6), Color.purple.opacity(0.6)] :
                                    [Color.white.opacity(0.1), Color.white.opacity(0.05)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            )
                        )
                        .frame(width: 64, height: 64)

                    Image(systemName: lut.icon)
                        .font(.system(size: 28))
                        .foregroundColor(.white)
                }

                // Name
                Text(lut.displayName)
                    .font(.headline)
                    .foregroundColor(.white)
                    .multilineTextAlignment(.center)
                    .lineLimit(2)
                    .minimumScaleFactor(0.8)

                // Description
                Text(lut.description)
                    .font(.caption2)
                    .foregroundColor(.white.opacity(0.6))
                    .multilineTextAlignment(.center)
                    .lineLimit(3)
                    .frame(height: 42)
            }
            .padding(16)
            .frame(maxWidth: .infinity)
            .frame(height: 200)
            .background(
                RoundedRectangle(cornerRadius: 16)
                    .fill(Color.white.opacity(isSelected ? 0.15 : 0.05))
            )
            .overlay(
                RoundedRectangle(cornerRadius: 16)
                    .stroke(
                        isSelected ?
                            LinearGradient(
                                colors: [Color.blue, Color.purple],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ) :
                            LinearGradient(
                                colors: [Color.white.opacity(0.2), Color.white.opacity(0.1)],
                                startPoint: .topLeading,
                                endPoint: .bottomTrailing
                            ),
                        lineWidth: isSelected ? 2 : 1
                    )
            )
            .shadow(
                color: isSelected ? Color.blue.opacity(0.3) : Color.clear,
                radius: isSelected ? 8 : 0
            )
        }
        .buttonStyle(.plain)
    }
}
