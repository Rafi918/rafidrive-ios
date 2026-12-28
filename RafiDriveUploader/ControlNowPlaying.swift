import Foundation
import MediaPlayer

/// Lock Screen / AirPods controls while continuous listening is on.
/// No Action button on this phone, and no paid Now Playing
/// entitlement is required for an active audio session.
@MainActor
final class ControlNowPlaying {
    static let shared = ControlNowPlaying()

    private var active = false
    var onPlay: (() -> Void)?
    var onPause: (() -> Void)?
    var onToggle: (() -> Void)?
    var onStop: (() -> Void)?
    private var playTarget: Any?
    private var pauseTarget: Any?
    private var toggleTarget: Any?
    private var stopTarget: Any?

    private init() {}

    func activate() {
        guard !active else {
            publish()
            return
        }
        active = true
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.isEnabled = true
        center.pauseCommand.isEnabled = true
        center.togglePlayPauseCommand.isEnabled = true
        center.stopCommand.isEnabled = true
        playTarget = center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.onPlay?() }
            return .success
        }
        pauseTarget = center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.onPause?() }
            return .success
        }
        toggleTarget = center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.onToggle?() }
            return .success
        }
        stopTarget = center.stopCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.onStop?() }
            return .success
        }
        publish()
    }

    func deactivate() {
        guard active else { return }
        active = false
        let center = MPRemoteCommandCenter.shared()
        if let playTarget { center.playCommand.removeTarget(playTarget) }
        if let pauseTarget { center.pauseCommand.removeTarget(pauseTarget) }
        if let toggleTarget { center.togglePlayPauseCommand.removeTarget(toggleTarget) }
        if let stopTarget { center.stopCommand.removeTarget(stopTarget) }
        playTarget = nil
        pauseTarget = nil
        toggleTarget = nil
        stopTarget = nil
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        onPlay = nil
        onPause = nil
        onToggle = nil
        onStop = nil
    }

    func publish(listening: Bool = true, status: String? = nil) {
        guard active else { return }
        let title: String
        if let status, !status.isEmpty {
            title = status
        } else {
            title = listening ? "يستمع…" : "تحكم — متوقف"
        }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: title,
            MPMediaItemPropertyArtist: "RafiDrive",
            MPNowPlayingInfoPropertyIsLiveStream: true,
            MPNowPlayingInfoPropertyPlaybackRate: listening ? 1.0 : 0.0,
        ]
    }
}
