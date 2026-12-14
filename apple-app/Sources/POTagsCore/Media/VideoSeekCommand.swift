/// 视频时间轴点击跳转指令（从检视器直达 LightboxVideoPlayerView）
public struct VideoSeekCommand: Equatable, Sendable {
    public let nonce: Int
    public let assetId: String
    public let targetSeconds: Double
    public let autoPlay: Bool

    public init(nonce: Int = 0, assetId: String = "", targetSeconds: Double = 0, autoPlay: Bool = true) {
        self.nonce = nonce
        self.assetId = assetId
        self.targetSeconds = targetSeconds
        self.autoPlay = autoPlay
    }

    /// A closed or replaced player must not replay a pending jump. Keep the nonce
    /// so a late view cannot consume a later request for the very same time.
    public mutating func cancel() {
        self = VideoSeekCommand(nonce: nonce)
    }

    public mutating func consume(
        observed: VideoSeekCommand,
        for assetId: String,
        allowAutoPlay: Bool
    ) -> VideoSeekCommand? {
        guard !assetId.isEmpty, self.assetId == assetId, self == observed else { return nil }
        let result = VideoSeekCommand(
            nonce: nonce, assetId: assetId, targetSeconds: targetSeconds,
            autoPlay: autoPlay && allowAutoPlay
        )
        cancel()
        return result
    }
}
