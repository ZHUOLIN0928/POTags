import SwiftUI
import AVFoundation
import AppKit

/// 空格速览卡片内嵌视频自动播放组件（打开即自动播放，支持点击播停与静音切换）
struct QuickLookInlineVideoPlayer: View {
    let filePath: String
    let isSensitiveProtected: Bool
    let isPlaybackActive: Bool

    @ViewState private var player: AVPlayer?
    @ViewState private var endObserver: NSObjectProtocol?
    @ViewState private var isPlaying: Bool = false
    @ViewState private var isMuted: Bool = false

    var body: some View {
        ZStack {
            if let player {
                QuickLookAVLayerView(player: player)
                    .blur(radius: isSensitiveProtected ? 28 : 0)
            }

            if !isSensitiveProtected {
                VStack {
                    Spacer()
                    HStack(spacing: 10) {
                        Button {
                            togglePlayPause()
                        } label: {
                            Image(systemName: isPlaying ? "pause.fill" : "play.fill")
                                .font(POTagsTheme.iconSmall)
                                .foregroundStyle(.white)
                                .frame(width: 34, height: 34)
                        }
                        .buttonStyle(FloatingGlassControlButtonStyle(isCircle: true, size: 34))
                        .help(isPlaying ? "暂停" : "播放")

                        Button {
                            isMuted.toggle()
                            player?.isMuted = isMuted
                        } label: {
                            Image(systemName: isMuted ? "speaker.slash.fill" : "speaker.wave.2.fill")
                                .font(POTagsTheme.iconSmall)
                                .foregroundStyle(.white)
                                .frame(width: 34, height: 34)
                        }
                        .buttonStyle(FloatingGlassControlButtonStyle(isCircle: true, size: 34))
                        .help(isMuted ? "取消静音" : "静音")

                        Spacer()
                    }
                    .padding(12)
                }
            }
        }
        .onAppear { setupPlayer() }
        .onChange(of: filePath) { _, _ in
            teardownPlayer()
            setupPlayer()
        }
        .onChange(of: isPlaybackActive) { _, active in
            syncPlaybackForState(active: active, protected: isSensitiveProtected)
        }
        .onChange(of: isSensitiveProtected) { _, protected in
            syncPlaybackForState(active: isPlaybackActive, protected: protected)
        }
        .onDisappear { teardownPlayer() }
    }

    private func setupPlayer() {
        removeEndObserver()
        let url = URL(fileURLWithPath: filePath)
        let item = AVPlayerItem(url: url)
        let av = AVPlayer(playerItem: item)
        av.isMuted = isMuted
        av.actionAtItemEnd = .none
        endObserver = NotificationCenter.default.addObserver(
            forName: .AVPlayerItemDidPlayToEndTime,
            object: item,
            queue: .main
        ) { [weak av] _ in
            av?.seek(to: .zero)
            av?.play()
        }
        player = av
        if isPlaybackActive && !isSensitiveProtected {
            av.play()
            isPlaying = true
        } else {
            isPlaying = false
        }
    }

    private func syncPlaybackForState(active: Bool, protected: Bool) {
        guard let player else { return }
        if !active || protected {
            player.pause()
            isPlaying = false
        } else if !isPlaying {
            player.play()
            isPlaying = true
        }
    }

    private func togglePlayPause() {
        guard let player else { return }
        if isPlaying {
            player.pause()
            isPlaying = false
        } else if isPlaybackActive && !isSensitiveProtected {
            player.play()
            isPlaying = true
        }
    }

    private func removeEndObserver() {
        if let observer = endObserver {
            NotificationCenter.default.removeObserver(observer)
            endObserver = nil
        }
    }

    private func teardownPlayer() {
        removeEndObserver()
        player?.pause()
        player?.replaceCurrentItem(with: nil)
        player = nil
        isPlaying = false
    }
}

private struct QuickLookAVLayerView: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> HostView {
        let v = HostView()
        v.playerLayer.player = player
        return v
    }

    func updateNSView(_ nsView: HostView, context: Context) {
        if nsView.playerLayer.player !== player {
            nsView.playerLayer.player = player
        }
    }

    final class HostView: NSView {
        let playerLayer = AVPlayerLayer()

        override init(frame frameRect: NSRect) {
            super.init(frame: frameRect)
            wantsLayer = true
            layer?.backgroundColor = NSColor.black.cgColor
            playerLayer.videoGravity = .resizeAspect
            layer?.addSublayer(playerLayer)
        }

        required init?(coder: NSCoder) { fatalError() }

        override func layout() {
            super.layout()
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            playerLayer.frame = bounds
            CATransaction.commit()
        }
    }
}
