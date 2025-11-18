import SwiftUI

struct ContentView: View {
    var body: some View {
        TabView {
            CameraTabView()
                .tabItem {
                    Label("Camera", systemImage: "camera.fill")
                }

            GalleryTabView()
                .tabItem {
                    Label("Photos", systemImage: "photo.on.rectangle")
                }
        }
    }
}
