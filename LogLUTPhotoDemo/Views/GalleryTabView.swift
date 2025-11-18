import SwiftUI
import PhotosUI

struct GalleryTabView: View {
    @EnvironmentObject private var pipeline: PipelineViewModel
    @EnvironmentObject private var lutManager: LUTManager
    @State private var pickerItem: PhotosPickerItem?
    @State private var showDocumentPicker = false

    var body: some View {
        NavigationStack {
            VStack(spacing: 24) {
                PhotosPicker(selection: $pickerItem, matching: .images) {
                    Label("Import from Photos", systemImage: "photo")
                        .frame(maxWidth: .infinity)
                        .padding()
                        .background(Color.blue.opacity(0.1))
                        .clipShape(RoundedRectangle(cornerRadius: 12))
                }
                .onChange(of: pickerItem) { newValue in
                    pipeline.handlePhotoPickerSelection(newValue)
                }

                PreviewPanelView(showDocumentPicker: $showDocumentPicker)
            }
            .padding()
            .navigationTitle("Photos")
            .sheet(isPresented: $showDocumentPicker) {
                LUTDocumentPicker { url in
                    Task { await lutManager.loadLUT(from: url) }
                    showDocumentPicker = false
                }
            }
            .onReceive(lutManager.$activeLUT) { lut in
                pipeline.setActiveLUT(lut)
            }
        }
    }
}
