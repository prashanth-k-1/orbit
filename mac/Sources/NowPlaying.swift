import Foundation
import AppKit
import MediaPlayer

/// The phone's music / podcast / video in the Mac's Now Playing (Control Center, the menu bar's
/// Now Playing and the media keys). Play/pause, next, previous and seeking go back to the phone.
/// Hidden in Private mode.
@MainActor
final class PhoneNowPlaying {
    static let shared = PhoneNowPlaying()

    private var commandsReady = false
    private var info: [String: Any] = [:]
    private(set) var active = false

    /// "media" message from the phone.
    func handle(_ m: [String: Any]) {
        guard m["active"] as? Bool == true, !PrivateMode.shared.on else { clear(); return }
        setUpCommands()
        let center = MPNowPlayingInfoCenter.default()
        let title = m["title"] as? String ?? ""
        let changedTrack = (info[MPMediaItemPropertyTitle] as? String) != title
        if changedTrack { info = [:] }
        info[MPMediaItemPropertyTitle] = title
        info[MPMediaItemPropertyArtist] = (m["artist"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? (m["app"] as? String ?? "Phone")
        info[MPMediaItemPropertyAlbumTitle] = m["album"] as? String ?? ""
        let dur = (m["dur"] as? NSNumber)?.doubleValue ?? 0
        if dur > 0 { info[MPMediaItemPropertyPlaybackDuration] = dur / 1000 }
        info[MPNowPlayingInfoPropertyElapsedPlaybackTime] = ((m["pos"] as? NSNumber)?.doubleValue ?? 0) / 1000
        let playing = m["playing"] as? Bool ?? false
        info[MPNowPlayingInfoPropertyPlaybackRate] = playing ? ((m["speed"] as? NSNumber)?.doubleValue ?? 1) : 0
        if let art = m["art"] as? String, let data = Data(base64Encoded: art), let image = NSImage(data: data) {
            info[MPMediaItemPropertyArtwork] = MPMediaItemArtwork(boundsSize: image.size) { _ in image }
        }
        center.nowPlayingInfo = info
        center.playbackState = playing ? .playing : .paused
        if !active || changedTrack { Diag.log("now playing from phone: \(playing ? "playing" : "paused")") }
        active = true
    }

    /// Link gone or Private mode on: remove the phone from Now Playing.
    func clear() {
        guard active else { return }
        active = false
        info = [:]
        let center = MPNowPlayingInfoCenter.default()
        center.nowPlayingInfo = nil
        center.playbackState = .stopped
        Diag.log("now playing from phone: cleared")
    }

    private func setUpCommands() {
        guard !commandsReady else { return }
        commandsReady = true
        let c = MPRemoteCommandCenter.shared()
        func on(_ command: MPRemoteCommand, _ name: String) {
            command.isEnabled = true
            command.addTarget { _ in
                Task { @MainActor in PhoneNowPlaying.shared.send(name) }
                return .success
            }
        }
        on(c.playCommand, "play")
        on(c.pauseCommand, "pause")
        on(c.togglePlayPauseCommand, "toggle")
        on(c.nextTrackCommand, "next")
        on(c.previousTrackCommand, "prev")
        c.changePlaybackPositionCommand.isEnabled = true
        c.changePlaybackPositionCommand.addTarget { event in
            guard let e = event as? MPChangePlaybackPositionCommandEvent else { return .commandFailed }
            let ms = Int(e.positionTime * 1000)
            Task { @MainActor in PhoneNowPlaying.shared.send("seek", pos: ms) }
            return .success
        }
    }

    private func send(_ cmd: String, pos: Int = 0) {
        guard active, LinkServer.shared.status == .connected else { return }
        Diag.log("media key → phone: \(cmd)")
        LinkServer.shared.send(["t": "media_cmd", "cmd": cmd, "pos": pos])
    }
}
