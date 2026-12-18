import Combine
import Foundation

#if os(iOS)
import UIKit
import Darwin

/// Reads the system's "Now Playing" information (for example the Spotify app
/// playing in the background) through the private MediaRemote framework.
/// It only reads metadata and playback position for the read-only system
/// lyrics page; Coda's own playback is not involved.
@MainActor
final class SystemNowPlayingMonitor: ObservableObject {
    typealias GetNowPlayingInfoFn = @convention(c) (DispatchQueue, @escaping ([String: Any]) -> Void) -> Void

    @Published private(set) var loaded = false
    @Published private(set) var loadError = ""
    @Published private(set) var hasInfo = false
    @Published private(set) var title = ""
    @Published private(set) var artist = ""
    @Published private(set) var album = ""
    @Published private(set) var duration: TimeInterval = 0
    @Published private(set) var elapsed: TimeInterval = 0
    @Published private(set) var rate: Double = 0
    @Published private(set) var anchorTime: Date?
    @Published private(set) var fetchedAt = Date()
    @Published private(set) var artwork: UIImage?

    private var getNowPlayingInfo: GetNowPlayingInfoFn?
    private var timer: Timer?
    private var artworkKey = ""
    private var running = false

    var isPlaying: Bool { hasInfo && rate > 0.01 }
    var trackKey: String { hasInfo ? "\(title)|\(artist)|\(Int(duration.rounded()))" : "" }

    init() { loadFramework() }

    private func loadFramework() {
        let path = "/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote"
        guard let handle = dlopen(path, RTLD_NOW) else {
            var message = "unknown dlopen error"
            if let c = dlerror() { message = String(cString: c) }
            loadError = "MediaRemote 加载失败：\(message)"
            return
        }
        guard let symbol = dlsym(handle, "MRMediaRemoteGetNowPlayingInfo") else {
            loadError = "MediaRemote 缺少 MRMediaRemoteGetNowPlayingInfo"
            return
        }
        getNowPlayingInfo = unsafeBitCast(symbol, to: GetNowPlayingInfoFn.self)
        loaded = true
    }

    func start() {
        guard loaded else { return }
        if running { fetch(); return }
        running = true
        fetch()
        let timer = Timer(timeInterval: 0.5, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in self?.fetch() }
        }
        RunLoop.main.add(timer, forMode: .common)
        self.timer = timer
    }

    func stop() {
        running = false
        timer?.invalidate()
        timer = nil
    }

    /// Playback position at `date`, extrapolated from the system's own capture
    /// timestamp rather than from when our callback happened to run.
    func elapsed(at date: Date) -> TimeInterval {
        guard hasInfo else { return 0 }
        let anchor = anchorTime ?? fetchedAt
        let advanced = elapsed + rate * date.timeIntervalSince(anchor)
        if duration > 0 { return min(max(0, advanced), duration) }
        return max(0, advanced)
    }

    private func fetch() {
        guard let getNowPlayingInfo else { return }
        getNowPlayingInfo(DispatchQueue.main) { [weak self] info in
            Task { @MainActor [weak self] in
                self?.apply(info, at: Date())
            }
        }
    }

    private func apply(_ info: [String: Any], at now: Date) {
        guard !info.isEmpty else {
            if hasInfo {
                hasInfo = false
                title = ""
                artist = ""
                album = ""
                duration = 0
                elapsed = 0
                rate = 0
                anchorTime = nil
                artwork = nil
                artworkKey = ""
            }
            return
        }
        hasInfo = true
        title = info["kMRMediaRemoteNowPlayingInfoTitle"] as? String ?? ""
        artist = info["kMRMediaRemoteNowPlayingInfoArtist"] as? String ?? ""
        album = info["kMRMediaRemoteNowPlayingInfoAlbum"] as? String ?? ""
        duration = max(0, Self.number(info["kMRMediaRemoteNowPlayingInfoDuration"]))
        elapsed = max(0, Self.number(info["kMRMediaRemoteNowPlayingInfoElapsedTime"]))
        rate = Self.number(info["kMRMediaRemoteNowPlayingInfoPlaybackRate"])
        anchorTime = Self.dateValue(info["kMRMediaRemoteNowPlayingInfoTimestamp"])
        fetchedAt = now

        if let data = info["kMRMediaRemoteNowPlayingInfoArtworkData"] as? Data {
            let identifier = (info["kMRMediaRemoteNowPlayingInfoArtworkIdentifier"] as? String) ?? ""
            let key = identifier.isEmpty ? "\(data.count)" : identifier
            if key != artworkKey {
                artworkKey = key
                artwork = UIImage(data: data)
            }
        } else if !artworkKey.isEmpty {
            artworkKey = ""
            artwork = nil
        }
    }

    private static func number(_ value: Any?) -> Double {
        if let n = value as? NSNumber { return n.doubleValue }
        if let d = value as? Double { return d }
        return 0
    }

    /// kMRMediaRemoteNowPlayingInfoTimestamp is an NSDate (sometimes a string).
    private static func dateValue(_ value: Any?) -> Date? {
        if let date = value as? Date { return date }
        if let number = value as? NSNumber { return Date(timeIntervalSince1970: number.doubleValue) }
        guard let text = value as? String, !text.isEmpty else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.dateFormat = "yyyy-MM-dd HH:mm:ss Z"
        if let date = formatter.date(from: text) { return date }
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = iso.date(from: text) { return date }
        iso.formatOptions = [.withInternetDateTime]
        return iso.date(from: text)
    }
}
#endif
