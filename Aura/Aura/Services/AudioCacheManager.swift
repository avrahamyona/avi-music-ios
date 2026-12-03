import Foundation
import AVFoundation
import CryptoKit
import UniformTypeIdentifiers

/// Manages audio stream caching using AVAssetResourceLoaderDelegate.
/// Intercepts requests using a custom URL scheme, serves from disk cache when available,
/// otherwise downloads from the real server URL and writes to cache.
final class AudioCacheManager: NSObject, AVAssetResourceLoaderDelegate, @unchecked Sendable {
    static let shared = AudioCacheManager()

    private let cacheScheme = "musika-cache"
    private let delegateQueue = DispatchQueue(label: "com.aura.musika.audiocache", qos: .userInitiated)
    private var activeTasks: [String: URLSessionDataTask] = [:]
    private let lock = NSLock()

    private let metadataCacheKey = "musika_cached_audio_metadata"
    private var cachedMetadata: [String: Song] = [:]

    private func persistMetadata(_ snapshot: [String: Song]) {
        DispatchQueue.global(qos: .utility).async { [metadataCacheKey] in
            if let data = try? JSONEncoder().encode(snapshot) {
                UserDefaults.standard.set(data, forKey: metadataCacheKey)
            }
        }
    }

    override init() {
        super.init()
        if let data = UserDefaults.standard.data(forKey: metadataCacheKey),
           let dict = try? JSONDecoder().decode([String: Song].self, from: data) {
            cachedMetadata = dict
        }
        migrateCacheIfNeeded()
    }

    /// One-time migration: clear cache that may contain OGG files (iOS can't play OGG).
    /// Now that we request format=mp3, new downloads will be in a playable format.
    private func migrateCacheIfNeeded() {
        let key = "audioCacheVersion"
        if UserDefaults.standard.integer(forKey: key) < 6 {
            clearCache()
            UserDefaults.standard.set(6, forKey: key)
            AppLogger.shared.log("🔄 Audio cache cleared (purge poisoned entries)")
        }
    }

    private var cacheDirectory: URL {
        let caches = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
        let dir = caches.appendingPathComponent("musika_audio")
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        return dir
    }

    // MARK: - Public API

    func saveMetadata(_ song: Song) {
        lock.lock()
        cachedMetadata[song.id] = song
        let snapshot = cachedMetadata
        lock.unlock()
        persistMetadata(snapshot)
    }

    /// Persist the song's album artwork to the permanent offline store so the cached
    /// song's album shows cover art in offline mode (without waiting for the next launch).
    private func persistOfflineArtwork(for songId: String) {
        lock.lock()
        let coverArt = cachedMetadata[songId]?.coverArt
        lock.unlock()
        guard let coverArt, let server = ServerManager.shared.currentServer else { return }
        Task.detached(priority: .utility) {
            await ArtworkCache.shared.cacheOfflineArtwork(forCoverArt: coverArt, server: server)
        }
    }

    /// Returns a list of cached songs that are currently on disk
    func getCachedSongs() -> [Song] {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(atPath: cacheDirectory.path)) ?? []
        let audioFiles = files.filter { $0.hasSuffix(".audio") }
        
        lock.lock()
        let dict = cachedMetadata
        lock.unlock()
        
        var cachedSongs: [Song] = []
        for (id, song) in dict {
            if audioFiles.contains(where: { $0.hasPrefix(id + "_") }) {
                cachedSongs.append(song)
            }
        }
        
        return cachedSongs.sorted { $0.title < $1.title }
    }

    /// True when this song's audio sits in the stream cache on disk, resolving
    /// bitRate/transcoding exactly the way `playerItem(songId:...)` does.
    func hasCachedAudio(for song: Song, bitRate: Int?) -> Bool {
        let transcoded = shouldTranscodeStream(songSuffix: song.suffix, songContentType: song.contentType)
        return isCached(songId: song.id, bitRate: bitRate, transcoded: transcoded)
    }

    /// Create an AVPlayerItem. Cached files are served via resource loader delegate.
    /// Non-cached files use the real URL directly for instant progressive playback,
    /// with a background download to populate the cache.
    func playerItem(songId: String, server: ServerConfig, bitRate: Int?, songSuffix: String? = nil, songContentType: String? = nil) -> AVPlayerItem {
        // Avi Music: stream straight from YouTube, nothing stored.
        if AviEngine.isAvi(server) { return AviEngine.item(id: songId) }
        // Check for offline download first (these have proper file extensions)
        if let localURL = DownloadManager.shared.localURL(for: songId) {
            AppLogger.shared.log("📀 Playing from download: \(songId)")
            return AVPlayerItem(url: localURL)
        }

        let usesTranscoding = shouldTranscodeStream(songSuffix: songSuffix, songContentType: songContentType)

        // Build the real streaming URL
        guard let realURL = SubsonicClient.shared.streamURL(server: server, id: songId, maxBitRate: bitRate, songSuffix: songSuffix, songContentType: songContentType) else {
            return AVPlayerItem(url: URL(string: "about:blank")!)
        }

        // If cached, use resource loader delegate to serve from disk with correct UTI
        if isCached(songId: songId, bitRate: bitRate, transcoded: usesTranscoding) {
            AppLogger.shared.log("💾 Playing from cache: \(songId) | mode: \(usesTranscoding ? "mp3" : "source")")
            guard let cacheURL = cacheSchemedURL(songId: songId, bitRate: bitRate, transcoded: usesTranscoding, realURL: realURL) else {
                return Self.streamItem(realURL)
            }
            let asset = AVURLAsset(url: cacheURL)
            asset.resourceLoader.setDelegate(self, queue: delegateQueue)
            return AVPlayerItem(asset: asset)
        }

        // Not cached — use real URL directly for instant progressive playback
        AppLogger.shared.log("🌐 Streaming directly: \(songId) | mode: \(usesTranscoding ? "mp3" : "source")")
        // Start background cache download
        if AppSettings.shared.cacheEnabled {
            // A converted stream asked for twice at once is converted once: the second request
            // reads the server's file while it is still being written. Started first, the cache
            // download left the player that half-empty file, which held no audio track yet
            // (CoreMedia -12640) and skipped song after song — so the player asks first.
            // ponytail: fixed head start; tie it to the item's readyToPlay if 3 s proves short.
            let delay: TimeInterval = usesTranscoding ? 3 : 0
            DispatchQueue.global().asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.backgroundCache(songId: songId, realURL: realURL, bitRate: bitRate, transcoded: usesTranscoding)
            }
        }
        return Self.streamItem(realURL)
    }

    /// Download audio in the background for caching (doesn't block playback)
    /// The server's stream of a song it converts as it sends, begun `offset` seconds in.
    ///
    /// Such a stream carries no length and answers no byte range, so the player can't seek
    /// past what has arrived; a jump further on asks the server to start converting from
    /// there instead. Nil when the song plays from a download or the cache, or is streamed
    /// as the file itself, all of which seek anywhere. No background cache starts: the one
    /// begun with the song's first stream is still under way.
    func streamItem(songId: String, server: ServerConfig, bitRate: Int?, songSuffix: String?,
                    songContentType: String?, from offset: Int) -> AVPlayerItem? {
        guard DownloadManager.shared.localURL(for: songId) == nil,
              shouldTranscodeStream(songSuffix: songSuffix, songContentType: songContentType),
              !isCached(songId: songId, bitRate: bitRate, transcoded: true),
              let url = SubsonicClient.shared.streamURL(server: server, id: songId, maxBitRate: bitRate,
                                                        songSuffix: songSuffix, songContentType: songContentType)
        else { return nil }
        guard offset > 0 else { return Self.streamItem(url) }
        return URL(string: url.absoluteString + "&timeOffset=\(offset)").map(Self.streamItem)
    }

    /// A stream from the server, with the server's custom headers when it has some.
    static func streamItem(_ url: URL) -> AVPlayerItem {
        AVPlayerItem(asset: AVURLAsset(url: url, options: ServerHeaders.assetOptions(for: url)))
    }

    private func backgroundCache(songId: String, realURL: URL, bitRate: Int?, transcoded: Bool) {
        lock.lock()
        let alreadyActive = activeTasks[songId] != nil
        lock.unlock()
        if alreadyActive { return }

        let task = URLSession.shared.dataTask(with: ServerHeaders.request(realURL)) { [weak self] data, response, error in
            guard let self = self, let data = data, error == nil,
                  let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                self?.lock.lock()
                self?.activeTasks.removeValue(forKey: songId)
                self?.lock.unlock()
                return
            }
            // Don't cache error responses (Subsonic returns HTTP 200 with error JSON/XML)
            guard data.count > 1024 else {
                AppLogger.shared.log("⚠️ Background cache skipped: \(songId) — response too small (\(data.count) bytes, likely error)")
                self.lock.lock()
                self.activeTasks.removeValue(forKey: songId)
                self.lock.unlock()
                return
            }
            if let firstByte = data.first, firstByte == 0x7B || firstByte == 0x3C { // '{' or '<'
                AppLogger.shared.log("⚠️ Background cache skipped: \(songId) — response is JSON/XML error, not audio")
                self.lock.lock()
                self.activeTasks.removeValue(forKey: songId)
                self.lock.unlock()
                return
            }
            let fileURL = self.cacheFileURL(songId: songId, bitRate: bitRate, transcoded: transcoded)
            do {
                try data.write(to: fileURL, options: .atomic)
                self.touchFile(at: fileURL)
                self.persistOfflineArtwork(for: songId)
                AppLogger.shared.log("💾 Background cached: \(songId) (\(data.count) bytes)")
                self.enforceCacheLimit()
            } catch { AppLogger.shared.log("❌ Background cache write failed for \(songId): \(error.localizedDescription)") }
            self.lock.lock()
            self.activeTasks.removeValue(forKey: songId)
            self.lock.unlock()
        }

        lock.lock()
        activeTasks[songId] = task
        lock.unlock()
        task.resume()
    }

    /// The song as the player will play it, on disk: the download, or the stream cache —
    /// filled now if it isn't yet. Handed back under its format's own extension, which
    /// decoders go by, as a link beside the cache's file. Nil when the server can't send it.
    func localCopy(of song: Song, server: ServerConfig, bitRate: Int?) async -> URL? {
        if AviEngine.isAvi(server) { return nil }
        if let local = DownloadManager.shared.localURL(for: song.id) { return local }
        let transcoded = shouldTranscodeStream(songSuffix: song.suffix, songContentType: song.contentType)
        let file = cacheFileURL(songId: song.id, bitRate: bitRate, transcoded: transcoded)
        if !FileManager.default.fileExists(atPath: file.path) {
            guard let url = SubsonicClient.shared.streamURL(server: server, id: song.id, maxBitRate: bitRate,
                                                            songSuffix: song.suffix, songContentType: song.contentType),
                  let (data, response) = try? await URLSession.shared.data(for: ServerHeaders.request(url)),
                  let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode),
                  // Subsonic answers an error with 200 and a JSON or XML body.
                  data.count > 1024, data.first != 0x7B, data.first != 0x3C
            else { return nil }
            do {
                try data.write(to: file, options: .atomic)
            } catch {
                AppLogger.shared.log("❌ Local copy write failed for \(song.id): \(error.localizedDescription)")
                return nil
            }
            touchFile(at: file)
            enforceCacheLimit()
        }
        let ext = transcoded ? "mp3" : (song.suffix?.lowercased() ?? "mp3")
        let named = FileManager.default.temporaryDirectory.appendingPathComponent("\(song.id)-copy.\(ext)")
        try? FileManager.default.removeItem(at: named)
        do {
            try FileManager.default.linkItem(at: file, to: named)
        } catch {
            guard (try? FileManager.default.copyItem(at: file, to: named)) != nil else { return nil }
        }
        return named
    }

    /// Prefetch a song into cache without playing it
    func prefetch(songId: String, server: ServerConfig, bitRate: Int?, songSuffix: String? = nil, songContentType: String? = nil) {
        guard AppSettings.shared.cacheEnabled, !AviEngine.isAvi(server) else { return }

        let usesTranscoding = shouldTranscodeStream(songSuffix: songSuffix, songContentType: songContentType)

        // Already cached or downloaded
        if isCached(songId: songId, bitRate: bitRate, transcoded: usesTranscoding) || DownloadManager.shared.isDownloaded(songId) { return }

        lock.lock()
        let alreadyActive = activeTasks[songId] != nil
        lock.unlock()
        if alreadyActive { return }

        guard let realURL = SubsonicClient.shared.streamURL(server: server, id: songId, maxBitRate: bitRate, songSuffix: songSuffix, songContentType: songContentType) else { return }

        AppLogger.shared.log("🔮 Prefetching: \(songId)")
        let task = URLSession.shared.dataTask(with: ServerHeaders.request(realURL)) { [weak self] data, response, error in
            guard let self = self, let data = data, error == nil else {
                if let error = error, (error as NSError).code != NSURLErrorCancelled {
                    AppLogger.shared.log("❌ Prefetch failed: \(songId) — \(error.localizedDescription)")
                }
                self?.lock.lock()
                self?.activeTasks.removeValue(forKey: songId)
                self?.lock.unlock()
                return
            }

            guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
                self.lock.lock()
                self.activeTasks.removeValue(forKey: songId)
                self.lock.unlock()
                return
            }

            // Don't cache error responses (Subsonic returns HTTP 200 with error JSON/XML)
            guard data.count > 1024 else {
                AppLogger.shared.log("⚠️ Prefetch skipped: \(songId) — response too small (\(data.count) bytes, likely error)")
                self.lock.lock()
                self.activeTasks.removeValue(forKey: songId)
                self.lock.unlock()
                return
            }
            if let firstByte = data.first, firstByte == 0x7B || firstByte == 0x3C { // '{' or '<'
                AppLogger.shared.log("⚠️ Prefetch skipped: \(songId) — response is JSON/XML error, not audio")
                self.lock.lock()
                self.activeTasks.removeValue(forKey: songId)
                self.lock.unlock()
                return
            }

            let fileURL = self.cacheFileURL(songId: songId, bitRate: bitRate, transcoded: usesTranscoding)
            do {
                try data.write(to: fileURL, options: .atomic)
                self.touchFile(at: fileURL)
                self.persistOfflineArtwork(for: songId)
                AppLogger.shared.log("💾 Prefetch cached: \(songId) (\(data.count) bytes)")
                self.enforceCacheLimit()
            } catch {
                AppLogger.shared.log("❌ Prefetch write error: \(error.localizedDescription)")
            }

            self.lock.lock()
            self.activeTasks.removeValue(forKey: songId)
            self.lock.unlock()
        }

        lock.lock()
        activeTasks[songId] = task
        lock.unlock()
        task.resume()
    }

    /// Cancel a prefetch in progress
    func cancelPrefetch(songId: String) {
        lock.lock()
        let task = activeTasks.removeValue(forKey: songId)
        lock.unlock()
        task?.cancel()
    }

    /// Clear the entire audio cache
    func clearCache() {
        lock.lock()
        cachedMetadata.removeAll()
        lock.unlock()
        persistMetadata([:])

        let fm = FileManager.default
        if let files = try? fm.contentsOfDirectory(at: cacheDirectory, includingPropertiesForKeys: nil) {
            for file in files {
                try? fm.removeItem(at: file)
            }
        }
        AppLogger.shared.log("🗑 Audio cache cleared")
    }

    /// Current cache size in bytes
    var currentCacheSizeBytes: Int64 {
        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: cacheDirectory, includingPropertiesForKeys: [.fileSizeKey]) else { return 0 }
        return files.reduce(Int64(0)) { total, url in
            let size = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
            return total + Int64(size)
        }
    }

    var currentCacheSizeFormatted: String {
        let bytes = currentCacheSizeBytes
        if bytes > 1_000_000_000 {
            return String(format: "%.1f GB", Double(bytes) / 1_000_000_000)
        } else if bytes > 1_000_000 {
            return String(format: "%.1f MB", Double(bytes) / 1_000_000)
        }
        return String(format: "%.0f KB", Double(bytes) / 1_000)
    }

    // MARK: - Cache File Management

    private func cacheFileURL(songId: String, bitRate: Int?, transcoded: Bool) -> URL {
        let suffix = bitRate.map { "_\($0)" } ?? "_orig"
        let mode = transcoded ? "_mp3" : "_src"
        return cacheDirectory.appendingPathComponent("\(songId)\(suffix)\(mode).audio")
    }

    /// Throws away every cached copy of a song, whatever its quality: a copy the player
    /// refused may be a broken one, and it would be served again on the next try.
    func discardCached(songId: String) {
        let fm = FileManager.default
        let files = (try? fm.contentsOfDirectory(atPath: cacheDirectory.path)) ?? []
        for name in files where name.hasPrefix(songId + "_") && name.hasSuffix(".audio") {
            try? fm.removeItem(at: cacheDirectory.appendingPathComponent(name))
        }
    }

    func isCached(songId: String, bitRate: Int?, transcoded: Bool) -> Bool {
        FileManager.default.fileExists(atPath: cacheFileURL(songId: songId, bitRate: bitRate, transcoded: transcoded).path)
    }

    /// Update modification date (for LRU)
    private func touchFile(at url: URL) {
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: url.path)
    }

    // MARK: - Cache Eviction (LRU)

    func enforceCacheLimit() {
        guard AppSettings.shared.cacheEnabled else { return }
        let maxBytes = Int64(AppSettings.shared.cacheMaxSize) * 1_000_000 // MB → bytes
        guard maxBytes > 0 else { return }

        let fm = FileManager.default
        guard let files = try? fm.contentsOfDirectory(at: cacheDirectory, includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey]) else { return }

        // Build list with metadata
        struct CacheEntry {
            let url: URL
            let size: Int64
            let modified: Date
        }

        var entries: [CacheEntry] = []
        var totalSize: Int64 = 0
        for file in files {
            guard let values = try? file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey]) else { continue }
            let size = Int64(values.fileSize ?? 0)
            let modified = values.contentModificationDate ?? .distantPast
            entries.append(CacheEntry(url: file, size: size, modified: modified))
            totalSize += size
        }

        guard totalSize > maxBytes else { return }

        // Sort by modification date ascending (oldest = least recently used first)
        entries.sort { $0.modified < $1.modified }

        var freed: Int64 = 0
        for entry in entries {
            guard totalSize - freed > maxBytes else { break }
            try? fm.removeItem(at: entry.url)
            freed += entry.size
            AppLogger.shared.log("🗑 Cache evict: \(entry.url.lastPathComponent) (\(entry.size) bytes)")
        }
    }

    // MARK: - Custom URL Scheme

    /// Encode the real URL into a custom-scheme URL: musika-cache://<songId>?br=<bitRate>&mode=<mode>&real=<encodedRealURL>
    private func cacheSchemedURL(songId: String, bitRate: Int?, transcoded: Bool, realURL: URL) -> URL? {
        var components = URLComponents()
        components.scheme = cacheScheme
        components.host = songId
        var queryItems = [URLQueryItem(name: "real", value: realURL.absoluteString)]
        if let br = bitRate {
            queryItems.append(URLQueryItem(name: "br", value: String(br)))
        }
        queryItems.append(URLQueryItem(name: "mode", value: transcoded ? "mp3" : "source"))
        components.queryItems = queryItems
        return components.url
    }

    /// Parse song ID, bitrate, and real URL from a custom-scheme URL
    private func parseSchemeURL(_ url: URL) -> (songId: String, bitRate: Int?, transcoded: Bool, realURL: URL)? {
        guard url.scheme == cacheScheme else { return nil }
        let songId = url.host ?? ""
        guard !songId.isEmpty else { return nil }
        let components = URLComponents(url: url, resolvingAgainstBaseURL: false)
        let items = components?.queryItems ?? []
        guard let realString = items.first(where: { $0.name == "real" })?.value,
              let realURL = URL(string: realString) else { return nil }
        let bitRate = items.first(where: { $0.name == "br" })?.value.flatMap(Int.init)
        let transcoded = items.first(where: { $0.name == "mode" })?.value == "mp3"
        return (songId, bitRate, transcoded, realURL)
    }

    // MARK: - AVAssetResourceLoaderDelegate

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        shouldWaitForLoadingOfRequestedResource loadingRequest: AVAssetResourceLoadingRequest
    ) -> Bool {
        guard let url = loadingRequest.request.url,
              let parsed = parseSchemeURL(url) else {
            return false
        }

        let songId = parsed.songId
        let bitRate = parsed.bitRate
        let realURL = parsed.realURL
        let fileURL = cacheFileURL(songId: songId, bitRate: bitRate, transcoded: parsed.transcoded)

        // Serve from cache if available
        if FileManager.default.fileExists(atPath: fileURL.path),
           let data = try? Data(contentsOf: fileURL) {
            let contentType = detectUTI(from: data)
            if isUnsupportedPlaybackType(contentType) {
                AppLogger.shared.log("🗑 Removing unsupported cached audio for \(songId) | UTI: \(contentType)")
                try? FileManager.default.removeItem(at: fileURL)
                // Fall through to download below
            } else {
                serve(data: data, contentType: contentType, loadingRequest: loadingRequest)
                touchFile(at: fileURL)
                return true
            }
        }

        // Download, cache, then serve
        let task = URLSession.shared.dataTask(with: ServerHeaders.request(realURL)) { [weak self] data, response, error in
            guard let self = self else {
                loadingRequest.finishLoading(with: URLError(.cancelled))
                return
            }
            if let error = error {
                AppLogger.shared.log("❌ ResourceLoader: download error: \(error.localizedDescription)")
                loadingRequest.finishLoading(with: error)
                return
            }
            guard let data = data, let response = response as? HTTPURLResponse, (200...299).contains(response.statusCode) else {
                let status = (response as? HTTPURLResponse)?.statusCode ?? -1
                AppLogger.shared.log("❌ ResourceLoader: bad response status \(status)")
                loadingRequest.finishLoading(with: URLError(.badServerResponse))
                return
            }
            // Write to cache
            if AppSettings.shared.cacheEnabled {
                do {
                    try data.write(to: fileURL, options: .atomic)
                    self.touchFile(at: fileURL)
                    self.persistOfflineArtwork(for: songId)
                    self.enforceCacheLimit()
                } catch {
                    AppLogger.shared.log("⚠️ Cache write failed: \(error.localizedDescription)")
                }
            }

            // Detect content type UTI from actual file data (not MIME header)
            let contentType = self.detectUTI(from: data)

            if self.isUnsupportedPlaybackType(contentType) {
                AppLogger.shared.log("❌ ResourceLoader: unsupported stream format for \(songId) | UTI: \(contentType)")
            }

            self.serve(data: data, contentType: contentType, loadingRequest: loadingRequest)
        }

        lock.lock()
        activeTasks[songId] = task
        lock.unlock()
        task.resume()

        return true
    }

    func resourceLoader(
        _ resourceLoader: AVAssetResourceLoader,
        didCancel loadingRequest: AVAssetResourceLoadingRequest
    ) {
        if let url = loadingRequest.request.url, let parsed = parseSchemeURL(url) {
            lock.lock()
            let task = activeTasks.removeValue(forKey: parsed.songId)
            lock.unlock()
            task?.cancel()
        }
    }

    private func serveFromFile(fileURL: URL, loadingRequest: AVAssetResourceLoadingRequest) {
        guard let data = try? Data(contentsOf: fileURL) else {
            AppLogger.shared.log("❌ serveFromFile: can't open \(fileURL.lastPathComponent)")
            loadingRequest.finishLoading(with: URLError(.cannotOpenFile))
            return
        }

        // Detect content type from file magic bytes (the .audio extension is unrecognisable)
        let contentType = detectUTI(from: data)

        serve(data: data, contentType: contentType, loadingRequest: loadingRequest)
    }

    private func serve(data: Data, contentType: String, loadingRequest: AVAssetResourceLoadingRequest) {
        if isUnsupportedPlaybackType(contentType) {
            loadingRequest.finishLoading(with: URLError(.fileDoesNotExist))
            return
        }

        if let infoRequest = loadingRequest.contentInformationRequest {
            infoRequest.contentType = contentType
            infoRequest.contentLength = Int64(data.count)
            infoRequest.isByteRangeAccessSupported = true
        }

        if let dataRequest = loadingRequest.dataRequest {
            let offset = Int(dataRequest.requestedOffset)
            let length = dataRequest.requestedLength
            let end = min(offset + length, data.count)
            if offset < data.count {
                dataRequest.respond(with: data[offset..<end])
            }
        }

        loadingRequest.finishLoading()
    }

    private func shouldTranscodeStream(songSuffix: String?, songContentType: String?) -> Bool {
        let suffix = songSuffix?.lowercased() ?? ""
        let contentType = songContentType?.lowercased() ?? ""
        let isLossless = AppSettings.shared.effectiveStreamingQuality == .lossless

        // Lossy formats iOS can play natively — never transcode
        let nativeSuffixes: Set<String> = ["mp3", "m4a", "aac", "wav", "aif", "aiff", "caf", "mp4", "m4b"]
        // Lossless formats iOS can play natively — transcode only if quality != lossless
        let losslessNativeSuffixes: Set<String> = ["flac", "alac"]

        if !suffix.isEmpty {
            if nativeSuffixes.contains(suffix) { return false }
            if losslessNativeSuffixes.contains(suffix) { return !isLossless }
            // Everything else (ogg, opus, wma, ape, etc.) always needs transcoding
            return true
        }

        if !contentType.isEmpty {
            let nativeContentTypes = [
                "audio/mpeg", "audio/mp3", "audio/mp4", "audio/x-m4a", "audio/aac",
                "audio/wav", "audio/x-wav", "audio/aiff", "audio/x-aiff", "audio/vnd.wave"
            ]
            if nativeContentTypes.contains(where: { contentType.contains($0) }) { return false }
            if contentType.contains("flac") { return !isLossless }
            return true
        }

        return false
    }

    private func isUnsupportedPlaybackType(_ contentType: String) -> Bool {
        let normalized = contentType.lowercased()
        // Only OGG (Vorbis/Opus) is unsupported on iOS. FLAC is natively supported since iOS 11.
        return normalized == "org.xiph.ogg"
    }

    /// Detect audio format UTI from file magic bytes
    private func detectUTI(from data: Data) -> String {
        guard data.count >= 12 else { return UTType.mp3.identifier }
        let bytes = [UInt8](data.prefix(12))

        // FLAC: "fLaC"
        if bytes[0] == 0x66, bytes[1] == 0x4C, bytes[2] == 0x61, bytes[3] == 0x43 {
            return "org.xiph.flac"
        }
        // OGG/Opus: "OggS"
        if bytes[0] == 0x4F, bytes[1] == 0x67, bytes[2] == 0x67, bytes[3] == 0x53 {
            return "org.xiph.ogg"
        }
        // WAV: "RIFF"
        if bytes[0] == 0x52, bytes[1] == 0x49, bytes[2] == 0x46, bytes[3] == 0x46 {
            return UTType.wav.identifier
        }
        // MP4/M4A: "ftyp" at offset 4
        if data.count >= 8, bytes[4] == 0x66, bytes[5] == 0x74, bytes[6] == 0x79, bytes[7] == 0x70 {
            return UTType.mpeg4Audio.identifier
        }
        // MP3: ID3 tag
        if bytes[0] == 0x49, bytes[1] == 0x44, bytes[2] == 0x33 {
            return UTType.mp3.identifier
        }
        // MP3: frame sync
        if bytes[0] == 0xFF, (bytes[1] & 0xE0) == 0xE0 {
            return UTType.mp3.identifier
        }
        // Default to MP3 (most common transcoded format)
        return UTType.mp3.identifier
    }
}


// MARK: - Avi Music engine (YouTube, streaming only)

/// The Avi Music server answers search; the audio itself is asked of YouTube straight from the phone (a home IP is
/// not bot-walled the way a datacenter is), falling back to the Avi Music audio worker. Bytes go to the player and
/// are never written to disk.
enum AviEngine {
    static let host = "avi-music-audio.avi-music.workers.dev"
    static let serverURL = "https://avi-music-audio.avi-music.workers.dev"
    static let audioWorker = "https://avi-music-audio.avi-music.workers.dev/audio/"
    static func isAvi(_ s: ServerConfig) -> Bool { s.url.contains(host) }
    static let queue = DispatchQueue(label: "avimusic.stream")
    static func item(id: String) -> AVPlayerItem {
        let asset = AVURLAsset(url: URL(string: "avimusic://stream/\(id)")!)
        asset.resourceLoader.setDelegate(AviStreamLoader.shared, queue: queue)
        return AVPlayerItem(asset: asset)
    }
}

final class YTFormat {
    let url: URL; let mime: String; var length: Int; let ua: String
    init(url: URL, mime: String, length: Int, ua: String) { self.url = url; self.mime = mime; self.length = length; self.ua = ua }
}

enum YTExtract {
    struct Client {
        let name: String; let version: String; let id: String; let ua: String; let extra: [String: Any]
        var embedUrl: String? = nil
    }
    static let key = "AIzaSyAO_FJ2SlqU8Q4STEHLGCilw_Y9_11qcW8"
    static let clients: [Client] = [
        Client(name: "ANDROID_VR", version: "1.60.19", id: "28",
               ua: "com.google.android.apps.youtube.vr.oculus/1.60.19 (Linux; U; Android 12L; eureka-user Build/SQ3A.220605.009.A1) gzip",
               extra: ["deviceMake": "Oculus", "deviceModel": "Quest 3", "androidSdkVersion": 32, "osName": "Android", "osVersion": "12L"]),
        Client(name: "IOS", version: "20.10.4", id: "5",
               ua: "com.google.ios.youtube/20.10.4 (iPhone16,2; U; CPU iOS 18_3_2 like Mac OS X;)",
               extra: ["deviceMake": "Apple", "deviceModel": "iPhone16,2", "osName": "iPhone", "osVersion": "18.3.2.22D82"]),
        Client(name: "ANDROID", version: "20.10.38", id: "3",
               ua: "com.google.android.youtube/20.10.38 (Linux; U; Android 14) gzip",
               extra: ["androidSdkVersion": 34, "osName": "Android", "osVersion": "14"]),
        Client(name: "WEB_EMBEDDED_PLAYER", version: "1.20261126.01.00", id: "56",
               ua: "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36",
               extra: ["clientScreen": "EMBED"], embedUrl: "https://www.youtube.com/embed/"),
        Client(name: "TVHTML5_SIMPLY_EMBEDDED_PLAYER", version: "2.0", id: "85",
               ua: "Mozilla/5.0 (ChromiumStylePlatform) Cobalt/25.lts.30.1034943-gold (unlike Gecko), Unknown_TV_Unknown_0/Unknown (Unknown, Unknown)",
               extra: ["clientScreen": "EMBED"], embedUrl: "https://www.youtube.com/embed/"),
    ]

    static func resolve(_ vid: String) async -> YTFormat? {
        for c in clients {
            guard let u = URL(string: "https://www.youtube.com/youtubei/v1/player?key=\(key)&prettyPrint=false") else { continue }
            var req = URLRequest(url: u); req.httpMethod = "POST"; req.timeoutInterval = 10
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue(c.ua, forHTTPHeaderField: "User-Agent")
            req.setValue(c.id, forHTTPHeaderField: "X-YouTube-Client-Name")
            req.setValue(c.version, forHTTPHeaderField: "X-YouTube-Client-Version")
            var client: [String: Any] = ["clientName": c.name, "clientVersion": c.version, "hl": "en"]
            for (k, v) in c.extra { client[k] = v }
            var context: [String: Any] = ["client": client]
            if let e = c.embedUrl { context["thirdParty"] = ["embedUrl": e + vid] }
            let body: [String: Any] = ["context": context, "videoId": vid, "contentCheckOk": true, "racyCheckOk": true]
            req.httpBody = try? JSONSerialization.data(withJSONObject: body)
            guard let (d, r) = try? await URLSession.shared.data(for: req),
                  (r as? HTTPURLResponse)?.statusCode == 200,
                  let j = try? JSONSerialization.jsonObject(with: d) as? [String: Any],
                  ((j["playabilityStatus"] as? [String: Any])?["status"] as? String) == "OK",
                  let sd = j["streamingData"] as? [String: Any] else { continue }
            let muxed = ((sd["formats"] as? [[String: Any]]) ?? []).filter {
                $0["url"] != nil && (($0["mimeType"] as? String) ?? "").contains("video/mp4") }
            let aud = ((sd["adaptiveFormats"] as? [[String: Any]]) ?? []).filter {
                $0["url"] != nil && (($0["mimeType"] as? String) ?? "").contains("audio/mp4") }
            func br(_ f: [String: Any]) -> Int { (f["bitrate"] as? Int) ?? 0 }
            // Audio-only first (smaller, no video track); the muxed mp4 is the fallback.
            guard let best = aud.max(by: { br($0) < br($1) }) ?? muxed.max(by: { br($0) < br($1) }),
                  let urlStr = best["url"] as? String, let url = URL(string: urlStr) else { continue }
            let mime = (((best["mimeType"] as? String) ?? "video/mp4").split(separator: ";").first).map(String.init) ?? "video/mp4"
            var len = Int((best["contentLength"] as? String) ?? "") ?? 0
            if len == 0 { len = await probeLength(url, ua: c.ua) }
            guard len > 0 else { continue }
            return YTFormat(url: url, mime: mime, length: len, ua: c.ua)
        }
        return nil
    }

    static func probeLength(_ url: URL, ua: String) async -> Int {
        var r = URLRequest(url: url); r.setValue("bytes=0-0", forHTTPHeaderField: "Range"); r.setValue(ua, forHTTPHeaderField: "User-Agent")
        guard let (_, resp) = try? await URLSession.shared.data(for: r),
              let cr = (resp as? HTTPURLResponse)?.value(forHTTPHeaderField: "Content-Range"),
              let n = cr.split(separator: "/").last, let v = Int(n) else { return 0 }
        return v
    }

    /// Last resort: the Avi Music audio worker.
    static func viaWorker(_ vid: String) async -> YTFormat? {
        guard let url = URL(string: AviEngine.audioWorker + vid) else { return nil }
        let ua = "Mozilla/5.0"
        var r = URLRequest(url: url); r.timeoutInterval = 15
        r.setValue("bytes=0-0", forHTTPHeaderField: "Range")
        guard let (_, resp) = try? await URLSession.shared.data(for: r), let h = resp as? HTTPURLResponse, h.statusCode == 206,
              let cr = h.value(forHTTPHeaderField: "Content-Range"), let n = cr.split(separator: "/").last, let len = Int(n), len > 0
        else { return nil }
        return YTFormat(url: url, mime: "audio/mp4", length: len, ua: ua)
    }
}

/// Serves the player's byte-range requests for `avimusic://stream/<videoId>`: it finds the stream when first asked,
/// then reads it from YouTube in bounded chunks. Nothing is kept on disk.
final class AviStreamLoader: NSObject, AVAssetResourceLoaderDelegate {
    static let shared = AviStreamLoader()
    private var tasks: [ObjectIdentifier: Task<Void, Never>] = [:]
    private var formats: [String: (YTFormat, Date)] = [:]
    private let lock = NSLock()

    func resourceLoader(_ rl: AVAssetResourceLoader, shouldWaitForLoadingOfRequestedResource lr: AVAssetResourceLoadingRequest) -> Bool {
        guard lr.request.url?.scheme == "avimusic" else { return false }
        let t = Task { await self.serve(lr) }
        lock.lock(); tasks[ObjectIdentifier(lr)] = t; lock.unlock()
        return true
    }
    func resourceLoader(_ rl: AVAssetResourceLoader, didCancel lr: AVAssetResourceLoadingRequest) {
        lock.lock(); tasks[ObjectIdentifier(lr)]?.cancel(); tasks[ObjectIdentifier(lr)] = nil; lock.unlock()
    }

    private func format(_ id: String) async -> YTFormat? {
        lock.lock(); let hit = formats[id]; lock.unlock()
        if let (f, at) = hit, Date().timeIntervalSince(at) < 3 * 3600 { return f }
        let f: YTFormat?
        if let own = await YTExtract.resolve(id) { f = own } else { f = await YTExtract.viaWorker(id) }
        if let f { lock.lock(); formats[id] = (f, Date()); lock.unlock() }
        return f
    }

    private func serve(_ lr: AVAssetResourceLoadingRequest) async {
        defer { lock.lock(); tasks[ObjectIdentifier(lr)] = nil; lock.unlock() }
        guard let id = lr.request.url?.lastPathComponent, let fmt = await format(id) else {
            lr.finishLoading(with: URLError(.resourceUnavailable)); return
        }
        if let info = lr.contentInformationRequest {
            info.contentType = fmt.mime.contains("audio") ? "com.apple.m4a-audio" : "public.mpeg-4"
            info.contentLength = Int64(fmt.length)
            info.isByteRangeAccessSupported = true
        }
        if let dr = lr.dataRequest {
            var offset = dr.requestedOffset
            let end = min(dr.requestedOffset + Int64(dr.requestedLength), Int64(fmt.length))
            while offset < end {
                if Task.isCancelled { return }
                let last = min(end, offset + 1_048_576) - 1
                guard let data = await chunk(fmt, offset, last), !data.isEmpty else {
                    lock.lock(); formats[id] = nil; lock.unlock()
                    lr.finishLoading(with: URLError(.badServerResponse)); return
                }
                dr.respond(with: data)
                offset += Int64(data.count)
            }
        }
        lr.finishLoading()
    }

    private func chunk(_ fmt: YTFormat, _ a: Int64, _ b: Int64) async -> Data? {
        var r = URLRequest(url: fmt.url); r.timeoutInterval = 20
        r.setValue("bytes=\(a)-\(b)", forHTTPHeaderField: "Range")
        r.setValue(fmt.ua, forHTTPHeaderField: "User-Agent")
        guard let (d, resp) = try? await URLSession.shared.data(for: r), let h = resp as? HTTPURLResponse else { return nil }
        if h.statusCode == 206 { return d }
        if h.statusCode == 200, d.count > Int(a) { return d.subdata(in: Int(a)..<min(d.count, Int(b) + 1)) }
        return nil
    }
}

// MARK: - Avi Music, answered on the phone

/// Answers the Subsonic calls the app makes, straight from YouTube Music, with no server in between. A phone behind a
/// filter that blocks the Worker still searches and plays. Nothing is stored; covers are the YouTube image address.
enum AviLocal {
    static func isAviURL(_ url: URL) -> Bool { url.host == AviEngine.host }

    private static func envelope(_ body: [String: Any]) -> Data {
        var r: [String: Any] = ["status": "ok", "version": "1.16.1", "type": "AviMusic", "serverVersion": "0.2.1", "openSubsonic": true]
        for (k, v) in body { r[k] = v }
        return (try? JSONSerialization.data(withJSONObject: ["subsonic-response": r])) ?? Data()
    }
    private static func failure(_ message: String) -> Data {
        let r: [String: Any] = ["status": "failed", "version": "1.16.1", "type": "AviMusic", "openSubsonic": true,
                                "error": ["code": 0, "message": message]]
        return (try? JSONSerialization.data(withJSONObject: ["subsonic-response": r])) ?? Data()
    }

    static func handle(_ url: URL) async -> Data {
        let ep = url.lastPathComponent.replacingOccurrences(of: ".view", with: "")
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems ?? []
        func p(_ k: String) -> String? { items.first(where: { $0.name == k })?.value }
        switch ep {
        case "ping", "getScanStatus", "startScan", "scrobble", "star", "unstar", "setRating", "savePlayQueue":
            return ep.hasPrefix("getScan") || ep == "startScan" ? envelope(["scanStatus": ["scanning": false, "count": 0]]) : envelope([:])
        case "getLicense": return envelope(["license": ["valid": true]])
        case "getOpenSubsonicExtensions": return envelope(["openSubsonicExtensions": [Any]()])
        case "getMusicFolders": return envelope(["musicFolders": ["musicFolder": [["id": 1, "name": "YouTube"]]]])
        case "search3", "search2":
            let q = (p("query") ?? "").trimmingCharacters(in: .whitespaces)
            guard !q.isEmpty else { return envelope(["searchResult3": [String: Any]()]) }
            do {
                let songs = try await searchSongs(q, count: Int(p("songCount") ?? "20") ?? 20, offset: Int(p("songOffset") ?? "0") ?? 0)
                return envelope(["searchResult3": ["song": songs]])
            } catch { return failure("Search failed: \(error.localizedDescription)") }
        case "getSong":
            guard let id = p("id"), let song = await oembedSong(id) else { return failure("Song not found") }
            return envelope(["song": song])
        case "getArtists", "getIndexes": return envelope(["artists": ["ignoredArticles": "", "index": [Any]()]])
        case "getAlbumList2", "getAlbumList": return envelope(["albumList2": ["album": [Any]()]])
        case "getPlaylists": return envelope(["playlists": ["playlist": [Any]()]])
        case "getStarred2", "getStarred": return envelope(["starred2": [String: Any]()])
        case "getGenres": return envelope(["genres": ["genre": [Any]()]])
        case "getRandomSongs": return envelope(["randomSongs": ["song": [Any]()]])
        case "getSongsByGenre": return envelope(["songsByGenre": ["song": [Any]()]])
        case "getSimilarSongs2", "getSimilarSongs": return envelope(["similarSongs2": ["song": [Any]()]])
        case "getTopSongs": return envelope(["topSongs": ["song": [Any]()]])
        case "getLyrics": return envelope(["lyrics": [String: Any]()])
        case "getLyricsBySongId": return envelope(["lyricsList": ["structuredLyrics": [Any]()]])
        case "getInternetRadioStations": return envelope(["internetRadioStations": [String: Any]()])
        case "getPlayQueue": return envelope(["playQueue": [String: Any]()])
        case "getNowPlaying": return envelope(["nowPlaying": [String: Any]()])
        default: return failure("Not supported yet: \(ep)")
        }
    }

    private static func walk(_ o: Any, _ out: inout [[String: Any]]) {
        if let a = o as? [Any] { for v in a { walk(v, &out) } }
        else if let d = o as? [String: Any] {
            if let r = d["musicResponsiveListItemRenderer"] as? [String: Any] { out.append(r) }
            for (_, v) in d { walk(v, &out) }
        }
    }

    private static func duration(_ t: String?) -> Int? {
        guard let t else { return nil }
        let parts = t.split(separator: ":").compactMap { Int($0) }
        guard parts.count >= 2, parts.count <= 3, t.allSatisfy({ $0.isNumber || $0 == ":" }) else { return nil }
        return parts.reduce(0) { $0 * 60 + $1 }
    }

    private static func songDict(_ r: [String: Any]) -> [String: Any]? {
        guard let id = (r["playlistItemData"] as? [String: Any])?["videoId"] as? String,
              let cols = r["flexColumns"] as? [[String: Any]], cols.count >= 2 else { return nil }
        func runs(_ i: Int) -> [String] {
            let t = (cols[i]["musicResponsiveListItemFlexColumnRenderer"] as? [String: Any])?["text"] as? [String: Any]
            return ((t?["runs"] as? [[String: Any]]) ?? []).compactMap { $0["text"] as? String }
        }
        guard let title = runs(0).first else { return nil }
        let sub = runs(1).filter { $0.trimmingCharacters(in: .whitespaces) != "•" }
        var thumb = "https://i.ytimg.com/vi/\(id)/hqdefault.jpg"
        if let th = ((r["thumbnail"] as? [String: Any])?["musicThumbnailRenderer"] as? [String: Any])?["thumbnail"] as? [String: Any],
           let arr = th["thumbnails"] as? [[String: Any]], let u = arr.last?["url"] as? String {
            thumb = u.replacingOccurrences(of: #"=w\d+-h\d+"#, with: "=w544-h544", options: .regularExpression)
        }
        let artist = sub.first ?? ""
        var d: [String: Any] = ["id": id, "title": title, "artist": artist, "coverArt": thumb, "suffix": "m4a",
                                "contentType": "audio/mp4", "bitRate": 128, "isDir": false, "mediaType": "song", "type": "music",
                                "path": "\(artist)/\(title).m4a"]
        if sub.count >= 3 { d["album"] = sub[1] }
        if let dur = duration(sub.last) { d["duration"] = dur }
        return d
    }

    static func searchSongs(_ q: String, count: Int, offset: Int) async throws -> [[String: Any]] {
        var req = URLRequest(url: URL(string: "https://music.youtube.com/youtubei/v1/search?prettyPrint=false")!)
        req.httpMethod = "POST"; req.timeoutInterval = 15
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.setValue("https://music.youtube.com", forHTTPHeaderField: "Origin")
        let body: [String: Any] = ["context": ["client": ["clientName": "WEB_REMIX", "clientVersion": "1.20250101.01.00", "hl": "en", "gl": "IL"]],
                                   "query": q, "params": "EgWKAQIIAWoKEAkQBRAKEAMQBA=="]
        req.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, resp) = try await URLSession.shared.data(for: req)
        guard (resp as? HTTPURLResponse)?.statusCode == 200 else { throw URLError(.badServerResponse) }
        let json = try JSONSerialization.jsonObject(with: data)
        var items: [[String: Any]] = []
        walk(json, &items)
        var seen = Set<String>()
        let songs = items.compactMap(songDict).filter { seen.insert($0["id"] as! String).inserted }
        return Array(songs.dropFirst(offset).prefix(count))
    }

    private static func oembedSong(_ id: String) async -> [String: Any]? {
        guard let u = URL(string: "https://www.youtube.com/oembed?format=json&url=" + "https://www.youtube.com/watch?v=\(id)"),
              let (data, _) = try? await URLSession.shared.data(from: u),
              let j = try? JSONSerialization.jsonObject(with: data) as? [String: Any], let title = j["title"] as? String else { return nil }
        let artist = ((j["author_name"] as? String) ?? "").replacingOccurrences(of: " - Topic", with: "")
        return ["id": id, "title": title, "artist": artist, "coverArt": "https://i.ytimg.com/vi/\(id)/hqdefault.jpg", "suffix": "m4a",
                "contentType": "audio/mp4", "isDir": false, "mediaType": "song", "type": "music"]
    }
}
