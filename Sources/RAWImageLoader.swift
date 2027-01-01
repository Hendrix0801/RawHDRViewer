import Foundation
import CoreImage
import CoreGraphics
import ImageIO
import Metal
import AppKit

struct LoadedPhoto: @unchecked Sendable {
    let url: URL
    let texture: MTLTexture
    let pixelWidth: Int
    let pixelHeight: Int
    let isPreview: Bool
    let isFullPixel: Bool
    let isRAW: Bool
    let peakLinearLuminance: Float
    let targetContentHeadroom: Float
    let cameraModel: String?
    let decodeMilliseconds: Double
}

struct PhotoCaptureInfoRow: Equatable, Sendable {
    let label: String
    let value: String
}

struct PhotoCaptureInfo: Equatable, Sendable {
    let fileName: String
    let fileMetaSummary: String
    let cameraModel: String?
    let lensModel: String?
    let isLikelyManualLens: Bool
    let exposurePills: [PhotoCaptureInfoRow] // e.g. 焦距 / 光圈 / 快门 / ISO (only non-empty items!)
    let rows: [PhotoCaptureInfoRow]
}

enum RAWLoaderError: LocalizedError {
    case unsupportedFile(String)
    case textureCreationFailed
    case renderFailed(String)

    var errorDescription: String? {
        switch self {
        case .unsupportedFile(let name):
            return "无法解码图像文件：\(name)"
        case .textureCreationFailed:
            return "无法分配 GPU 16-bit HDR 纹理"
        case .renderFailed(let msg):
            return "GPU 解码渲染失败：\(msg)"
        }
    }
}

final class RAWImageLoader: @unchecked Sendable {
    private let device: MTLDevice
    private let commandQueue: MTLCommandQueue
    private let ciContext: CIContext
    private let linearP3: CGColorSpace
    private let decodeQueue = DispatchQueue(label: "com.hendrix.rawhdrviewer.decode", qos: .userInitiated)
    private let prefetchQueue = DispatchQueue(label: "com.hendrix.rawhdrviewer.prefetch", qos: .utility)

    private let lock = NSLock()
    private var currentGeneration: UInt64 = 0
    private var prefetchGeneration: UInt64 = 0
    // Strictly bounded 2-slot full-pixel HDR texture cache (current + 1 prefetched neighbor)
    // Keeps RAM flat even when flipping through thousands of Sony .ARW photos!
    private var fullPixelCache: [URL: LoadedPhoto] = [:]
    private var displayPixelCache: [URL: LoadedPhoto] = [:]

    static let rawExtensions: Set<String> = [
        "arw", "srf", "sr2", "dng", "cr2", "cr3", "nef", "nrw",
        "raf", "orf", "rw2", "pef", "srw", "3fr", "fff", "iiq", "raw", "rwl"
    ]

    static let fallbackImageExtensions: Set<String> = [
        "hif", "heic", "heif", "avif", "jpg", "jpeg", "png", "tif", "tiff", "exr", "webp"
    ]

    // 适应窗口时最长边先解到 4096，足够覆盖 Retina 全屏；真正 1:1 再拉传感器全像素。
    static let displayMaxPixelSize = 4096

    static func scanFolderForPhotos(folderURL: URL) -> (urls: [URL], rawOnly: Bool) {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: folderURL,
            includingPropertiesForKeys: [.isRegularFileKey, .isHiddenKey],
            options: [.skipsHiddenFiles]
        ) else {
            return ([], true)
        }

        var rawFiles: [URL] = []
        var otherImages: [URL] = []
        for item in items {
            let ext = item.pathExtension.lowercased()
            if rawExtensions.contains(ext) {
                rawFiles.append(item)
            } else if fallbackImageExtensions.contains(ext) {
                otherImages.append(item)
            }
        }

        let naturalSort: (URL, URL) -> Bool = {
            $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
        }

        if !rawFiles.isEmpty {
            return (rawFiles.sorted(by: naturalSort), true)
        }
        return (otherImages.sorted(by: naturalSort), false)
    }

    init(device: MTLDevice, commandQueue: MTLCommandQueue) {
        self.device = device
        self.commandQueue = commandQueue
        self.linearP3 = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
        self.ciContext = CIContext(mtlDevice: device, options: [
            .workingColorSpace: linearP3,
            .outputColorSpace: linearP3,
            .workingFormat: CIFormat.RGBAh,
            .cacheIntermediates: false,
            .name: "RAWHDRFullPixelContext"
        ])
    }

    func nextGeneration() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        currentGeneration &+= 1
        return currentGeneration
    }

    func isCurrent(_ generation: UInt64) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return generation == currentGeneration
    }

    func cachedFullPixel(for url: URL) -> LoadedPhoto? {
        lock.lock()
        defer { lock.unlock() }
        return displayPixelCache[url]
    }

    private func storeCachedPhoto(_ photo: LoadedPhoto, keeping allowedURLs: Set<URL>) {
        lock.lock()
        defer { lock.unlock() }
        displayPixelCache[photo.url] = photo
        // 显示分辨率缓存只留当前张和预取邻张；全像素不进这个缓存。
        for key in Array(displayPixelCache.keys) where !allowedURLs.contains(key) {
            displayPixelCache.removeValue(forKey: key)
        }
        for key in Array(fullPixelCache.keys) where !allowedURLs.contains(key) {
            fullPixelCache.removeValue(forKey: key)
        }
    }

    func pruneCache(keeping allowedURLs: Set<URL>) {
        lock.lock()
        defer { lock.unlock() }
        for key in Array(displayPixelCache.keys) where !allowedURLs.contains(key) {
            displayPixelCache.removeValue(forKey: key)
        }
        for key in Array(fullPixelCache.keys) where !allowedURLs.contains(key) {
            fullPixelCache.removeValue(forKey: key)
        }
    }

    func releaseFullPixel(for url: URL) {
        lock.lock()
        defer { lock.unlock() }
        fullPixelCache.removeValue(forKey: url)
    }

    /// Converts a fast (~450 KB) embedded JPEG preview fetched from the Rust LAN Bridge into
    /// a GPU Metal texture with exact EXIF orientation so portrait photos never flash landscape.
    func buildRemotePreviewPhoto(
        cgImage: CGImage,
        orientation: Int32,
        originalWidth: Int,
        originalHeight: Int,
        virtualURL: URL,
        isRAW: Bool
    ) -> LoadedPhoto? {
        var ci = CIImage(cgImage: cgImage)
        if orientation != 1 {
            ci = ci.oriented(forExifOrientation: orientation)
        }
        guard let rendered = try? renderCIImageToTexture(ci, generateMipmaps: false, measurePeak: false) else {
            return nil
        }
        var dispW = originalWidth > 0 ? originalWidth : rendered.width
        var dispH = originalHeight > 0 ? originalHeight : rendered.height
        if originalWidth > 0 && originalHeight > 0 {
            let needsSwap = (orientation == 5 || orientation == 6 || orientation == 7 || orientation == 8)
            if needsSwap && dispW > dispH {
                swap(&dispW, &dispH)
            }
        }
        return LoadedPhoto(
            url: virtualURL,
            texture: rendered.texture,
            pixelWidth: dispW,
            pixelHeight: dispH,
            isPreview: true,
            isFullPixel: false,
            isRAW: isRAW,
            peakLinearLuminance: 1.0,
            targetContentHeadroom: 1.0,
            cameraModel: nil,
            decodeMilliseconds: 0
        )
    }

    /// Decodes a locally cached remote RAW file on M4 NVMe using Apple's full CIRAWFilter XDR HDR pipeline,
    /// presenting the resulting LoadedPhoto under its virtual bridge URL so the canvas upgrades smoothly.
    func loadCachedRemotePhoto(
        localFileURL: URL,
        virtualURL: URL,
        onPreview: @escaping @Sendable (LoadedPhoto) -> Void,
        onFullPixel: @escaping @Sendable (Result<LoadedPhoto, Error>) -> Void
    ) {
        loadPhoto(
            url: localFileURL,
            neighborToKeep: nil,
            onPreview: { p in
                let mapped = LoadedPhoto(
                    url: virtualURL,
                    texture: p.texture,
                    pixelWidth: p.pixelWidth,
                    pixelHeight: p.pixelHeight,
                    isPreview: p.isPreview,
                    isFullPixel: p.isFullPixel,
                    isRAW: p.isRAW,
                    peakLinearLuminance: p.peakLinearLuminance,
                    targetContentHeadroom: p.targetContentHeadroom,
                    cameraModel: p.cameraModel,
                    decodeMilliseconds: p.decodeMilliseconds
                )
                onPreview(mapped)
            },
            onFullPixel: { res in
                switch res {
                case .success(let p):
                    let mapped = LoadedPhoto(
                        url: virtualURL,
                        texture: p.texture,
                        pixelWidth: p.pixelWidth,
                        pixelHeight: p.pixelHeight,
                        isPreview: p.isPreview,
                        isFullPixel: p.isFullPixel,
                        isRAW: p.isRAW,
                        peakLinearLuminance: p.peakLinearLuminance,
                        targetContentHeadroom: p.targetContentHeadroom,
                        cameraModel: p.cameraModel,
                        decodeMilliseconds: p.decodeMilliseconds
                    )
                    onFullPixel(.success(mapped))
                case .failure(let err):
                    onFullPixel(.failure(err))
                }
            }
        )
    }

    func cancelPrefetch() {
        lock.lock()
        defer { lock.unlock() }
        prefetchGeneration &+= 1
    }

    func prefetchFullPixel(url: URL, keepingWith currentURL: URL) {
        lock.lock()
        if displayPixelCache[url] != nil {
            lock.unlock()
            return
        }
        prefetchGeneration &+= 1
        let pGen = prefetchGeneration
        let activeMainGen = currentGeneration
        lock.unlock()

        prefetchQueue.async { [weak self] in
            guard let self = self else { return }
            self.lock.lock()
            let stillValid = (self.prefetchGeneration == pGen && self.currentGeneration == activeMainGen)
            self.lock.unlock()
            guard stillValid else { return }

            let ext = url.pathExtension.lowercased()
            let looksLikeRAW = Self.rawExtensions.contains(ext)
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }

            let (metaWidth, metaHeight, cameraModel) = self.readMetadata(url: url)
            let start = CFAbsoluteTimeGetCurrent()
            let rawFilter = looksLikeRAW ? CIRAWFilter(imageURL: url) : nil
            let scaleFactor = self.displayScaleFactor(width: metaWidth, height: metaHeight)
            guard let (fullCI, isRAWDecoded, reportedHeadroom) = try? self.buildFullPixelHDRCIImage(
                url: url,
                preferRAW: looksLikeRAW,
                rawFilter: rawFilter,
                scaleFactor: scaleFactor
            ) else { return }

            self.lock.lock()
            let stillValid2 = (self.prefetchGeneration == pGen && self.currentGeneration == activeMainGen)
            self.lock.unlock()
            guard stillValid2 else { return }

            guard let rendered = try? self.renderCIImageToTexture(
                fullCI,
                generateMipmaps: true,
                measurePeak: true
            ) else {
                self.ciContext.clearCaches()
                return
            }
            self.ciContext.clearCaches()

            let measuredPeak = rendered.peakLuminance
            let effectiveHeadroom: Float
            if measuredPeak > 1.04 || reportedHeadroom > 1.04 {
                let baseHeadroom = max(measuredPeak, reportedHeadroom)
                effectiveHeadroom = (isRAWDecoded && measuredPeak > 1.15)
                    ? min(max(baseHeadroom, 4.93), 8.0)
                    : min(max(baseHeadroom, 1.0), 8.0)
            } else {
                effectiveHeadroom = 1.0
            }

            let photo = LoadedPhoto(
                url: url,
                texture: rendered.texture,
                pixelWidth: metaWidth > 0 ? metaWidth : rendered.width,
                pixelHeight: metaHeight > 0 ? metaHeight : rendered.height,
                isPreview: false,
                isFullPixel: scaleFactor >= 0.999,
                isRAW: isRAWDecoded,
                peakLinearLuminance: max(measuredPeak, reportedHeadroom),
                targetContentHeadroom: effectiveHeadroom,
                cameraModel: cameraModel,
                decodeMilliseconds: (CFAbsoluteTimeGetCurrent() - start) * 1000.0
            )

            self.lock.lock()
            if self.prefetchGeneration == pGen && self.currentGeneration == activeMainGen {
                self.displayPixelCache[url] = photo
                let keep: Set<URL> = [currentURL, url]
                for key in Array(self.displayPixelCache.keys) where !keep.contains(key) {
                    self.displayPixelCache.removeValue(forKey: key)
                }
            }
            self.lock.unlock()
        }
    }

    func loadPhoto(
        url: URL,
        neighborToKeep: URL? = nil,
        onPreview: @escaping @Sendable (LoadedPhoto) -> Void,
        onFullPixel: @escaping @Sendable (Result<LoadedPhoto, Error>) -> Void
    ) {
        let gen = nextGeneration()
        cancelPrefetch()

        let keepSet: Set<URL> = neighborToKeep.map { [url, $0] } ?? [url]

        // Instant <1ms VRAM cache hit if prefetched!
        if let cached = cachedFullPixel(for: url) {
            pruneCache(keeping: keepSet)
            onFullPixel(.success(cached))
            return
        }
        pruneCache(keeping: keepSet)

        decodeQueue.async { [weak self] in
            guard let self = self, self.isCurrent(gen) else { return }
            let startTime = CFAbsoluteTimeGetCurrent()
            let ext = url.pathExtension.lowercased()
            let looksLikeRAW = Self.rawExtensions.contains(ext)

            let scoped = url.startAccessingSecurityScopedResource()
            defer {
                if scoped { url.stopAccessingSecurityScopedResource() }
            }

            let (metaWidth, metaHeight, cameraModel) = self.readMetadata(url: url)
            // 同一次打开里先取预览、再取全像素，避免 CIRAWFilter 把同一张 RAW 解两遍。
            let rawFilter = looksLikeRAW ? CIRAWFilter(imageURL: url) : nil

            // STAGE 1: Fast embedded preview (< 15ms) while immediately requesting XDR panel ramp for RAW
            if looksLikeRAW, let previewCI = self.extractFastPreview(url: url, rawFilter: rawFilter), self.isCurrent(gen) {
                if let previewTex = try? self.renderCIImageToTexture(
                    previewCI,
                    generateMipmaps: true,
                    measurePeak: false
                ) {
                    let previewElapsed = (CFAbsoluteTimeGetCurrent() - startTime) * 1000.0
                    // Ensure preview dimensions strictly match preview texture orientation so portrait photos never flash landscape
                    let useMetaSize = metaWidth > 0 && metaHeight > 0 &&
                        ((metaWidth >= metaHeight) == (previewTex.width >= previewTex.height))
                    let previewPhoto = LoadedPhoto(
                        url: url,
                        texture: previewTex.texture,
                        pixelWidth: useMetaSize ? metaWidth : previewTex.width,
                        pixelHeight: useMetaSize ? metaHeight : previewTex.height,
                        isPreview: true,
                        isFullPixel: false,
                        isRAW: true,
                        peakLinearLuminance: 1.0,
                        targetContentHeadroom: 4.93, // Pre-warm XDR Mini-LED backlight immediately while full RAW decodes!
                        cameraModel: cameraModel,
                        decodeMilliseconds: previewElapsed
                    )
                    if self.isCurrent(gen) {
                        onPreview(previewPhoto)
                    }
                }
            }

            guard self.isCurrent(gen) else { return }

            // STAGE 2: 先解显示分辨率 HDR。24MP 全图留给接近 1:1 的时候再拉。
            let fullStart = CFAbsoluteTimeGetCurrent()
            let scaleFactor = self.displayScaleFactor(width: metaWidth, height: metaHeight)
            do {
                let (fullCI, isRAWDecoded, reportedHeadroom) = try self.buildFullPixelHDRCIImage(
                    url: url,
                    preferRAW: looksLikeRAW,
                    rawFilter: rawFilter,
                    scaleFactor: scaleFactor
                )
                guard self.isCurrent(gen) else { return }

                let rendered = try self.renderCIImageToTexture(
                    fullCI,
                    generateMipmaps: true,
                    measurePeak: true
                )
                guard self.isCurrent(gen) else { return }

                // Determine optimal content headroom for CAMetalLayer.contentsHeadroom (matching Preview.app's ~4.93x XDR target)
                let measuredPeak = rendered.peakLuminance
                let effectiveHeadroom: Float
                if measuredPeak > 1.04 || reportedHeadroom > 1.04 {
                    // Use true local peak without dilution; ensure at least Apple's default HDR headroom (~4.93x) when HDR highlights exist
                    let baseHeadroom = max(measuredPeak, reportedHeadroom)
                    if isRAWDecoded && measuredPeak > 1.15 {
                        effectiveHeadroom = min(max(baseHeadroom, 4.93), 8.0)
                    } else {
                        effectiveHeadroom = min(max(baseHeadroom, 1.0), 8.0)
                    }
                } else {
                    effectiveHeadroom = 1.0
                }

                let fullElapsed = (CFAbsoluteTimeGetCurrent() - fullStart) * 1000.0
                let photo = LoadedPhoto(
                    url: url,
                    texture: rendered.texture,
                    pixelWidth: metaWidth > 0 ? metaWidth : rendered.width,
                    pixelHeight: metaHeight > 0 ? metaHeight : rendered.height,
                    isPreview: false,
                    isFullPixel: scaleFactor >= 0.999,
                    isRAW: isRAWDecoded,
                    peakLinearLuminance: max(measuredPeak, reportedHeadroom),
                    targetContentHeadroom: effectiveHeadroom,
                    cameraModel: cameraModel,
                    decodeMilliseconds: fullElapsed
                )
                self.storeCachedPhoto(photo, keeping: keepSet)
                // 纹理已经进 GPU，立刻丢掉 Core Image 中间表面，避免峰值过后还挂着可回收大图。
                self.ciContext.clearCaches()
                onFullPixel(.success(photo))
            } catch {
                self.ciContext.clearCaches()
                guard self.isCurrent(gen) else { return }
                onFullPixel(.failure(error))
            }
        }
    }

    func requestFullPixel(
        url: URL,
        onFullPixel: @escaping @Sendable (Result<LoadedPhoto, Error>) -> Void
    ) {
        lock.lock()
        if let cached = fullPixelCache[url], cached.isFullPixel {
            lock.unlock()
            onFullPixel(.success(cached))
            return
        }
        lock.unlock()

        let gen = currentGenerationSnapshot()
        decodeQueue.async { [weak self] in
            guard let self = self, self.isCurrent(gen) else { return }
            let ext = url.pathExtension.lowercased()
            let looksLikeRAW = Self.rawExtensions.contains(ext)
            let scoped = url.startAccessingSecurityScopedResource()
            defer { if scoped { url.stopAccessingSecurityScopedResource() } }

            let (metaWidth, metaHeight, cameraModel) = self.readMetadata(url: url)
            let rawFilter = looksLikeRAW ? CIRAWFilter(imageURL: url) : nil
            let start = CFAbsoluteTimeGetCurrent()
            do {
                let (fullCI, isRAWDecoded, reportedHeadroom) = try self.buildFullPixelHDRCIImage(
                    url: url,
                    preferRAW: looksLikeRAW,
                    rawFilter: rawFilter,
                    scaleFactor: 1.0
                )
                guard self.isCurrent(gen) else { return }
                let rendered = try self.renderCIImageToTexture(
                    fullCI,
                    generateMipmaps: true,
                    measurePeak: true
                )
                guard self.isCurrent(gen) else { return }

                let measuredPeak = rendered.peakLuminance
                let effectiveHeadroom: Float
                if measuredPeak > 1.04 || reportedHeadroom > 1.04 {
                    let baseHeadroom = max(measuredPeak, reportedHeadroom)
                    if isRAWDecoded && measuredPeak > 1.15 {
                        effectiveHeadroom = min(max(baseHeadroom, 4.93), 8.0)
                    } else {
                        effectiveHeadroom = min(max(baseHeadroom, 1.0), 8.0)
                    }
                } else {
                    effectiveHeadroom = 1.0
                }

                let photo = LoadedPhoto(
                    url: url,
                    texture: rendered.texture,
                    pixelWidth: metaWidth > 0 ? metaWidth : rendered.width,
                    pixelHeight: metaHeight > 0 ? metaHeight : rendered.height,
                    isPreview: false,
                    isFullPixel: true,
                    isRAW: isRAWDecoded,
                    peakLinearLuminance: max(measuredPeak, reportedHeadroom),
                    targetContentHeadroom: effectiveHeadroom,
                    cameraModel: cameraModel,
                    decodeMilliseconds: (CFAbsoluteTimeGetCurrent() - start) * 1000.0
                )
                // 全像素单独缓存，显示分辨率纹理继续留着，缩回适应窗口时可以立刻换回去。
                self.lock.lock()
                self.fullPixelCache[url] = photo
                self.lock.unlock()
                self.ciContext.clearCaches()
                onFullPixel(.success(photo))
            } catch {
                self.ciContext.clearCaches()
                guard self.isCurrent(gen) else { return }
                onFullPixel(.failure(error))
            }
        }
    }

    private func currentGenerationSnapshot() -> UInt64 {
        lock.lock()
        defer { lock.unlock() }
        return currentGeneration
    }

    private func displayScaleFactor(width: Int, height: Int) -> Float {
        let longest = max(width, height)
        guard longest > Self.displayMaxPixelSize else { return 1.0 }
        return Float(Self.displayMaxPixelSize) / Float(longest)
    }

    private func scaledCIImage(_ image: CIImage, scaleFactor: Float) -> CIImage {
        guard scaleFactor < 0.999 else { return image }
        return image.transformed(by: CGAffineTransform(scaleX: CGFloat(scaleFactor), y: CGFloat(scaleFactor)))
    }

    private static func extractExifOrientation(from props: [CFString: Any]?) -> CGImagePropertyOrientation {
        if let num = props?[kCGImagePropertyOrientation] as? NSNumber,
           let orient = CGImagePropertyOrientation(rawValue: num.uint32Value) {
            return orient
        }
        if let tiff = props?[kCGImagePropertyTIFFDictionary] as? [CFString: Any],
           let num = tiff[kCGImagePropertyTIFFOrientation] as? NSNumber,
           let orient = CGImagePropertyOrientation(rawValue: num.uint32Value) {
            return orient
        }
        return .up
    }

    private func readMetadata(url: URL) -> (width: Int, height: Int, camera: String?) {
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else {
            return (0, 0, nil)
        }
        var w = (props[kCGImagePropertyPixelWidth] as? NSNumber)?.intValue ?? 0
        var h = (props[kCGImagePropertyPixelHeight] as? NSNumber)?.intValue ?? 0
        let orient = Self.extractExifOrientation(from: props)
        switch orient {
        case .leftMirrored, .right, .rightMirrored, .left:
            swap(&w, &h)
        default:
            break
        }
        var model: String? = nil
        if let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any] {
            let make = (tiff[kCGImagePropertyTIFFMake] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            let mod = (tiff[kCGImagePropertyTIFFModel] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
            if let mod = mod, !mod.isEmpty {
                if let make = make, !make.isEmpty, !mod.localizedCaseInsensitiveContains(make) {
                    model = "\(make) \(mod)"
                } else {
                    model = mod
                }
            }
        }
        return (w, h, model)
    }

    private func extractFastPreview(url: URL, rawFilter: CIRAWFilter?) -> CIImage? {
        if let rawFilter = rawFilter,
           var preview = rawFilter.previewImage,
           preview.extent.width > 64 && preview.extent.height > 64 {
            // CIRAWFilter.previewImage returns the unrotated sensor-orientation embedded JPEG!
            // Apply rawFilter.orientation whenever preview still matches raw unrotated sensor orientation.
            let orient = rawFilter.orientation
            if orient != .up {
                let previewHasPropOrient = (preview.properties[kCGImagePropertyOrientation as String] as? NSNumber)?.uint32Value ?? 1
                let native = rawFilter.nativeSize
                let needsSwap = (orient == .left || orient == .right || orient == .leftMirrored || orient == .rightMirrored)
                let previewIsLandscape = preview.extent.width >= preview.extent.height
                let nativeIsLandscape = native.width >= native.height
                if !needsSwap || (previewIsLandscape == nativeIsLandscape) || previewHasPropOrient != 1 {
                    preview = preview.oriented(orient)
                }
            }
            return preview
        }
        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary) else {
            return nil
        }
        let thumbOpts: [CFString: Any] = [
            kCGImageSourceCreateThumbnailFromImageIfAbsent: false,
            kCGImageSourceCreateThumbnailWithTransform: true,
            kCGImageSourceThumbnailMaxPixelSize: 2560
        ]
        guard let cgThumb = CGImageSourceCreateThumbnailAtIndex(src, 0, thumbOpts as CFDictionary) else {
            return nil
        }
        return CIImage(cgImage: cgThumb)
    }

    private func buildFullPixelHDRCIImage(
        url: URL,
        preferRAW: Bool,
        rawFilter: CIRAWFilter?,
        scaleFactor: Float
    ) throws -> (CIImage, Bool, Float) {
        // Path A: Apple RAW 引擎。scaleFactor=1 才是传感器全像素；显示阶段用更小比例压内存。
        if preferRAW, let rawFilter = rawFilter ?? CIRAWFilter(imageURL: url) {
            rawFilter.scaleFactor = scaleFactor
            rawFilter.isDraftModeEnabled = false       // Full precision demosaic
            rawFilter.isGamutMappingEnabled = true
            rawFilter.extendedDynamicRangeAmount = 2.0 // Maximum extended dynamic range sensor highlights (> 1.0 .. ~6.0+)

            if rawFilter.isLensCorrectionSupported {
                rawFilter.isLensCorrectionEnabled = true
            }
            if #available(macOS 26.0, *) {
                // MUST keep highlight recovery ENABLED! Without it, Bayer green channel saturates ~1 stop earlier
                // than white-balanced R & B on blown sunlit areas, turning pure white highlights neon magenta/pink!
                if rawFilter.isHighlightRecoverySupported {
                    rawFilter.isHighlightRecoveryEnabled = true
                }
            }

            if let out = rawFilter.outputImage, out.extent.width > 1 && out.extent.height > 1 {
                return (out, true, 4.93)
            }

            if #available(macOS 27.0, *) {
                let sem = DispatchSemaphore(value: 0)
                _ = rawFilter.downloadResources(timeout: 5.0) { _ in
                    sem.signal()
                }
                _ = sem.wait(timeout: .now() + 5.5)
                if let out = rawFilter.outputImage, out.extent.width > 1 && out.extent.height > 1 {
                    return (out, true, 4.93)
                }
            }

            for ver in rawFilter.supportedDecoderVersions.reversed() {
                rawFilter.decoderVersion = ver
                if let out = rawFilter.outputImage, out.extent.width > 1 && out.extent.height > 1 {
                    return (out, true, 4.93)
                }
            }
        }

        // Path B: ImageIO kCGImageSourceDecodeToHDR (Preview.app's exact HDR pipeline for Gain-Map JPEG/HEIC, 10-bit Sony HIF, EXR, and fallback RAW)
        if let src = CGImageSourceCreateWithURL(url as CFURL, nil) {
            let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any]
            let orient = Self.extractExifOrientation(from: props)

            let hdrOpts: [CFString: Any] = [
                kCGImageSourceShouldCacheImmediately: true,
                kCGImageSourceShouldAllowFloat: true,
                kCGImageSourceDecodeRequest: kCGImageSourceDecodeToHDR
            ]
            if let cgImg = CGImageSourceCreateImageAtIndex(src, 0, hdrOpts as CFDictionary) {
                let cgHeadroom = Float(cgImg.contentHeadroom)
                var ci = CIImage(cgImage: cgImg, options: [.toneMapHDRtoSDR: false])
                if orient != .up {
                    ci = ci.oriented(orient)
                }
                if ci.extent.width > 1 && ci.extent.height > 1 {
                    return (self.scaledCIImage(ci, scaleFactor: scaleFactor), preferRAW, max(1.0, cgHeadroom))
                }
            }
        }

        // Path C: Direct CIImage expandToHDR fallback
        if let ci = CIImage(contentsOf: url, options: [.applyOrientationProperty: true, .expandToHDR: true, .toneMapHDRtoSDR: false]),
           ci.extent.width > 1 && ci.extent.height > 1 {
            return (self.scaledCIImage(ci, scaleFactor: scaleFactor), preferRAW, max(1.0, Float(ci.contentHeadroom)))
        }

        throw RAWLoaderError.unsupportedFile(url.lastPathComponent)
    }

    private func renderCIImageToTexture(
        _ inputImage: CIImage,
        generateMipmaps: Bool,
        measurePeak: Bool
    ) throws -> (texture: MTLTexture, width: Int, height: Int, peakLuminance: Float) {
        let rawExtent = inputImage.extent.integral
        var normalized = inputImage
        if rawExtent.minX != 0 || rawExtent.minY != 0 {
            normalized = normalized.transformed(
                by: CGAffineTransform(translationX: -rawExtent.minX, y: -rawExtent.minY)
            )
        }

        var targetW = Int(rawExtent.width)
        var targetH = Int(rawExtent.height)
        guard targetW > 0 && targetH > 0 else {
            throw RAWLoaderError.unsupportedFile("尺寸无效")
        }

        let maxDim = 16384
        if targetW > maxDim || targetH > maxDim {
            let scale = Double(maxDim) / Double(max(targetW, targetH))
            normalized = normalized.transformed(by: CGAffineTransform(scaleX: scale, y: scale))
            targetW = min(maxDim, max(1, Int(round(Double(targetW) * scale))))
            targetH = min(maxDim, max(1, Int(round(Double(targetH) * scale))))
        }

        let mipLevels = generateMipmaps ? (Int(floor(log2(Double(max(targetW, targetH))))) + 1) : 1

        let desc = MTLTextureDescriptor.texture2DDescriptor(
            pixelFormat: .rgba16Float,
            width: targetW,
            height: targetH,
            mipmapped: generateMipmaps
        )
        desc.mipmapLevelCount = mipLevels
        desc.storageMode = .private
        desc.usage = [.shaderRead, .shaderWrite, .renderTarget]

        guard let texture = device.makeTexture(descriptor: desc) else {
            throw RAWLoaderError.textureCreationFailed
        }

        // Render in 3072x3072 tiles (~72 MB per tile, safely below CoreImage's 256 MB maxRenderLoad)
        let tileSize = 3072
        for ty in stride(from: 0, to: targetH, by: tileSize) {
            let th = min(tileSize, targetH - ty)
            for tx in stride(from: 0, to: targetW, by: tileSize) {
                let tw = min(tileSize, targetW - tx)
                let tileRect = CGRect(x: tx, y: ty, width: tw, height: th)

                let dest = CIRenderDestination(mtlTexture: texture, commandBuffer: nil)
                dest.isFlipped = true
                dest.colorSpace = linearP3

                do {
                    let task = try ciContext.startTask(
                        toRender: normalized,
                        from: tileRect,
                        to: dest,
                        at: CGPoint(x: tx, y: ty)
                    )
                    try task.waitUntilCompleted()
                } catch {
                    throw RAWLoaderError.renderFailed(error.localizedDescription)
                }
            }
        }

        var peakLum: Float = 1.0
        if let cmdBuf = commandQueue.makeCommandBuffer() {
            if generateMipmaps && mipLevels > 1, let blit = cmdBuf.makeBlitCommandEncoder() {
                blit.generateMipmaps(for: texture)
                blit.endEncoding()
            }

            var probeBuffer: MTLBuffer? = nil
            var probeW = 0
            var probeH = 0
            var probeBytesPerRow = 0

            if measurePeak && mipLevels > 1 {
                // Sample a finer ~512px mip level so small specular highlights (sun glints, neon lights, catchlights)
                // aren't averaged away! (~512x340 float16 = ~1.3 MB fast readback, < 0.25ms on M4)
                var chosenLevel = 0
                for lvl in 0..<mipLevels {
                    let mw = max(1, targetW >> lvl)
                    let mh = max(1, targetH >> lvl)
                    chosenLevel = lvl
                    if max(mw, mh) <= 640 { break }
                }
                probeW = max(1, targetW >> chosenLevel)
                probeH = max(1, targetH >> chosenLevel)
                probeBytesPerRow = ((probeW * 8 + 255) / 256) * 256
                if let buf = device.makeBuffer(length: probeBytesPerRow * probeH, options: .storageModeShared),
                   let blit = cmdBuf.makeBlitCommandEncoder() {
                    blit.copy(
                        from: texture,
                        sourceSlice: 0,
                        sourceLevel: chosenLevel,
                        sourceOrigin: MTLOrigin(x: 0, y: 0, z: 0),
                        sourceSize: MTLSize(width: probeW, height: probeH, depth: 1),
                        to: buf,
                        destinationOffset: 0,
                        destinationBytesPerRow: probeBytesPerRow,
                        destinationBytesPerImage: probeBytesPerRow * probeH
                    )
                    blit.endEncoding()
                    probeBuffer = buf
                }
            }

            cmdBuf.commit()
            cmdBuf.waitUntilCompleted()

            if let buf = probeBuffer {
                let rawPtr = buf.contents()
                var maxVal: Float = 1.0
                for row in 0..<probeH {
                    let rowPtr = rawPtr.advanced(by: row * probeBytesPerRow).assumingMemoryBound(to: Float16.self)
                    for col in 0..<probeW {
                        let base = col * 4
                        let r = Float(rowPtr[base])
                        let g = Float(rowPtr[base + 1])
                        let b = Float(rowPtr[base + 2])
                        let m = max(r, max(g, b))
                        if m.isFinite && m > maxVal {
                            maxVal = m
                        }
                    }
                }
                peakLum = maxVal
            }
        }

        return (texture, targetW, targetH, peakLum)
    }

    func readCaptureInfo(url: URL, peakHDR: Float? = nil) -> PhotoCaptureInfo {
        let fileName = url.lastPathComponent
        let extUpper = url.pathExtension.uppercased()
        let sizeBytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize).map { UInt64(max(0, $0)) }

        guard let src = CGImageSourceCreateWithURL(url as CFURL, [kCGImageSourceShouldCache: false] as CFDictionary),
              let props = CGImageSourceCopyPropertiesAtIndex(src, 0, nil) as? [CFString: Any] else {
            return Self.makeBasicCaptureInfo(
                fileName: fileName,
                ext: extUpper,
                sizeBytes: sizeBytes,
                width: 0,
                height: 0,
                peakHDR: peakHDR,
                statusNote: nil
            )
        }

        let tiff = props[kCGImagePropertyTIFFDictionary] as? [CFString: Any]
        let exif = props[kCGImagePropertyExifDictionary] as? [CFString: Any]
        let exifAux = props[kCGImagePropertyExifAuxDictionary] as? [CFString: Any]

        var rows: [PhotoCaptureInfoRow] = []
        var pills: [PhotoCaptureInfoRow] = []

        // 1) Camera Body
        let make = cleanedText(tiff?[kCGImagePropertyTIFFMake] as? String)
        let model = cleanedText(tiff?[kCGImagePropertyTIFFModel] as? String)
        let cameraFull: String?
        if let model {
            if let make, !model.localizedCaseInsensitiveContains(make) {
                cameraFull = "\(make) \(model)"
            } else {
                cameraFull = model
            }
        } else {
            cameraFull = make
        }
        if let cameraFull {
            rows.append(PhotoCaptureInfoRow(label: "机身", value: cameraFull))
        }

        // 2) Lens (filters out manual-lens placeholders like "----" / "0mm F0.0")
        let lensModel = cleanedLensText(exif?[kCGImagePropertyExifLensModel] as? String)
            ?? cleanedLensText(exifAux?[kCGImagePropertyExifAuxLensModel] as? String)
        if let lensModel {
            rows.append(PhotoCaptureInfoRow(label: "镜头", value: lensModel))
        }

        // 3) Exposure Triangle + Focal Length
        let focalLength = positiveNumber(exif?[kCGImagePropertyExifFocalLength])
        let focal35 = positiveNumber(exif?[kCGImagePropertyExifFocalLenIn35mmFilm])
        let aperture = positiveNumber(exif?[kCGImagePropertyExifFNumber])
        let exposureTime = positiveNumber(exif?[kCGImagePropertyExifExposureTime])
        let iso = firstISO(exif?[kCGImagePropertyExifISOSpeedRatings])

        if let focalLength {
            let formatted = formatFocalLength(focalLength)
            pills.append(PhotoCaptureInfoRow(label: "焦距", value: formatted))
            if let focal35, abs(focal35 - focalLength) >= 1.0 {
                rows.append(PhotoCaptureInfoRow(label: "焦距", value: "\(formatted)（等效 \(formatFocalLength(focal35))）"))
            } else {
                rows.append(PhotoCaptureInfoRow(label: "焦距", value: formatted))
            }
        } else if let focal35 {
            let formatted = formatFocalLength(focal35)
            pills.append(PhotoCaptureInfoRow(label: "等效", value: formatted))
            rows.append(PhotoCaptureInfoRow(label: "等效焦距", value: formatted))
        }

        if let aperture {
            let formatted = formatAperture(aperture)
            pills.append(PhotoCaptureInfoRow(label: "光圈", value: formatted))
            rows.append(PhotoCaptureInfoRow(label: "光圈", value: formatted))
        }

        if let exposureTime {
            let formatted = formatShutterSpeed(exposureTime)
            pills.append(PhotoCaptureInfoRow(label: "快门", value: formatted))
            rows.append(PhotoCaptureInfoRow(label: "快门", value: formatted))
        }

        if let iso {
            pills.append(PhotoCaptureInfoRow(label: "ISO", value: "\(iso)"))
            rows.append(PhotoCaptureInfoRow(label: "ISO", value: "ISO \(iso)"))
        }

        // Manual-lens detection: camera body present, but no electronic lens / focal / aperture info
        let isLikelyManualLens = (cameraFull != nil && lensModel == nil && aperture == nil && focalLength == nil)

        if let exposureBias = numberValue(exif?[kCGImagePropertyExifExposureBiasValue]) {
            if abs(exposureBias) >= 0.05 {
                rows.append(PhotoCaptureInfoRow(label: "曝光补偿", value: formatExposureBias(exposureBias)))
            } else {
                rows.append(PhotoCaptureInfoRow(label: "曝光补偿", value: "0.0 EV"))
            }
        }

        if let prog = intValue(exif?[kCGImagePropertyExifExposureProgram]),
           let progName = formatExposureProgram(prog) {
            rows.append(PhotoCaptureInfoRow(label: "拍摄模式", value: progName))
        }

        if let meter = intValue(exif?[kCGImagePropertyExifMeteringMode]),
           let meterName = formatMeteringMode(meter) {
            rows.append(PhotoCaptureInfoRow(label: "测光模式", value: meterName))
        }

        if let wb = intValue(exif?[kCGImagePropertyExifWhiteBalance]) {
            rows.append(PhotoCaptureInfoRow(label: "白平衡", value: wb == 0 ? "自动白平衡" : "手动白平衡"))
        }

        if let capturedAt = cleanedText(exif?[kCGImagePropertyExifDateTimeOriginal] as? String)
            ?? cleanedText(tiff?[kCGImagePropertyTIFFDateTime] as? String) {
            rows.append(PhotoCaptureInfoRow(label: "拍摄时间", value: formatCaptureDate(capturedAt)))
        }

        let metadata = readMetadata(url: url)
        var summaryParts: [String] = []
        if !extUpper.isEmpty { summaryParts.append(extUpper) }
        if let sizeBytes, sizeBytes > 0 {
            let sizeText = formatFileSize(sizeBytes)
            summaryParts.append(sizeText)
            rows.append(PhotoCaptureInfoRow(label: "文件大小", value: sizeText))
        }
        if metadata.width > 0 && metadata.height > 0 {
            let mp = Double(metadata.width * metadata.height) / 1_000_000.0
            summaryParts.append(String(format: "%.1f MP", mp))
            rows.append(PhotoCaptureInfoRow(label: "分辨率", value: "\(metadata.width) × \(metadata.height)"))
        }
        if let peakHDR, peakHDR > 1.08 {
            let ev = log2(peakHDR)
            rows.append(PhotoCaptureInfoRow(label: "高光动态", value: String(format: "HDR +%.1f EV", ev)))
        }

        return PhotoCaptureInfo(
            fileName: fileName,
            fileMetaSummary: summaryParts.joined(separator: " · "),
            cameraModel: cameraFull,
            lensModel: lensModel,
            isLikelyManualLens: isLikelyManualLens,
            exposurePills: pills,
            rows: rows
        )
    }

    static func makeBasicCaptureInfo(
        fileName: String,
        ext: String,
        sizeBytes: UInt64?,
        width: Int,
        height: Int,
        peakHDR: Float?,
        statusNote: String?
    ) -> PhotoCaptureInfo {
        var rows: [PhotoCaptureInfoRow] = []
        var summaryParts: [String] = []
        if !ext.isEmpty { summaryParts.append(ext.uppercased()) }
        if let sizeBytes, sizeBytes > 0 {
            let mb = Double(sizeBytes) / (1024.0 * 1024.0)
            let txt = mb >= 1.0 ? String(format: "%.1f MB", mb) : "\(max(1, sizeBytes / 1024)) KB"
            summaryParts.append(txt)
            rows.append(PhotoCaptureInfoRow(label: "文件大小", value: txt))
        }
        if width > 0 && height > 0 {
            let mp = Double(width * height) / 1_000_000.0
            summaryParts.append(String(format: "%.1f MP", mp))
            rows.append(PhotoCaptureInfoRow(label: "分辨率", value: "\(width) × \(height)"))
        }
        if let peakHDR, peakHDR > 1.08 {
            rows.append(PhotoCaptureInfoRow(label: "高光动态", value: String(format: "HDR +%.1f EV", log2(peakHDR))))
        }
        if let statusNote {
            rows.append(PhotoCaptureInfoRow(label: "EXIF", value: statusNote))
        }
        return PhotoCaptureInfo(
            fileName: fileName,
            fileMetaSummary: summaryParts.joined(separator: " · "),
            cameraModel: nil,
            lensModel: nil,
            isLikelyManualLens: false,
            exposurePills: [],
            rows: rows
        )
    }

    private func intValue(_ raw: Any?) -> Int? {
        if let n = raw as? NSNumber { return n.intValue }
        if let i = raw as? Int { return i }
        return nil
    }

    private func formatFileSize(_ bytes: UInt64) -> String {
        let mb = Double(bytes) / (1024.0 * 1024.0)
        if mb >= 1.0 {
            return String(format: "%.1f MB", mb)
        }
        return "\(max(1, bytes / 1024)) KB"
    }

    private func formatExposureProgram(_ value: Int) -> String? {
        switch value {
        case 1: return "手动 (M)"
        case 2: return "程序自动 (P)"
        case 3: return "光圈优先 (A)"
        case 4: return "快门优先 (S)"
        case 5: return "创意模式"
        case 6: return "运动模式"
        case 7: return "人像模式"
        case 8: return "风景模式"
        default: return nil
        }
    }

    private func formatMeteringMode(_ value: Int) -> String? {
        switch value {
        case 1: return "平均测光"
        case 2: return "中央重点测光"
        case 3: return "点测光"
        case 4: return "多点测光"
        case 5: return "多重测光"
        case 6: return "局部测光"
        default: return nil
        }
    }

    private func cleanedText(_ raw: String?) -> String? {
        guard let raw else { return nil }
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func cleanedLensText(_ raw: String?) -> String? {
        guard let text = cleanedText(raw) else { return nil }
        if text == "----" { return nil }
        if text.localizedCaseInsensitiveContains("0mm F0.0") { return nil }
        return text
    }

    private func numberValue(_ raw: Any?) -> Double? {
        if let number = raw as? NSNumber {
            return number.doubleValue
        }
        if let value = raw as? Double {
            return value
        }
        return nil
    }

    private func positiveNumber(_ raw: Any?) -> Double? {
        guard let value = numberValue(raw), value > 0 else { return nil }
        return value
    }

    private func firstISO(_ raw: Any?) -> Int? {
        if let values = raw as? [Any] {
            for value in values {
                if let number = numberValue(value), number > 0 {
                    return Int(number.rounded())
                }
            }
        }
        if let number = numberValue(raw), number > 0 {
            return Int(number.rounded())
        }
        return nil
    }

    private func formatAperture(_ value: Double) -> String {
        if abs(value - value.rounded()) < 0.05 {
            return String(format: "f/%.0f", value)
        }
        return String(format: "f/%.1f", value)
    }

    private func formatShutterSpeed(_ seconds: Double) -> String {
        if seconds >= 1 {
            if abs(seconds - seconds.rounded()) < 0.05 {
                return String(format: "%.0f s", seconds)
            }
            return String(format: "%.1f s", seconds)
        }
        let denominator = max(1, Int((1.0 / seconds).rounded()))
        return "1/\(denominator) s"
    }

    private func formatFocalLength(_ value: Double) -> String {
        if abs(value - value.rounded()) < 0.05 {
            return String(format: "%.0f mm", value)
        }
        return String(format: "%.1f mm", value)
    }

    private func formatExposureBias(_ value: Double) -> String {
        String(format: "%+.1f EV", value)
    }

    private func formatCaptureDate(_ raw: String) -> String {
        let parser = DateFormatter()
        parser.locale = Locale(identifier: "en_US_POSIX")
        parser.dateFormat = "yyyy:MM:dd HH:mm:ss"
        guard let date = parser.date(from: raw) else { return raw }
        let printer = DateFormatter()
        printer.locale = Locale(identifier: "zh_CN")
        printer.dateFormat = "yyyy-MM-dd HH:mm:ss"
        return printer.string(from: date)
    }
}
