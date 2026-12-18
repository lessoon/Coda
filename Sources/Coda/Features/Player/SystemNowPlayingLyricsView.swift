import SwiftUI
import Foundation

#if os(iOS)
import UIKit

/// Read-only lyrics page that follows the system's Now Playing item (Spotify
/// playing in the background) through `SystemNowPlayingMonitor`. It never
/// touches Coda's own playback queue.
struct SystemNowPlayingLyricsView: View {
    @StateObject private var monitor = SystemNowPlayingMonitor()
    @ObservedObject private var settings = SettingsManager.shared
    @State private var lyrics: ExternalLyrics?
    @State private var lyricsError = ""
    @State private var lyricsLoading = false
    @State private var lyricsKey = ""
    @State private var offsetMs = 0
    @State private var reloadToken = 0

    var body: some View {
        Group {
            if !monitor.loaded {
                statusMessage(
                    title: "MediaRemote 不可用",
                    detail: monitor.loadError.isEmpty ? "无法加载系统媒体框架。" : monitor.loadError,
                    systemImage: "exclamationmark.triangle"
                )
            } else if !monitor.hasInfo {
                statusMessage(
                    title: "当前没有正在播放的歌曲",
                    detail: "在 Spotify App 里播放歌曲（可以后台播放），然后回到这里。此页只读取系统正在播放信息来显示同步歌词，不控制或播放音频。"
                        + (settings.mixWithOtherApps ? "" : "\n\n提示：请先在 设置 → 通用 里打开「允许与其他应用同时播放」，否则打开 Coda 会暂停 Spotify。"),
                    systemImage: "music.note"
                )
            } else {
                TimelineView(.periodic(from: .now, by: 0.1)) { context in
                    let rawElapsed = monitor.elapsed(at: context.date)
                    let lyricElapsed = rawElapsed + Double(offsetMs) / 1000
                    playerContent(rawElapsed: rawElapsed, lyricElapsed: lyricElapsed)
                }
            }
        }
        .navigationTitle("系统播放歌词")
        .navigationBarTitleDisplayMode(.inline)
        .onAppear { monitor.start() }
        .onDisappear { monitor.stop() }
        .task(id: "\(monitor.trackKey)|\(reloadToken)") { await loadLyrics() }
    }

    // MARK: - Content

    private func statusMessage(title: String, detail: String, systemImage: String) -> some View {
        VStack(spacing: 12) {
            Image(systemName: systemImage).font(.system(size: 40)).foregroundStyle(.secondary)
            Text(title).font(.headline)
            Text(detail).font(.subheadline).foregroundStyle(.secondary).multilineTextAlignment(.center)
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func playerContent(rawElapsed: TimeInterval, lyricElapsed: TimeInterval) -> some View {
        let lines = lyrics?.lines ?? []
        let activeIndex = Self.activeLineIndex(in: lines, at: lyricElapsed)
        return VStack(spacing: 0) {
            headerCard(elapsed: rawElapsed)
            Divider().padding(.horizontal, 16)
            infoBar()
            offsetBar()
            lyricsScroll(lines: lines, activeIndex: activeIndex)
        }
    }

    private func headerCard(elapsed: TimeInterval) -> some View {
        HStack(alignment: .center, spacing: 12) {
            artworkView
            VStack(alignment: .leading, spacing: 4) {
                Text(monitor.title.isEmpty ? "未知歌曲" : monitor.title)
                    .font(.headline).lineLimit(1)
                Text(monitor.artist.isEmpty ? "未知歌手" : monitor.artist)
                    .font(.subheadline).foregroundStyle(.secondary).lineLimit(1)
                if !monitor.album.isEmpty {
                    Text(monitor.album).font(.caption).foregroundStyle(.secondary).lineLimit(1)
                }
                progressBar(elapsed: elapsed).padding(.top, 4)
                HStack {
                    Text(Self.formatTime(elapsed)).font(.caption2).monospacedDigit().foregroundStyle(.secondary)
                    Spacer()
                    Text(Self.formatTime(monitor.duration)).font(.caption2).monospacedDigit().foregroundStyle(.secondary)
                }
            }
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 12)
    }

    @ViewBuilder private var artworkView: some View {
        Group {
            if let image = monitor.artwork {
                Image(uiImage: image).resizable().scaledToFill()
            } else {
                ZStack {
                    Color(.secondarySystemFill)
                    Image(systemName: "music.note").font(.title2).foregroundStyle(.secondary)
                }
            }
        }
        .frame(width: 64, height: 64)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private func progressBar(elapsed: TimeInterval) -> some View {
        let fraction: CGFloat = monitor.duration > 0 ? CGFloat(min(1, max(0, elapsed / monitor.duration))) : 0
        return GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(Color(.systemFill))
                Capsule().fill(Theme.accent).frame(width: max(0, geometry.size.width * fraction))
            }
        }
        .frame(height: 4)
    }

    private func infoBar() -> some View {
        HStack(spacing: 6) {
            if let lyrics {
                if lyrics.instrumental && lyrics.lines.isEmpty {
                    Text("纯音乐 · \(lyrics.matchedTitle) — \(lyrics.matchedArtist)")
                } else {
                    Text("LRCLIB：\(lyrics.matchedTitle) — \(lyrics.matchedArtist)"
                        + (lyrics.durationDiff > 0.05 ? String(format: "（时长差 %.1fs）", lyrics.durationDiff) : ""))
                }
            } else if lyricsLoading {
                ProgressView().controlSize(.small)
                Text("正在查找歌词…")
            } else if !lyricsError.isEmpty {
                Text(lyricsError)
            } else {
                Text("等待歌词…")
            }
            Spacer(minLength: 0)
        }
        .font(.caption2)
        .foregroundStyle(.secondary)
        .padding(.horizontal, 16)
        .padding(.top, 6)
    }

    private func offsetBar() -> some View {
        HStack(spacing: 8) {
            Button("歌词 -0.5s") { offsetMs -= 500 }
            Button("歌词 +0.5s") { offsetMs += 500 }
            Button("归零") { offsetMs = 0 }
            Spacer(minLength: 0)
            Text(String(format: "%+.1fs", Double(offsetMs) / 1000))
                .monospacedDigit()
        }
        .font(.caption)
        .buttonStyle(.bordered)
        .controlSize(.mini)
        .padding(.horizontal, 16)
        .padding(.vertical, 6)
    }

    private func lyricsScroll(lines: [ExternalLyricsLine], activeIndex: Int?) -> some View {
        ScrollViewReader { proxy in
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 0) {
                    if let lyrics {
                        if !lyrics.lines.isEmpty {
                            ForEach(lyrics.lines) { line in
                                lyricRow(line: line, active: line.id == activeIndex)
                            }
                        } else if !lyrics.plain.isEmpty {
                            Text(lyrics.plain)
                                .font(.body)
                                .foregroundStyle(.secondary)
                                .textSelection(.enabled)
                                .frame(maxWidth: .infinity, alignment: .leading)
                                .padding(.top, 12)
                        } else {
                            Text(lyrics.instrumental ? "纯音乐，无歌词" : "这首歌没有同步歌词")
                                .font(.subheadline)
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .center)
                                .padding(.top, 40)
                        }
                    } else if lyricsLoading {
                        HStack {
                            Spacer()
                            ProgressView("正在查找歌词…")
                            Spacer()
                        }
                        .padding(.top, 40)
                    } else if !lyricsError.isEmpty {
                        VStack(spacing: 10) {
                            Text(lyricsError).font(.subheadline).foregroundStyle(.secondary)
                            Button("重新搜索歌词") { reloadToken += 1 }
                                .buttonStyle(.bordered)
                        }
                        .frame(maxWidth: .infinity)
                        .padding(.top, 40)
                    }
                    Color.clear.frame(height: 160)
                }
                .padding(.horizontal, 16)
                .padding(.top, 8)
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .onChange(of: activeIndex) { index in
                guard let index, index >= 0, index < lines.count else { return }
                withAnimation(.easeInOut(duration: 0.25)) {
                    proxy.scrollTo(index, anchor: .center)
                }
            }
        }
    }

    private func lyricRow(line: ExternalLyricsLine, active: Bool) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 10) {
            Text(Self.formatTime(line.time))
                .font(.caption2).monospacedDigit()
                .foregroundStyle(.tertiary)
                .frame(width: 40, alignment: .trailing)
            Text(line.text)
                .font(active ? .title3.weight(.bold) : .body)
                .foregroundStyle(active ? Color.primary : Color.secondary)
                .frame(maxWidth: .infinity, alignment: .leading)
                .fixedSize(horizontal: false, vertical: true)
        }
        .padding(.vertical, active ? 9 : 6)
        .animation(.easeOut(duration: 0.15), value: active)
    }

    // MARK: - Lyrics

    @MainActor
    private func loadLyrics() async {
        let key = monitor.trackKey
        guard !key.isEmpty else {
            lyrics = nil
            lyricsError = ""
            lyricsLoading = false
            lyricsKey = ""
            offsetMs = 0
            return
        }
        if lyricsKey != key { offsetMs = 0 }
        lyricsKey = key
        lyrics = nil
        lyricsError = ""
        lyricsLoading = true
        let title = monitor.title
        let artist = monitor.artist
        let album = monitor.album
        let duration = monitor.duration
        do {
            let found = try await LRCLIBLyrics.search(title: title, artist: artist, album: album, duration: duration)
            guard !Task.isCancelled, lyricsKey == key else { return }
            lyrics = found
            lyricsLoading = false
            if found == nil { lyricsError = "LRCLIB 未找到这首歌的同步歌词" }
        } catch is CancellationError {
            // A new track replaced this request.
        } catch {
            guard lyricsKey == key else { return }
            lyricsLoading = false
            lyricsError = "歌词加载失败：\(error.localizedDescription)"
        }
    }

    private static func activeLineIndex(in lines: [ExternalLyricsLine], at time: TimeInterval) -> Int? {
        guard !lines.isEmpty else { return nil }
        var found: Int?
        for (index, line) in lines.enumerated() {
            if line.time <= time { found = index } else { break }
        }
        return found
    }

    private static func formatTime(_ seconds: TimeInterval) -> String {
        let total = max(0, seconds)
        return String(format: "%d:%02d", Int(total) / 60, Int(total) % 60)
    }
}

// MARK: - LRCLIB

struct ExternalLyricsLine: Identifiable, Hashable {
    let id: Int
    let time: TimeInterval
    let text: String
}

struct ExternalLyrics: Equatable {
    let lines: [ExternalLyricsLine]
    let plain: String
    let instrumental: Bool
    let matchedTitle: String
    let matchedArtist: String
    let durationDiff: Double
}

enum LRCLIBLyrics {
    private struct Candidate: Decodable {
        let trackName: String
        let artistName: String
        let albumName: String?
        let duration: Double?
        let instrumental: Bool?
        let syncedLyrics: String?
        let plainLyrics: String?
    }

    private enum Failure: LocalizedError {
        case badResponse
        var errorDescription: String? {
            switch self {
            case .badResponse: return "LRCLIB 返回异常"
            }
        }
    }

    static func search(title: String, artist: String, album: String, duration: TimeInterval) async throws -> ExternalLyrics? {
        let cleanTitle = title.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !cleanTitle.isEmpty else { return nil }
        let primaryArtist = artist.components(separatedBy: " / ").first?
            .trimmingCharacters(in: .whitespacesAndNewlines) ?? artist
        var components = URLComponents(string: "https://lrclib.net/api/search")!
        var query = [URLQueryItem(name: "track_name", value: cleanTitle)]
        if !primaryArtist.isEmpty { query.append(URLQueryItem(name: "artist_name", value: primaryArtist)) }
        components.queryItems = query
        guard let url = components.url else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpShouldHandleCookies = false
        request.setValue("Coda/1.0", forHTTPHeaderField: "User-Agent")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await URLSession.shared.data(for: request)
        guard let http = response as? HTTPURLResponse else { throw Failure.badResponse }
        if http.statusCode == 404 { return nil }
        guard (200..<300).contains(http.statusCode) else { throw Failure.badResponse }
        let candidates = try JSONDecoder().decode([Candidate].self, from: data)
        guard !candidates.isEmpty else { return nil }

        let scored = candidates.map { candidate -> (candidate: Candidate, score: Double) in
            let synced = !(candidate.syncedLyrics ?? "").trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            var score = 0.0
            if synced { score += 100 }
            if candidate.instrumental == true { score += 20 }
            score += similarity(candidate.trackName, cleanTitle) * 30
            score += similarity(candidate.artistName, primaryArtist) * 25
            if !album.isEmpty {
                score += similarity(candidate.albumName ?? "", album) * 10
            }
            if let other = candidate.duration, other > 0, duration > 0 {
                let diff = abs(other - duration)
                if diff <= 2 { score += 30 } else if diff <= 5 { score += 20 } else if diff <= 12 { score += 10 }
            }
            return (candidate, score)
        }
        guard let best = scored.max(by: { $0.score < $1.score })?.candidate else { return nil }
        let syncedText = (best.syncedLyrics ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let plain = (best.plainLyrics ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        let lines = syncedText.isEmpty ? [] : parseLRC(syncedText)
        guard !lines.isEmpty || !plain.isEmpty || best.instrumental == true else { return nil }
        let diff: Double = {
            guard let other = best.duration, other > 0, duration > 0 else { return 0 }
            return abs(other - duration)
        }()
        return ExternalLyrics(
            lines: lines,
            plain: lines.isEmpty ? plain : "",
            instrumental: best.instrumental == true || (lines.isEmpty && plain.isEmpty),
            matchedTitle: best.trackName,
            matchedArtist: best.artistName,
            durationDiff: diff
        )
    }

    static func normalize(_ text: String) -> String {
        var value = text.lowercased()
        value = value.replacingOccurrences(of: #"\s*[\(（\[【].*?[\)）\]】]\s*"#, with: " ", options: .regularExpression)
        value = value.replacingOccurrences(of: #"\b(feat|ft|featuring|with)\b\.?.*$"#, with: " ", options: .regularExpression)
        value = value.replacingOccurrences(of: #"[^\p{L}\p{N}]+"#, with: " ", options: .regularExpression)
        value = value.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression)
        return value.trimmingCharacters(in: .whitespaces)
    }

    static func similarity(_ a: String, _ b: String) -> Double {
        let x = normalize(a)
        let y = normalize(b)
        guard !x.isEmpty, !y.isEmpty else { return 0 }
        if x == y { return 1 }
        if x.contains(y) || y.contains(x) { return 0.85 }
        let xs = Set(x.split(separator: " "))
        let ys = Set(y.split(separator: " "))
        guard !xs.isEmpty, !ys.isEmpty else { return 0 }
        return Double(xs.intersection(ys).count) / Double(max(xs.count, ys.count))
    }

    static func parseLRC(_ raw: String) -> [ExternalLyricsLine] {
        guard let tag = try? NSRegularExpression(pattern: #"\[(\d{1,3}):(\d{1,2})(?:[.:](\d{1,3}))?\]"#) else { return [] }
        var parsed: [(time: TimeInterval, text: String)] = []
        for line in raw.components(separatedBy: .newlines) {
            let ns = line as NSString
            let range = NSRange(location: 0, length: ns.length)
            let matches = tag.matches(in: line, options: [], range: range)
            guard !matches.isEmpty else { continue }
            let text = tag.stringByReplacingMatches(in: line, options: [], range: range, withTemplate: "")
                .trimmingCharacters(in: .whitespacesAndNewlines)
            guard !text.isEmpty else { continue }
            for match in matches {
                let minutes = Double(ns.substring(with: match.range(at: 1))) ?? 0
                let seconds = Double(ns.substring(with: match.range(at: 2))) ?? 0
                var fraction = 0.0
                if match.range(at: 3).location != NSNotFound {
                    let digits = ns.substring(with: match.range(at: 3))
                    if let value = Double(digits) { fraction = value / pow(10, Double(digits.count)) }
                }
                parsed.append((minutes * 60 + seconds + fraction, text))
            }
        }
        parsed.sort { $0.time < $1.time }
        return parsed.enumerated().map {
            ExternalLyricsLine(id: $0.offset, time: $0.element.time, text: $0.element.text)
        }
    }
}
#else
struct SystemNowPlayingLyricsView: View {
    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: "music.note").font(.largeTitle).foregroundStyle(.secondary)
            Text("「系统播放歌词」仅 iPhone / iPad 可用").foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .navigationTitle("系统播放歌词")
    }
}
#endif
