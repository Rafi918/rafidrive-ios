import Foundation
import MediaPlayer

/// Lock Screen / AirPods controls while continuous listening is on.
/// No Action button on this phone, and no paid Now Playing
/// entitlement is required for an active audio session.
@MainActor
final class ControlNowPlaying {
    static let shared = ControlNowPlaying()

    private var active = false
    var onToggle: (() -> Void)?
    var onStop: (() -> Void)?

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
        center.playCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.onToggle?() }
            return .success
        }
        center.pauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.onToggle?() }
            return .success
        }
        center.togglePlayPauseCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.onToggle?() }
            return .success
        }
        center.stopCommand.addTarget { [weak self] _ in
            Task { @MainActor in self?.onStop?() }
            return .success
        }
        publish()
    }

    func deactivate() {
        guard active else { return }
        active = false
        let center = MPRemoteCommandCenter.shared()
        center.playCommand.removeTarget(nil)
        center.pauseCommand.removeTarget(nil)
        center.togglePlayPauseCommand.removeTarget(nil)
        center.stopCommand.removeTarget(nil)
        MPNowPlayingInfoCenter.default().nowPlayingInfo = nil
        onToggle = nil
        onStop = nil
    }

    func publish(listening: Bool = true) {
        guard active else { return }
        MPNowPlayingInfoCenter.default().nowPlayingInfo = [
            MPMediaItemPropertyTitle: listening ? "تحكم — يسمعك" : "تحكم — متوقف",
            MPMediaItemPropertyArtist: "RafiDrive",
            MPNowPlayingInfoPropertyIsLiveStream: true,
        ]
    }
}
