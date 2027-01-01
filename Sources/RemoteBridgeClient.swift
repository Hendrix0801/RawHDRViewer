import AppKit
import CoreGraphics
import Foundation
import ImageIO

// MARK: - Remote Rust LAN Bridge Models & Config
struct BridgeServerConfig: Codable, Hashable, Sendable {
    var id: String
    var name: String
    var baseURL: String   // e.g. "http://192.168.1.22:19470"
    var token: String
}

struct BridgeInfoDTO: Codable, Sendable {
    let hostName: String
    let version: String
    let folderCount: Int
    let photoCount: Int
    let roots: [String]
}

struct BridgeFolderDTO: Codable, Sendable {
    let id: String
    let rawFolderName: String
    let displayTitle: String
    let subtitle: String?
    let photoCount: Int
    let sortKey: String
    let modifiedUnix: Int64
}

struct BridgePhotoDTO: Codable, Hashable, Sendable {
    let id: String
    let name: String
    let ext: String
    let sizeBytes: UInt64
    let modifiedUnix: Int64
    let isRaw: Bool
}

final class RemotePreviewPayload: @unchecked Sendable {
    let cgImage: CGImage
    let orientation: Int32
    let originalWidth: Int
    let originalHeight: Int

    init(cgImage: CGImage, orientation: Int32, originalWidth: Int, originalHeight: Int) {
        self.cgImage = cgImage
        self.orientation = orientation
        self.originalWidth = originalWidth
        self.originalHeight = originalHeight
    }
}

// MARK: - Bridge Config Store (UserDefaults + ~/Library/Application Support/RawHDRViewer/bridges.json)
enum BridgeConfigStore {
    private static let defaultsKey = "RawHDRViewer.BridgeServers.v1"

    static var supportFileURL: URL {
        let appSup = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first!
        return appSup.appendingPathComponent("RawHDRViewer/bridges.json")
    }

    static func loadServers() -> [BridgeServerConfig] {
        var merged: [BridgeServerConfig] = []
        var seenIDs = Set<String>()

        if let data = try? Data(contentsOf: supportFileURL),
           let fromFile = try? JSONDecoder().decode([BridgeServerConfig].self, from: data) {
            for s in fromFile where seenIDs.insert(s.id).inserted {
                merged.append(s)
            }
        }
        if let data = UserDefaults.standard.data(forKey: defaultsKey),
           let fromDefaults = try? JSONDecoder().decode([BridgeServerConfig].self, from: data) {
            for s in fromDefaults where seenIDs.insert(s.id).inserted {
                merged.append(s)
            }
        }
        return merged
    }

    static func saveServers(_ servers: [BridgeServerConfig]) {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        if let data = try? enc.encode(servers) {
            UserDefaults.standard.set(data, forKey: defaultsKey)
            let dir = supportFileURL.deletingLastPathComponent()
            try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            try? data.write(to: supportFileURL, options: .atomic)
        }
    }
}

// MARK: - Bounded 2 GB Local NVMe LRU Cache for Downloaded Remote RAWs
final class RemoteRAWCache: @unchecked Sendable {
    let cacheDir: URL
    private let maxBytes: UInt64
    private let lock = NSLock()

    init(maxBytes: UInt64 = 2 * 1024 * 1024 * 1024) {
        let base = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first!
        self.cacheDir = base.appendingPathComponent("RawHDRViewer/RemoteRAWCache", isDirectory: true)
        self.maxBytes = maxBytes
        try? FileManager.default.createDirectory(at: cacheDir, withIntermediateDirectories: true)
    }

    func fileURL(serverID: String, photo: BridgePhotoDTO) -> URL {
        let safeName = photo.name.replacingOccurrences(of: "/", with: "_")
        return cacheDir.appendingPathComponent("\(serverID)_\(photo.id)_\(photo.modifiedUnix)_\(safeName)")
    }

    func existingCachedFile(serverID: String, photo: BridgePhotoDTO) -> URL? {
        let target = fileURL(serverID: serverID, photo: photo)
        guard FileManager.default.fileExists(atPath: target.path) else { return nil }
        // Touch modification date so LRU tracks most-recently-viewed photos
        try? FileManager.default.setAttributes([.modificationDate: Date()], ofItemAtPath: target.path)
        return target
    }

    func storeDownloadedTempFile(_ tempURL: URL, serverID: String, photo: BridgePhotoDTO) throws -> URL {
        lock.lock()
        defer { lock.unlock() }

        let target = fileURL(serverID: serverID, photo: photo)
        let fm = FileManager.default
        if fm.fileExists(atPath: target.path) {
            try? fm.removeItem(at: tempURL)
            try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: target.path)
            return target
        }
        try fm.moveItem(at: tempURL, to: target)
        try? fm.setAttributes([.modificationDate: Date()], ofItemAtPath: target.path)
        evictIfNeededLocked(preserving: target)
        return target
    }

    private func evictIfNeededLocked(preserving keepURL: URL) {
        let fm = FileManager.default
        guard let entries = try? fm.contentsOfDirectory(
            at: cacheDir,
            includingPropertiesForKeys: [.fileSizeKey, .contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return }

        var items: [(url: URL, size: UInt64, mod: Date)] = []
        var total: UInt64 = 0
        for u in entries {
            let vals = try? u.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
            let sz = UInt64(max(0, vals?.fileSize ?? 0))
            let mod = vals?.contentModificationDate ?? Date.distantPast
            total += sz
            items.append((u, sz, mod))
        }

        guard total > maxBytes else { return }
        items.sort { $0.mod < $1.mod } // Oldest first
        for item in items {
            if total <= (maxBytes * 85) / 100 { break }
            if item.url == keepURL { continue }
            try? fm.removeItem(at: item.url)
            total = total > item.size ? total - item.size : 0
        }
    }
}

// MARK: - Native High-Throughput HTTP Client for Rust RawHDRBridge
final class RemoteBridgeClient: @unchecked Sendable {
    let config: BridgeServerConfig
    let rawCache: RemoteRAWCache

    private let metaSession: URLSession
    private let thumbSession: URLSession
    private let rawSession: URLSession
    private let thumbCache = NSCache<NSString, NSImage>()
    private let previewCache = NSCache<NSString, RemotePreviewPayload>()

    private let taskLock = NSLock()
    private var activeRawTask: URLSessionDownloadTask?
    private var activePreviewTask: URLSessionDataTask?

    init(config: BridgeServerConfig, rawCache: RemoteRAWCache = RemoteRAWCache()) {
        self.config = config
        self.rawCache = rawCache

        let metaCfg = URLSessionConfiguration.ephemeral
        metaCfg.timeoutIntervalForRequest = 4.0
        metaCfg.timeoutIntervalForResource = 12.0
        metaCfg.httpMaximumConnectionsPerHost = 6
        self.metaSession = URLSession(configuration: metaCfg)

        let thumbCfg = URLSessionConfiguration.ephemeral
        thumbCfg.timeoutIntervalForRequest = 6.0
        thumbCfg.timeoutIntervalForResource = 15.0
        thumbCfg.httpMaximumConnectionsPerHost = 10
        self.thumbSession = URLSession(configuration: thumbCfg)

        let rawCfg = URLSessionConfiguration.ephemeral
        rawCfg.timeoutIntervalForRequest = 20.0
        rawCfg.timeoutIntervalForResource = 120.0
        rawCfg.httpMaximumConnectionsPerHost = 2
        self.rawSession = URLSession(configuration: rawCfg)

        thumbCache.countLimit = 500
        thumbCache.totalCostLimit = 60 * 1024 * 1024
        previewCache.countLimit = 24
    }

    static func virtualPhotoURL(serverID: String, photo: BridgePhotoDTO) -> URL {
        let encodedName = photo.name.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? photo.name
        return URL(string: "rawhdr-bridge://\(serverID)/\(photo.id)/\(encodedName)")!
    }

    static func virtualFolderURL(serverID: String, folderID: String) -> URL {
        URL(string: "rawhdr-bridge-folder://\(serverID)/\(folderID)")!
    }

    private func authorizedRequest(path: String, method: String = "GET") -> URLRequest? {
        let trimmedBase = config.baseURL.hasSuffix("/") ? String(config.baseURL.dropLast()) : config.baseURL
        guard let url = URL(string: trimmedBase + path) else { return nil }
        var req = URLRequest(url: url)
        req.httpMethod = method
        req.setValue("Bearer \(config.token)", forHTTPHeaderField: "Authorization")
        return req
    }

    func fetchInfo() async throws -> BridgeInfoDTO {
        guard let req = authorizedRequest(path: "/api/v1/info") else {
            throw URLError(.badURL)
        }
        let (data, resp) = try await metaSession.data(for: req)
        try validateHTTP(resp)
        return try JSONDecoder().decode(BridgeInfoDTO.self, from: data)
    }

    func fetchFolders(newestFirst: Bool) async throws -> [BridgeFolderDTO] {
        guard let req = authorizedRequest(path: "/api/v1/folders?newestFirst=\(newestFirst ? "true" : "false")") else {
            throw URLError(.badURL)
        }
        let (data, resp) = try await metaSession.data(for: req)
        try validateHTTP(resp)
        return try JSONDecoder().decode([BridgeFolderDTO].self, from: data)
    }

    func fetchPhotos(folderID: String) async throws -> [BridgePhotoDTO] {
        guard let req = authorizedRequest(path: "/api/v1/folders/\(folderID)/photos") else {
            throw URLError(.badURL)
        }
        let (data, resp) = try await metaSession.data(for: req)
        try validateHTTP(resp)
        return try JSONDecoder().decode([BridgePhotoDTO].self, from: data)
    }

    func triggerRescan() async throws -> BridgeInfoDTO {
        guard let req = authorizedRequest(path: "/api/v1/rescan", method: "POST") else {
            throw URLError(.badURL)
        }
        let (data, resp) = try await metaSession.data(for: req)
        try validateHTTP(resp)
        return try JSONDecoder().decode(BridgeInfoDTO.self, from: data)
    }

    func cachedThumbnail(photoID: String) -> NSImage? {
        thumbCache.object(forKey: photoID as NSString)
    }

    func clearThumbnailCache() {
        thumbCache.removeAllObjects()
    }

    func fetchThumbnail(photoID: String, completion: @escaping @MainActor @Sendable (NSImage?) -> Void) {
        if let hit = thumbCache.object(forKey: photoID as NSString) {
            Task { @MainActor in completion(hit) }
            return
        }
        guard let req = authorizedRequest(path: "/api/v1/thumb/\(photoID)") else {
            Task { @MainActor in completion(nil) }
            return
        }

        thumbSession.dataTask(with: req) { [weak self] data, resp, _ in
            guard let self = self,
                  let http = resp as? HTTPURLResponse, http.statusCode == 200,
                  let data = data, !data.isEmpty else {
                Task { @MainActor in completion(nil) }
                return
            }
            let orientation = Int32(http.value(forHTTPHeaderField: "x-exif-orientation") ?? "1") ?? 1
            guard let img = Self.decodeOrientedThumbnailNSImage(from: data, exifOrientation: orientation, maxPixelSize: 220) else {
                Task { @MainActor in completion(nil) }
                return
            }
            let cost = Int(img.size.width * img.size.height * 4)
            self.thumbCache.setObject(img, forKey: photoID as NSString, cost: max(1, cost))
            Task { @MainActor in completion(img) }
        }.resume()
    }

    func cancelActivePhotoTransfers() {
        taskLock.lock()
        activePreviewTask?.cancel()
        activePreviewTask = nil
        activeRawTask?.cancel()
        activeRawTask = nil
        taskLock.unlock()
    }

    func fetchPreview(photoID: String, completion: @escaping @Sendable (Result<RemotePreviewPayload, Error>) -> Void) {
        if let hit = previewCache.object(forKey: photoID as NSString) {
            completion(.success(hit))
            return
        }
        guard let req = authorizedRequest(path: "/api/v1/preview/\(photoID)") else {
            completion(.failure(URLError(.badURL)))
            return
        }

        let task = thumbSession.dataTask(with: req) { [weak self] data, resp, error in
            if let error = error {
                completion(.failure(error))
                return
            }
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200,
                  let data = data, !data.isEmpty else {
                completion(.failure(URLError(.badServerResponse)))
                return
            }
            let ori = Int32(http.value(forHTTPHeaderField: "x-exif-orientation") ?? "1") ?? 1
            let origW = Int(http.value(forHTTPHeaderField: "x-original-width") ?? "0") ?? 0
            let origH = Int(http.value(forHTTPHeaderField: "x-original-height") ?? "0") ?? 0
            guard let src = CGImageSourceCreateWithData(data as CFData, nil),
                  let cg = CGImageSourceCreateImageAtIndex(src, 0, [kCGImageSourceShouldCacheImmediately: true] as CFDictionary) else {
                completion(.failure(URLError(.cannotDecodeContentData)))
                return
            }
            let payload = RemotePreviewPayload(
                cgImage: cg,
                orientation: ori,
                originalWidth: origW,
                originalHeight: origH
            )
            self?.previewCache.setObject(payload, forKey: photoID as NSString)
            completion(.success(payload))
        }
        taskLock.lock()
        activePreviewTask?.cancel()
        activePreviewTask = task
        taskLock.unlock()
        task.resume()
    }

    func downloadRawToCache(photo: BridgePhotoDTO, completion: @escaping @Sendable (Result<URL, Error>) -> Void) {
        if let cached = rawCache.existingCachedFile(serverID: config.id, photo: photo) {
            completion(.success(cached))
            return
        }
        guard let req = authorizedRequest(path: "/api/v1/raw/\(photo.id)") else {
            completion(.failure(URLError(.badURL)))
            return
        }

        let task = rawSession.downloadTask(with: req) { [weak self] tempURL, resp, error in
            guard let self = self else { return }
            if let error = error {
                completion(.failure(error))
                return
            }
            guard let http = resp as? HTTPURLResponse, http.statusCode == 200,
                  let tempURL = tempURL else {
                completion(.failure(URLError(.badServerResponse)))
                return
            }
            do {
                let saved = try self.rawCache.storeDownloadedTempFile(tempURL, serverID: self.config.id, photo: photo)
                completion(.success(saved))
            } catch {
                completion(.failure(error))
            }
        }
        taskLock.lock()
        activeRawTask?.cancel()
        activeRawTask = task
        taskLock.unlock()
        task.resume()
    }

    private func validateHTTP(_ response: URLResponse) throws {
        guard let http = response as? HTTPURLResponse else {
            throw URLError(.badServerResponse)
        }
        if http.statusCode == 401 {
            throw NSError(domain: "RawHDRBridge", code: 401, userInfo: [NSLocalizedDescriptionKey: "Token 鉴权失败（401），请检查连接密钥"])
        }
        guard (200..<300).contains(http.statusCode) else {
            throw NSError(domain: "RawHDRBridge", code: http.statusCode, userInfo: [NSLocalizedDescriptionKey: "服务端返回 HTTP \(http.statusCode)"])
        }
    }

    private static func decodeOrientedThumbnailNSImage(from data: Data, exifOrientation: Int32, maxPixelSize: Int) -> NSImage? {
        guard let src = CGImageSourceCreateWithData(data as CFData, nil) else { return nil }
        let opts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageAlways: true,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
        ]
        guard let cg = CGImageSourceCreateThumbnailAtIndex(src, 0, opts as CFDictionary) else { return nil }
        // If JPEG lacked internal EXIF orientation tag, apply the header orientation explicitly
        let hasInternalOri = (CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any])?[kCGImagePropertyOrientation] != nil
        if !hasInternalOri && exifOrientation != 1, let rotated = applyOrientation(cg, orientation: exifOrientation) {
            return NSImage(cgImage: rotated, size: NSSize(width: rotated.width, height: rotated.height))
        }
        return NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
    }

    private static func applyOrientation(_ cg: CGImage, orientation: Int32) -> CGImage? {
        let ci = CIImage(cgImage: cg).oriented(forExifOrientation: orientation)
        let ctx = CIContext(options: [.useSoftwareRenderer: false])
        return ctx.createCGImage(ci, from: ci.extent)
    }
}
