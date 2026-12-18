import Combine
import Foundation

#if os(iOS)
import UIKit
import Darwin

/// One MediaRemote sample: what the system is playing and where.
struct SystemNowPlayingSnapshot {
    var title: String
    var artist: String
    var album: String
    var duration: TimeInterval
    var elapsedAtAnchor: TimeInterval
    var rate: Double
    var anchorTime: Date?
    var deliveredAt: Date
    var identity: String
    var artwork: UIImage?

    var isPlaying: Bool { rate > 0.01 }

    /// Position at `date`, extrapolated from the system's capture timestamp.
    func elapsed(at date: Date) -> TimeInterval {
        let anchor = anchorTime ?? deliveredAt
        let value = elapsedAtAnchor + rate * date.timeIntervalSince(anchor)
        if duration > 0 { return min(max(0, value), duration) }
        return max(0, value)
    }
}

extension Track {
    /// A synthetic track standing for the system's Now Playing item. It has no
    /// platform song: Coda only displays it in the player and its lyrics.
    init(systemTitle: String, artist: String, album: String, durationMS: Int, id: Int) {
        self.id = id
        self.name = systemTitle
        self.platformSong = nil
        self.artists = artist.isEmpty ? [] : [ArtistRef(id: 0, name: artist)]
        self.album = AlbumRef(id: 0, name: album, picUrl: nil)
        self.durationMS = durationMS
        self.alias = []
        self.transNames = []
        self.fee = 0
        self.mvID = 0
        self.trackNo = 0
        self.disc = nil
        self.noCopyright = false
        self.isCloud = false
        self.embeddedPrivilege = nil
    }
}

/// Reads the system's "Now Playing" information (for example the Spotify app
/// playing in the background) through the private MediaRemote framework.
/// It only reads metadata and playback position for the player's mirrored
/// system-playback mode; Coda's own audio playback is not involved.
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
    @Published private(set) var identity = ""

    /// Called after every sample; nil when the system reports no Now Playing item.
    var onUpdate: ((SystemNowPlayingSnapshot?) -> Void)?

    private var getNowPlayingInfo: GetNowPlayingInfoFn?
    private var timer: Timer?
    private var artworkKey = ""
    private var running = false

    var isPlaying: Bool { hasInfo && rate > 0.01 }
    var trackKey: String { hasInfo ? "\(identity)|\(title)|\(artist)|\(Int(duration.rounded()))" : "" }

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

    /// Asks for a fresh sample now (for example right after sending a command).
    func refresh() { fetch() }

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
                identity = ""
            }
            onUpdate?(nil)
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

        let contentIdentifier = info["kMRMediaRemoteNowPlayingInfoContentItemIdentifier"] as? String
            ?? info["kMRMediaRemoteNowPlayingInfoExternalContentIdentifier"] as? String
        if let contentIdentifier, !contentIdentifier.isEmpty {
            identity = contentIdentifier
        } else if let unique = info["kMRMediaRemoteNowPlayingInfoUniqueIdentifier"] {
            identity = "uid:\(unique)"
        } else {
            identity = "\(title)|\(artist)|\(Int(duration.rounded()))"
        }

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

        onUpdate?(SystemNowPlayingSnapshot(
            title: title, artist: artist, album: album, duration: duration,
            elapsedAtAnchor: elapsed, rate: rate, anchorTime: anchorTime, deliveredAt: now,
            identity: identity, artwork: artwork
        ))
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

/// Sends transport commands to the system's Now Playing app (for example
/// Spotify) so the player's mirrored controls keep working. MediaRemote's
/// command API is private, like the info reader above.
enum SystemMediaRemote {
    private typealias SendCommandFn = @convention(c) (Int32, UnsafeMutableRawPointer?) -> Bool
    private typealias SetElapsedTimeFn = @convention(c) (Double) -> Void

    private static let handle: UnsafeMutableRawPointer? = dlopen(
        "/System/Library/PrivateFrameworks/MediaRemote.framework/MediaRemote", RTLD_NOW)
    private static let sendCommand: SendCommandFn? = {
        guard let handle, let symbol = dlsym(handle, "MRMediaRemoteSendCommand") else { return nil }
        return unsafeBitCast(symbol, to: SendCommandFn.self)
    }()
    private static let setElapsed: SetElapsedTimeFn? = {
        guard let handle, let symbol = dlsym(handle, "MRMediaRemoteSetElapsedTime") else { return nil }
        return unsafeBitCast(symbol, to: SetElapsedTimeFn.self)
    }()

    @discardableResult
    static func send(_ command: Int32) -> Bool {
        sendCommand?(command, nil) ?? false
    }

    static func setElapsedTime(_ seconds: TimeInterval) {
        setElapsed?(max(0, seconds))
    }
}
#endif
