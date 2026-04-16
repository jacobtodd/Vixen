import SwiftUI
import AppKit

struct MixerChannelView: View {
    let title: String
    let icon: NSImage?
    @Binding var volume: Float
    @Binding var isMuted: Bool
    var isSystem: Bool = false
    var tapError: String? = nil
    var tapDiag:  String? = nil

    var body: some View {
        VStack(spacing: 8) {
            // App icon
            Group {
                if let icon {
                    Image(nsImage: icon)
                        .resizable()
                        .interpolation(.high)
                        .antialiased(true)
                } else {
                    Image(systemName: isSystem ? "speaker.wave.3.fill" : "app.dashed")
                        .resizable()
                        .foregroundStyle(.secondary)
                }
            }
            .frame(width: 40, height: 40)

            // App name
            Text(title)
                .font(.caption)
                .lineLimit(2)
                .multilineTextAlignment(.center)
                .frame(width: 72)

            // Diagnostic overlay
            if let diag = tapDiag {
                Text(diag)
                    .font(.system(size: 9, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .multilineTextAlignment(.leading)
                    .lineLimit(nil)
                    .fixedSize(horizontal: false, vertical: true)
                    .frame(width: 84, alignment: .leading)
            }

            // Tap error badge — hover for full message, click to copy
            if let err = tapError {
                Image(systemName: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .font(.system(size: 14))
                    .help("Tap error (click to copy): \(err)")
                    .onTapGesture {
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(err, forType: .string)
                    }
            }

            Spacer()

            // Volume percentage
            Text(isMuted ? "Muted" : "\(Int(volume * 100))%")
                .font(.caption2)
                .monospacedDigit()
                .foregroundStyle(isMuted ? .red : .secondary)

            // Vertical slider
            VerticalSlider(value: $volume, isDisabled: isMuted)
                .frame(width: 28, height: 160)

            // Mute button
            Button {
                isMuted.toggle()
            } label: {
                Image(systemName: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                    .foregroundStyle(isMuted ? .red : .primary)
                    .frame(width: 24, height: 24)
            }
            .buttonStyle(.plain)
            .help(isMuted ? "Unmute" : "Mute")
        }
        .padding(.vertical, 16)
        .padding(.horizontal, 8)
        .frame(width: 100)
        .background {
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(isSystem
                      ? Color.accentColor.opacity(0.08)
                      : Color(nsColor: .windowBackgroundColor).opacity(0.6))
                .strokeBorder(Color.primary.opacity(0.06), lineWidth: 1)
        }
    }
}

// MARK: - Vertical Slider

struct VerticalSlider: View {
    @Binding var value: Float
    var isDisabled: Bool

    private let trackWidth: CGFloat = 6
    private let thumbSize: CGFloat = 18

    var body: some View {
        GeometryReader { geo in
            let height = geo.size.height
            let usable = height - thumbSize
            let thumbY = usable * CGFloat(1 - value)

            ZStack(alignment: .top) {
                // Track background
                Capsule()
                    .fill(Color.primary.opacity(0.1))
                    .frame(width: trackWidth)
                    .frame(maxWidth: .infinity)

                // Filled track
                Capsule()
                    .fill(isDisabled ? Color.secondary : Color.accentColor)
                    .frame(width: trackWidth, height: max(0, usable - thumbY + thumbSize / 2))
                    .frame(maxWidth: .infinity)
                    .offset(y: thumbY + thumbSize / 2)

                // Thumb
                Circle()
                    .fill(Color.white)
                    .shadow(color: .black.opacity(0.25), radius: 2, y: 1)
                    .frame(width: thumbSize, height: thumbSize)
                    .offset(y: thumbY)
                    .gesture(
                        DragGesture(minimumDistance: 0)
                            .onChanged { drag in
                                guard !isDisabled else { return }
                                let newVal = Float(1 - (drag.location.y / usable))
                                value = min(1, max(0, newVal))
                            }
                    )
            }
        }
        .frame(maxWidth: .infinity)
    }
}
