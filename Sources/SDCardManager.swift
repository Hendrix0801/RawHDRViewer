import AppKit
import Foundation
import ImageIO

struct MediaSource: Hashable, Sendable {
    enum Kind: Hashable, Sendable {
        case sdCard(volumeURL: URL)
        case localFolder
    }

    let id: String
    let displayName: String
    let browseRootURL: URL   // e.g. /Volumes/SAMSUNG_64G/DCIM or a local root folder
    let kind: Kind

    var isRemovableVolume: Bool {
        if case .sdCard = kind { return true }
        return false
    }

    var ejectVolumeURL: URL? {
        if case .sdCard(let vol) = kind { return vol }
        return nil
    }
}

struct PhotoFolderItem: Hashable, Sendable {
    let url: URL
    let rawFolderName: String
    let displayTitle: String   // e.g. "2026-12-26" for Sony "11661226", or normal folder name
    let subtitle: String?      // e.g. "11661226" when parsed as Sony date folder
    let photoCount: Int
    let sortKey: String
    let modificationDate: Date
}

enum SonyFolderParser {
    /// Parses Sony DCF date-form folder names such as `10051101` (2025-11-01) or `11661226` (2026-12-26).
    /// Format: 3-digit folder number (100..999) + 1-digit year + 2-digit month + 2-digit day.
    static func parse(folderName: String, fallbackDate: Date) -> (title: String, subtitle: String?, sortKey: String) {
        let chars = Array(folderName)
        if chars.count == 8, chars.allSatisfy({ $0.isASCII && $0.isNumber }) {
            let folderNum = String(chars[0..<3])
            let yearDigit = Int(String(chars[3])) ?? 0
            let month = Int(String(chars[4..<6])) ?? 0
            let day = Int(String(chars[6..<8])) ?? 0

            if (1...12).contains(month) && (1...31).contains(day) {
                // Resolve decade cleanly against current year / modification date
                let cal = Calendar.current
                let refYear = cal.component(.year, from: fallbackDate)
                let currentYear = cal.component(.year, from: Date())
                // Pick the year ending in `yearDigit` closest to the valid reference window (2015..currentYear+1)
                let baseDecade = (min(max(refYear, 2015), currentYear + 1) / 10) * 10
                var candidates = [baseDecade - 10 + yearDigit, baseDecade + yearDigit, baseDecade + 10 + yearDigit]
                candidates = candidates.filter { $0 >= 2010 && $0 <= currentYear + 1 }
                let resolvedYear = candidates.min(by: { abs($0 - refYear) < abs($1 - refYear) }) ?? (2020 + yearDigit)

                let formattedDate = String(format: "%04d-%02d-%02d", resolvedYear, month, day)
                let sortKey = String(format: "%04d%02d%02d_%@", resolvedYear, month, day, folderNum)
                return (formattedDate, folderName, sortKey)
            }
        }
        return (folderName, nil, folderName.lowercased())
    }
}

final class SDCardManager {
    private let scanQueue = DispatchQueue(label: "com.hendrix.rawhdrviewer.sdscan", qos: .userInitiated)
    private var mountObservers: [NSObjectProtocol] = []
    var onVolumesChanged: (() -> Void)?

    init() {
        let nc = NSWorkspace.shared.notificationCenter
        let handler: (Notification) -> Void = { [weak self] _ in
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) {
                self?.onVolumesChanged?()
            }
        }
        mountObservers.append(nc.addObserver(forName: NSWorkspace.didMountNotification, object: nil, queue: .main, using: handler))
        mountObservers.append(nc.addObserver(forName: NSWorkspace.didUnmountNotification, object: nil, queue: .main, using: handler))
    }

    deinit {
        let nc = NSWorkspace.shared.notificationCenter
        for obs in mountObservers { nc.removeObserver(obs) }
    }

    /// Detects mounted camera SD / CFexpress cards (any external/removable volume containing a DCIM folder).
    func detectMountedCameraVolumes() -> [MediaSource] {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [
            .volumeNameKey,
            .volumeIsInternalKey,
            .volumeIsRemovableKey,
            .volumeIsEjectableKey,
            .volumeIsLocalKey
        ]
        guard let mounted = fm.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) else {
            return []
        }

        var results: [MediaSource] = []
        for volURL in mounted {
            let path = volURL.path
            if path == "/" || path.hasPrefix("/System") || path.hasPrefix("/Volumes/Recovery") {
                continue
            }
            let dcimURL = volURL.appendingPathComponent("DCIM", isDirectory: true)
            var isDir: ObjCBool = false
            guard fm.fileExists(atPath: dcimURL.path, isDirectory: &isDir), isDir.boolValue else {
                continue
            }
            let vals = try? volURL.resourceValues(forKeys: Set(keys))
            let name = vals?.volumeName ?? volURL.lastPathComponent
            results.append(MediaSource(
                id: "sd:\(volURL.path)",
                displayName: name,
                browseRootURL: dcimURL,
                kind: .sdCard(volumeURL: volURL)
            ))
        }
        return results.sorted { $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending }
    }

    /// Scans a root folder (such as `/Volumes/SAMSUNG_64G/DCIM` or any user archive directory) for photo subfolders.
    func scanFolders(in rootURL: URL, newestFirst: Bool, completion: @escaping @Sendable ([PhotoFolderItem]) -> Void) {
        scanQueue.async {
            let fm = FileManager.default
            var folders: [PhotoFolderItem] = []

            let directScan = RAWImageLoader.scanFolderForPhotos(folderURL: rootURL)
            if !directScan.urls.isEmpty {
                let modDate = (try? rootURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date.distantPast
                folders.append(PhotoFolderItem(
                    url: rootURL,
                    rawFolderName: rootURL.lastPathComponent,
                    displayTitle: rootURL.lastPathComponent,
                    subtitle: "当前目录",
                    photoCount: directScan.urls.count,
                    sortKey: "00000000_root",
                    modificationDate: modDate
                ))
            }

            if let entries = try? fm.contentsOfDirectory(
                at: rootURL,
                includingPropertiesForKeys: [.isDirectoryKey, .contentModificationDateKey, .creationDateKey],
                options: [.skipsHiddenFiles]
            ) {
                for entry in entries {
                    let vals = try? entry.resourceValues(forKeys: [.isDirectoryKey, .contentModificationDateKey, .creationDateKey])
                    guard vals?.isDirectory == true else { continue }

                    let scanned = RAWImageLoader.scanFolderForPhotos(folderURL: entry)
                    guard !scanned.urls.isEmpty else { continue }

                    let fallbackDate = vals?.creationDate ?? vals?.contentModificationDate ?? Date()
                    let parsed = SonyFolderParser.parse(folderName: entry.lastPathComponent, fallbackDate: fallbackDate)
                    folders.append(PhotoFolderItem(
                        url: entry,
                        rawFolderName: entry.lastPathComponent,
                        displayTitle: parsed.title,
                        subtitle: parsed.subtitle,
                        photoCount: scanned.urls.count,
                        sortKey: parsed.sortKey,
                        modificationDate: vals?.contentModificationDate ?? fallbackDate
                    ))
                }
            }

            folders.sort { lhs, rhs in
                if newestFirst {
                    return lhs.sortKey.localizedStandardCompare(rhs.sortKey) == .orderedDescending
                } else {
                    return lhs.sortKey.localizedStandardCompare(rhs.sortKey) == .orderedAscending
                }
            }

            DispatchQueue.main.async {
                completion(folders)
            }
        }
    }
}

// MARK: - Ultra-Fast Bounded Embedded Thumbnail Loader (<1ms per Sony .ARW, zero RAW sensor decode!)
final class EmbeddedThumbnailLoader: @unchecked Sendable {
    private let cache = NSCache<NSURL, NSImage>()
    private let queue = DispatchQueue(label: "com.hendrix.rawhdrviewer.thumbs", qos: .userInitiated, attributes: .concurrent)

    init() {
        cache.countLimit = 400
        cache.totalCostLimit = 60 * 1024 * 1024 // Strict 60 MB thumbnail memory cap
    }

    func cachedThumbnail(for url: URL) -> NSImage? {
        cache.object(forKey: url as NSURL)
    }

    func clearCache() {
        cache.removeAllObjects()
    }

    func loadThumbnail(for url: URL, maxPixelSize: Int = 320, completion: @escaping @MainActor @Sendable (URL, NSImage?) -> Void) {
        if let hit = cache.object(forKey: url as NSURL) {
            Task { @MainActor in completion(url, hit) }
            return
        }

        queue.async { [weak self] in
            guard let self = self else { return }
            if let hit = self.cache.object(forKey: url as NSURL) {
                Task { @MainActor in completion(url, hit) }
                return
            }

            guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
                Task { @MainActor in completion(url, nil) }
                return
            }

            // First try instant embedded EXIF JPEG thumbnail (zero RAW demosaic!)
            let fastOpts: [CFString: Any] = [
                kCGImageSourceCreateThumbnailFromImageIfAbsent: false,
                kCGImageSourceCreateThumbnailWithTransform: true,
                kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
            ]
            var cgThumb = CGImageSourceCreateThumbnailAtIndex(src, 0, fastOpts as CFDictionary)

            // Fallback only for non-RAW images that lack an embedded EXIF thumbnail (e.g. PNG)
            if cgThumb == nil && !RAWImageLoader.rawExtensions.contains(url.pathExtension.lowercased()) {
                let fallbackOpts: [CFString: Any] = [
                    kCGImageSourceCreateThumbnailFromImageAlways: true,
                    kCGImageSourceCreateThumbnailWithTransform: true,
                    kCGImageSourceThumbnailMaxPixelSize: maxPixelSize
                ]
                cgThumb = CGImageSourceCreateThumbnailAtIndex(src, 0, fallbackOpts as CFDictionary)
            }

            guard let cg = cgThumb else {
                Task { @MainActor in completion(url, nil) }
                return
            }

            let img = NSImage(cgImage: cg, size: NSSize(width: cg.width, height: cg.height))
            let cost = cg.width * cg.height * 4
            self.cache.setObject(img, forKey: url as NSURL, cost: cost)

            Task { @MainActor in
                completion(url, img)
            }
        }
    }
}
