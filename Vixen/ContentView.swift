import SwiftUI
import CoreAudio

struct ContentView: View {
    @StateObject private var audio = AudioManager()

    var body: some View {
        VStack(spacing: 0) {
            // Title bar area
            HStack {
                Text("Vixen")
                    .font(.headline)
                    .foregroundStyle(.primary)
                Spacer()
                Text("Volume Mixer")
                    .font(.subheadline)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 12)
            .background(Material.bar)

            Divider()

            // Mixer channels
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 12) {
                    // System output channel
                    MixerChannelView(
                        title: "System",
                        icon: nil,
                        volume: $audio.systemVolume,
                        isMuted: $audio.systemMuted,
                        isSystem: true
                    )
                    .onChange(of: audio.systemVolume) { _, v in audio.setSystemVolume(v) }
                    .onChange(of: audio.systemMuted) { _, m in audio.setSystemMuted(m) }

                    if !audio.processes.isEmpty {
                        Divider()
                            .padding(.vertical, 16)
                    }

                    // Per-app channels
                    ForEach(Array(audio.processes.enumerated()), id: \.element.id) { idx, process in
                        MixerChannelView(
                            title: process.name,
                            icon: process.icon,
                            volume: volumeBinding(for: process.id),
                            isMuted: mutedBinding(for: process.id),
                            tapError: process.tapError,
                            tapDiag: process.tapDiag
                        )
                    }

                    if audio.processes.isEmpty {
                        emptyState
                    }
                }
                .padding(20)
            }
            .background(Color(nsColor: .underPageBackgroundColor))
        }
        .frame(minWidth: 320, minHeight: 360)
    }

    private var emptyState: some View {
        VStack(spacing: 8) {
            Image(systemName: "waveform.slash")
                .font(.system(size: 32))
                .foregroundStyle(.tertiary)
            Text("No active audio apps")
                .font(.callout)
                .foregroundStyle(.secondary)
        }
        .frame(width: 200, height: 200)
    }

    private func volumeBinding(for id: AudioObjectID) -> Binding<Float> {
        Binding(
            get: { audio.processes.first(where: { $0.id == id })?.volume ?? 1.0 },
            set: { audio.setVolume($0, for: id) }
        )
    }

    private func mutedBinding(for id: AudioObjectID) -> Binding<Bool> {
        Binding(
            get: { audio.processes.first(where: { $0.id == id })?.isMuted ?? false },
            set: { audio.setMuted($0, for: id) }
        )
    }
}
