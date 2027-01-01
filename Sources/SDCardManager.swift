import AppKit
import Foundation
import ImageIO

struct MediaSource: Hashable, Sendable {
    enum Kind: Hashable, Sendable {
        case sdCard(volumeURL: URL)
        case externalDrive(volumeURL: URL)
        case networkShare(volumeURL: URL)
        case remoteBridge(config: BridgeServerConfig)
        case localFolder
    }

    let id: String
    let displayName: String
    let browseRootURL: URL   // e.g. /Volumes/SONY A7M2/DCIM, /Volumes/MyPhotoSSD, bridge URL, or local folder
    let kind: Kind

    var isRemovableVolume: Bool {
        switch kind {
        case .sdCard, .externalDrive, .networkShare: return true
        case .remoteBridge, .localFolder: return false
        }
    }

    var ejectVolumeURL: URL? {
        switch kind {
        case .sdCard(let vol), .externalDrive(let vol), .networkShare(let vol): return vol
        case .remoteBridge, .localFolder: return nil
        }
    }

    var badgePrefix: String {
        switch kind {
        case .sdCard: return "SD 卡 · "
        case .externalDrive: return "硬盘 · "
        case .networkShare: return "局域网 · "
        case .remoteBridge: return "极速桥 · "
        case .localFolder: return "目录 · "
        }
    }

    var quickButtonTitle: String {
        switch kind {
        case .sdCard: return "读取 SD 卡：\(displayName)"
        case .externalDrive: return "读取移动硬盘：\(displayName)"
        case .networkShare: return "读取局域网：\(displayName)"
        case .remoteBridge: return "连接极速桥：\(displayName)"
        case .localFolder: return "打开目录：\(displayName)"
        }
    }
}

struct PhotoFolderItem: Hashable, Sendable {
    let url: URL
    let rawFolderName: String
    let displayTitle: String   // e.g. "2026-12-26", "京都清水寺 / RAW", "100NCZ_8", or album name
    let subtitle: String?      // e.g. "11661226", "2026/日本行 · ARW", "NEF · 2026-10-12"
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
                let cal = Calendar.current
                let refYear = cal.component(.year, from: fallbackDate)
                let currentYear = cal.component(.year, from: Date())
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

enum UniversalPhotoFolderFormatter {
    private static let genericContainerNames: Set<String> = [
        "raw", "raws", "arw", "nef", "raf", "cr2", "cr3", "dng", "orf", "rw2",
        "originals", "original", "photo", "photos", "dcim", "原图", "底片", "原始"
    ]

    /// Formats any discovered RAW/photo leaf directory into a clean title, ancestor/format subtitle,
    /// and accurate chronological sortKey across Sony, Nikon, Fujifilm, Canon, Leica, and custom HDD archives.
    static func format(
        folderURL: URL,
        relativeComponents: [String],
        dominantExtension: String?,
        latestPhotoDate: Date
    ) -> (title: String, subtitle: String?, sortKey: String) {
        let folderName = folderURL.lastPathComponent
        let extBadge = dominantExtension?.uppercased()

        // 1) Sony 8-digit DCF date folder (e.g. 11661226 -> "2026-12-26")
        let sonyParsed = SonyFolderParser.parse(folderName: folderName, fallbackDate: latestPhotoDate)
        if let sonyCode = sonyParsed.subtitle {
            let ancestors = Array(relativeComponents.dropLast())
            let subtitle: String
            if ancestors.isEmpty {
                subtitle = sonyCode
            } else {
                let prefix = compactBreadcrumb(ancestors)
                subtitle = "\(prefix) · \(sonyCode)"
            }
            return (sonyParsed.title, subtitle, sonyParsed.sortKey)
        }

        // 2) Generic container disambiguation (e.g. ".../京都清水寺/RAW/*.ARW" -> title "京都清水寺 / RAW")
        let displayTitle: String
        let ancestorSlice: [String]
        if genericContainerNames.contains(folderName.lowercased()), relativeComponents.count >= 2 {
            let parentName = relativeComponents[relativeComponents.count - 2]
            displayTitle = "\(parentName) / \(folderName)"
            ancestorSlice = Array(relativeComponents.dropLast(2))
        } else {
            displayTitle = folderName
            ancestorSlice = Array(relativeComponents.dropLast())
        }

        // 3) Build concise subtitle (relative path breadcrumb + RAW format badge or shoot date)
        var subtitleParts: [String] = []
        if !ancestorSlice.isEmpty {
            subtitleParts.append(compactBreadcrumb(ancestorSlice))
        }
        if let badge = extBadge, !badge.isEmpty {
            subtitleParts.append(badge)
        }
        if subtitleParts.count < 2, latestPhotoDate > Date(timeIntervalSince1970: 946_684_800) {
            subtitleParts.append(formatShortDate(latestPhotoDate))
        }
        let subtitle: String? = subtitleParts.isEmpty ? nil : subtitleParts.joined(separator: " · ")

        // 4) Chronological sortKey: explicit date in folder name (or parent if generic) > latest photo timestamp
        let explicitDateKey = extractExplicitDateKey(from: displayTitle)
            ?? extractExplicitDateKey(from: relativeComponents.joined(separator: "/"))
        let timestampKey = formatTimestampSortKey(latestPhotoDate)
        let primaryDateKey = explicitDateKey ?? timestampKey
        let sortKey = "\(primaryDateKey)_\(displayTitle.lowercased())"

        return (displayTitle, subtitle, sortKey)
    }

    private static func compactBreadcrumb(_ components: [String]) -> String {
        if components.count <= 2 {
            return components.joined(separator: "/")
        }
        return "…/" + components.suffix(2).joined(separator: "/")
    }

    private static func formatShortDate(_ date: Date) -> String {
        let cal = Calendar(identifier: .gregorian)
        let c = cal.dateComponents([.year, .month, .day], from: date)
        return String(format: "%04d-%02d-%02d", c.year ?? 2000, c.month ?? 1, c.day ?? 1)
    }

    private static func formatTimestampSortKey(_ date: Date) -> String {
        let cal = Calendar(identifier: .gregorian)
        let c = cal.dateComponents([.year, .month, .day, .hour, .minute, .second], from: date)
        return String(
            format: "%04d%02d%02d_%02d%02d%02d",
            c.year ?? 1970, c.month ?? 1, c.day ?? 1,
            c.hour ?? 0, c.minute ?? 0, c.second ?? 0
        )
    }

    /// Extracts YYYYMMDD from common folder names like "2026-05-01 杭州", "2025.11.15", or "20260430_Tokyo".
    private static func extractExplicitDateKey(from text: String) -> String? {
        let ns = text as NSString
        let range = NSRange(location: 0, length: ns.length)
        guard let regex = try? NSRegularExpression(pattern: "(20\\d{2})[-._/年]?(0[1-9]|1[0-2])[-._/月]?(0[1-9]|[12]\\d|3[01])") else {
            return nil
        }
        guard let match = regex.firstMatch(in: text, options: [], range: range), match.numberOfRanges == 4 else {
            return nil
        }
        let y = ns.substring(with: match.range(at: 1))
        let m = ns.substring(with: match.range(at: 2))
        let d = ns.substring(with: match.range(at: 3))
        return "\(y)\(m)\(d)_999999"
    }
}

final class SDCardManager {
    private let scanQueue = DispatchQueue(label: "com.hendrix.rawhdrviewer.sdscan", qos: .userInitiated)
    private var mountObservers: [NSObjectProtocol] = []
    var onVolumesChanged: (() -> Void)?

    /// Known OS, camera video-metadata, and developer junk directories pruned during recursive discovery.
    private static let ignoredDirectoryNames: Set<String> = [
        "system volume information",
        "$recycle.bin",
        "avf_info",
        "private",
        "mp_root",
        "misc",
        "backups.backupdb",
        "node_modules",
        "deriveddata",
        ".build",
        "library",
        "applications",
        "__macosx",
        "lost+found",
        "trash",
        "trashes"
    ]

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

    /// Detects ALL mounted camera SD/CFexpress cards (Sony, Nikon, Fuji, Canon, etc.) AND external SSDs/HDDs.
    func detectMountedCameraVolumes() -> [MediaSource] {
        let fm = FileManager.default
        let keys: [URLResourceKey] = [
            .volumeNameKey,
            .volumeIsInternalKey,
            .volumeIsRemovableKey,
            .volumeIsEjectableKey,
            .volumeIsLocalKey,
            .volumeIsBrowsableKey
        ]
        guard let mounted = fm.mountedVolumeURLs(includingResourceValuesForKeys: keys, options: [.skipHiddenVolumes]) else {
            return []
        }

        var sdCards: [MediaSource] = []
        var externalDrives: [MediaSource] = []
        var networkShares: [MediaSource] = []

        for volURL in mounted {
            let path = volURL.path
            if path == "/" || path.hasPrefix("/System") || path.hasPrefix("/Volumes/Recovery") || path.contains("Simulator") {
                continue
            }
            let vals = try? volURL.resourceValues(forKeys: Set(keys))
            if vals?.volumeIsBrowsable == false {
                continue
            }
            let isLocal = vals?.volumeIsLocal ?? true
            let isInternal = vals?.volumeIsInternal ?? false
            let isRemovable = vals?.volumeIsRemovable ?? false
            let isEjectable = vals?.volumeIsEjectable ?? false
            // Accept network shares (!isLocal), external drives (!isInternal), or removable/ejectable SDXC card readers
            guard !isLocal || !isInternal || isRemovable || isEjectable else {
                continue
            }

            let name = vals?.volumeName ?? volURL.lastPathComponent
            if !isLocal {
                networkShares.append(MediaSource(
                    id: "net:\(volURL.path)",
                    displayName: name,
                    browseRootURL: volURL,
                    kind: .networkShare(volumeURL: volURL)
                ))
                continue
            }

            let dcimURL = volURL.appendingPathComponent("DCIM", isDirectory: true)
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: dcimURL.path, isDirectory: &isDir), isDir.boolValue {
                sdCards.append(MediaSource(
                    id: "sd:\(volURL.path)",
                    displayName: name,
                    browseRootURL: dcimURL,
                    kind: .sdCard(volumeURL: volURL)
                ))
            } else {
                externalDrives.append(MediaSource(
                    id: "ext:\(volURL.path)",
                    displayName: name,
                    browseRootURL: volURL,
                    kind: .externalDrive(volumeURL: volURL)
                ))
            }
        }

        let byName: (MediaSource, MediaSource) -> Bool = {
            $0.displayName.localizedStandardCompare($1.displayName) == .orderedAscending
        }
        return sdCards.sorted(by: byName) + externalDrives.sorted(by: byName) + networkShares.sorted(by: byName)
    }

    /// Universal arbitrary-depth leaf-up RAW folder discovery algorithm:
    /// Walks any SD card (Sony/Nikon/Fuji/Canon/Leica), external SSD/HDD, or local archive up to `maxDepth`,
    /// locates every directory directly containing RAW photos, and surfaces those parent folders for rapid switching.
    /// Falls back cleanly to standard image folders if no RAW files exist anywhere under `rootURL`.
    func scanFolders(
        in rootURL: URL,
        newestFirst: Bool,
        maxDepth: Int = 8,
        completion: @escaping @Sendable ([PhotoFolderItem]) -> Void
    ) {
        scanQueue.async {
            let folders = Self.discoverPhotoFoldersSync(in: rootURL, newestFirst: newestFirst, maxDepth: maxDepth)
            DispatchQueue.main.async {
                completion(folders)
            }
        }
    }

    static func discoverPhotoFoldersSync(
        in rootURL: URL,
        newestFirst: Bool,
        maxDepth: Int = 8,
        maxDirectoriesVisited: Int = 4000
    ) -> [PhotoFolderItem] {
        let fm = FileManager.default
        let resourceKeys: [URLResourceKey] = [
            .isDirectoryKey,
            .isRegularFileKey,
            .isPackageKey,
            .isSymbolicLinkKey,
            .contentModificationDateKey,
            .creationDateKey
        ]

        var rawFolders: [PhotoFolderItem] = []
        var fallbackFolders: [PhotoFolderItem] = []

        // Iterative BFS queue: (directoryURL, relativePathComponentsFromRoot, depth)
        var queue: [(url: URL, rel: [String], depth: Int)] = [(rootURL, [], 0)]
        var head = 0
        var visitedCount = 0

        while head < queue.count && visitedCount < maxDirectoriesVisited {
            let current = queue[head]
            head += 1
            visitedCount += 1

            guard let entries = try? fm.contentsOfDirectory(
                at: current.url,
                includingPropertiesForKeys: resourceKeys,
                options: [.skipsHiddenFiles]
            ) else {
                continue
            }

            var rawCount = 0
            var rawExtCounts: [String: Int] = [:]
            var latestRawDate = Date.distantPast

            var fallbackCount = 0
            var fallbackExtCounts: [String: Int] = [:]
            var latestFallbackDate = Date.distantPast

            var childDirs: [(url: URL, name: String)] = []

            for entry in entries {
                let name = entry.lastPathComponent
                if name.hasPrefix(".") { continue }

                let vals = try? entry.resourceValues(forKeys: Set(resourceKeys))
                if vals?.isSymbolicLink == true { continue }

                if vals?.isDirectory == true {
                    if vals?.isPackage == true { continue }
                    if ignoredDirectoryNames.contains(name.lowercased()) { continue }
                    if current.depth < maxDepth {
                        childDirs.append((entry, name))
                    }
                    continue
                }

                let ext = entry.pathExtension.lowercased()
                guard !ext.isEmpty else { continue }

                if RAWImageLoader.rawExtensions.contains(ext) {
                    rawCount += 1
                    rawExtCounts[ext, default: 0] += 1
                    if let d = vals?.contentModificationDate ?? vals?.creationDate, d > latestRawDate {
                        latestRawDate = d
                    }
                } else if RAWImageLoader.fallbackImageExtensions.contains(ext) {
                    fallbackCount += 1
                    fallbackExtCounts[ext, default: 0] += 1
                    if let d = vals?.contentModificationDate ?? vals?.creationDate, d > latestFallbackDate {
                        latestFallbackDate = d
                    }
                }
            }

            // Enqueue subdirectories in natural order for deterministic traversal
            for child in childDirs {
                queue.append((child.url, current.rel + [child.name], current.depth + 1))
            }

            if rawCount > 0 {
                let dominantExt = rawExtCounts.max(by: { $0.value < $1.value })?.key
                let effectiveDate = (latestRawDate == Date.distantPast)
                    ? ((try? current.url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date.distantPast)
                    : latestRawDate
                let formatted = UniversalPhotoFolderFormatter.format(
                    folderURL: current.url,
                    relativeComponents: current.rel,
                    dominantExtension: dominantExt,
                    latestPhotoDate: effectiveDate
                )
                rawFolders.append(PhotoFolderItem(
                    url: current.url,
                    rawFolderName: current.url.lastPathComponent,
                    displayTitle: formatted.title,
                    subtitle: formatted.subtitle,
                    photoCount: rawCount,
                    sortKey: formatted.sortKey,
                    modificationDate: effectiveDate
                ))
            } else if fallbackCount > 0 {
                let dominantExt = fallbackExtCounts.max(by: { $0.value < $1.value })?.key
                let effectiveDate = (latestFallbackDate == Date.distantPast)
                    ? ((try? current.url.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? Date.distantPast)
                    : latestFallbackDate
                let formatted = UniversalPhotoFolderFormatter.format(
                    folderURL: current.url,
                    relativeComponents: current.rel,
                    dominantExtension: dominantExt,
                    latestPhotoDate: effectiveDate
                )
                fallbackFolders.append(PhotoFolderItem(
                    url: current.url,
                    rawFolderName: current.url.lastPathComponent,
                    displayTitle: formatted.title,
                    subtitle: formatted.subtitle,
                    photoCount: fallbackCount,
                    sortKey: formatted.sortKey,
                    modificationDate: effectiveDate
                ))
            }
        }

        // Leaf-up RAW priority: when any RAW shoot folders are found across the drive/tree,
        // surface ONLY those RAW folders so unrelated .png/.jpg icons/docs on a multi-purpose SSD never pollute the list!
        var selected = !rawFolders.isEmpty ? rawFolders : fallbackFolders
        selected.sort { lhs, rhs in
            if newestFirst {
                return lhs.sortKey.localizedStandardCompare(rhs.sortKey) == .orderedDescending
            } else {
                return lhs.sortKey.localizedStandardCompare(rhs.sortKey) == .orderedAscending
            }
        }
        return selected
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
