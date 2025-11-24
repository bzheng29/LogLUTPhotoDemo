import SwiftUI
import AVKit

struct VideoPreviewView: View {
    let url: URL
    let onDismiss: () -> Void
    let onSave: () -> Void

    @State private var player = AVPlayer()
    @State private var isPlaying = false

    var body: some View {
        ZStack {
            Color.black.ignoresSafeArea()

            VideoPlayer(player: player)
                .ignoresSafeArea()

            VStack {
                HStack {
                    Button(action: onDismiss) {
                        Image(systemName: "xmark")
                            .font(.title2)
                            .foregroundColor(.white)
                            .padding(12)
                            .background(Color.black.opacity(0.5), in: Circle())
                    }

                    Spacer()

                    Button(action: onSave) {
                        Label("Save", systemImage: "square.and.arrow.down")
                            .font(.headline)
                            .padding(.horizontal, 16)
                            .padding(.vertical, 10)
                            .background(Color.white.opacity(0.9), in: Capsule())
                    }
                }
                .padding()

                Spacer()

                Button(action: togglePlayback) {
                    Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                        .font(.system(size: 44, weight: .bold))
                        .foregroundColor(.white)
                        .padding(24)
                        .background(Color.black.opacity(0.55), in: Circle())
                }
                .padding(.bottom, 40)
            }
        }
        .onAppear {
            player = AVPlayer(url: url)
            player.play()
            isPlaying = true
        }
        .onDisappear {
            player.pause()
        }
    }

    private func togglePlayback() {
        if isPlaying {
            player.pause()
        } else {
            player.play()
        }
        isPlaying.toggle()
    }
}
