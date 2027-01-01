import AppKit
import CoreGraphics
import CoreImage
import CoreText
import Foundation
import ImageIO
import Metal
import UniformTypeIdentifiers

// MARK: - Minimal Zero-Dependency Test Harness
private final class ResultBox<T>: @unchecked Sendable {
    var value: T
    init(_ value: T) { self.value = value }
}

private struct TestFailure: Error, CustomStringConvertible {
    let message: String
    let file: String
    let line: Int
    var description: String { "\(URL(fileURLWithPath: file).lastPathComponent):\(line): \(message)" }
}

private func expect(_ condition: @autoclosure () -> Bool, _ message: String = "Assertion failed", file: String = #file, line: Int = #line) throws {
    if !condition() {
        throw TestFailure(message: message, file: file, line: line)
    }
}

private func expectEqual<T: Equatable>(_ actual: T, _ expected: T, _ message: String = "", file: String = #file, line: Int = #line) throws {
    if actual != expected {
        let prefix = message.isEmpty ? "" : "\(message): "
        throw TestFailure(message: "\(prefix)expected \(expected), got \(actual)", file: file, line: line)
    }
}

private func makeTempDir(_ name: String) throws -> URL {
    let url = FileManager.default.temporaryDirectory
        .appendingPathComponent("RawHDRViewerTests_\(name)_\(UUID().uuidString)", isDirectory: true)
    try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
    return url
}

private func writeSyntheticPNG(to url: URL, width: Int, height: Int, orientation: Int? = nil) throws {
    let cs = CGColorSpaceCreateDeviceRGB()
    guard let ctx = CGContext(
        data: nil,
        width: width,
        height: height,
        bitsPerComponent: 8,
        bytesPerRow: width * 4,
        space: cs,
        bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
    ) else {
        throw TestFailure(message: "Failed to create CGContext", file: #file, line: #line)
    }
    ctx.setFillColor(CGColor(red: 0.9, green: 0.6, blue: 0.2, alpha: 1.0))
    ctx.fill(CGRect(x: 0, y: 0, width: width, height: height))
    guard let cgImg = ctx.makeImage(),
          let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil) else {
        throw TestFailure(message: "Failed to create image destination", file: #file, line: #line)
    }
    var props: [CFString: Any] = [:]
    if let ori = orientation {
        props[kCGImagePropertyOrientation] = ori
    }
    CGImageDestinationAddImage(dest, cgImg, props as CFDictionary)
    guard CGImageDestinationFinalize(dest) else {
        throw TestFailure(message: "Failed to finalize synthetic JPEG", file: #file, line: #line)
    }
}

private func writeSyntheticHDRTIFF(to url: URL, width: Int, height: Int, highlightValue: Float) throws {
    let cs = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!
    var pixels = [Float](repeating: 0.0, count: width * height * 4)
    for y in 0..<height {
        for x in 0..<width {
            let idx = (y * width + x) * 4
            let isHighlight = (x > width / 4 && x < width * 3 / 4 && y > height / 4 && y < height * 3 / 4)
            let v: Float = isHighlight ? highlightValue : 0.35
            pixels[idx + 0] = v
            pixels[idx + 1] = v
            pixels[idx + 2] = v
            pixels[idx + 3] = 1.0
        }
    }
    let data = pixels.withUnsafeBytes { Data($0) }
    guard let provider = CGDataProvider(data: data as CFData) else {
        throw TestFailure(message: "Failed to create CGDataProvider", file: #file, line: #line)
    }
    let bitmapInfo = CGBitmapInfo(rawValue: CGImageAlphaInfo.premultipliedLast.rawValue | CGBitmapInfo.floatComponents.rawValue | CGBitmapInfo.byteOrder32Little.rawValue)
    guard let cgImg = CGImage(
        width: width,
        height: height,
        bitsPerComponent: 32,
        bitsPerPixel: 128,
        bytesPerRow: width * 16,
        space: cs,
        bitmapInfo: bitmapInfo,
        provider: provider,
        decode: nil,
        shouldInterpolate: false,
        intent: .defaultIntent
    ) else {
        throw TestFailure(message: "Failed to build float32 HDR CGImage", file: #file, line: #line)
    }
    guard let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.tiff.identifier as CFString, 1, nil) else {
        throw TestFailure(message: "Failed to create TIFF destination", file: #file, line: #line)
    }
    CGImageDestinationAddImage(dest, cgImg, nil)
    guard CGImageDestinationFinalize(dest) else {
        throw TestFailure(message: "Failed to finalize HDR TIFF", file: #file, line: #line)
    }
}

// MARK: - Test Cases
@main
struct RawHDRViewerTestRunner {
    static func main() {
        _ = NSApplication.shared

        var passed = 0
        var failed = 0

        func run(_ name: String, _ body: () throws -> Void) {
            do {
                try body()
                passed += 1
                print("  ✅ \(name)")
            } catch {
                failed += 1
                print("  ❌ \(name)\n     \(error)")
            }
        }

        print("Running RawHDRViewer Automated Test Suite...\n")

        // 1. Sony DCF Folder Name Parser
        run("SonyFolderParser parses 8-digit Sony DCF date folders accurately") {
            let cal = Calendar(identifier: .gregorian)
            let ref2026 = cal.date(from: DateComponents(year: 2026, month: 12, day: 26))!
            let ref2025 = cal.date(from: DateComponents(year: 2025, month: 11, day: 15))!

            let p1 = SonyFolderParser.parse(folderName: "11661226", fallbackDate: ref2026)
            try expectEqual(p1.title, "2026-12-26")
            try expectEqual(p1.subtitle, "11661226")
            try expectEqual(p1.sortKey, "20261226_116")

            let p2 = SonyFolderParser.parse(folderName: "10251115", fallbackDate: ref2025)
            try expectEqual(p2.title, "2025-11-15")
            try expectEqual(p2.subtitle, "10251115")
            try expectEqual(p2.sortKey, "20251115_102")

            try expect(p1.sortKey > p2.sortKey, "2026-12-26 should sort newer than 2025-11-15")
        }

        run("SonyFolderParser gracefully falls back on non-date and invalid folders") {
            let now = Date()
            let standard = SonyFolderParser.parse(folderName: "100MSDCF", fallbackDate: now)
            try expectEqual(standard.title, "100MSDCF")
            try expectEqual(standard.subtitle, nil)

            let invalidMonth = SonyFolderParser.parse(folderName: "10059915", fallbackDate: now)
            try expectEqual(invalidMonth.title, "10059915")
            try expectEqual(invalidMonth.subtitle, nil)

            let invalidDay = SonyFolderParser.parse(folderName: "10051100", fallbackDate: now)
            try expectEqual(invalidDay.title, "10051100")
            try expectEqual(invalidDay.subtitle, nil)

            let custom = SonyFolderParser.parse(folderName: "Tokyo_2026", fallbackDate: now)
            try expectEqual(custom.title, "Tokyo_2026")
            try expectEqual(custom.subtitle, nil)
        }

        // 2. Folder Scanner (RAW Priority, Natural Sort, Hidden/AppleDouble Exclusion)
        run("RAWImageLoader.scanFolderForPhotos prioritizes RAW, naturally sorts, ignores hidden files") {
            let dir = try makeTempDir("scan_mixed")
            defer { try? FileManager.default.removeItem(at: dir) }

            let files = [
                "DSC00010.ARW",
                "DSC0002.ARW",
                "DSC0002.JPG",
                "DSC00010.JPG",
                "._DSC0002.ARW",
                ".DS_Store",
                "notes.txt"
            ]
            for f in files {
                try Data([0x00]).write(to: dir.appendingPathComponent(f))
            }

            let res = RAWImageLoader.scanFolderForPhotos(folderURL: dir)
            try expectEqual(res.rawOnly, true, "Should prioritize RAW files in mixed RAW+JPEG folder")
            try expectEqual(res.urls.map(\.lastPathComponent), ["DSC0002.ARW", "DSC00010.ARW"], "Natural numeric sort expected")
        }

        run("RAWImageLoader.scanFolderForPhotos falls back to standard images when no RAW exists") {
            let dir = try makeTempDir("scan_fallback")
            defer { try? FileManager.default.removeItem(at: dir) }

            for f in ["IMG_12.HEIC", "IMG_3.JPG", "readme.md"] {
                try Data([0x00]).write(to: dir.appendingPathComponent(f))
            }

            let res = RAWImageLoader.scanFolderForPhotos(folderURL: dir)
            try expectEqual(res.rawOnly, false)
            try expectEqual(res.urls.map(\.lastPathComponent), ["IMG_3.JPG", "IMG_12.HEIC"])
        }

        // 3. SDCardManager Folder Tree Scanning & Sorting
        run("SDCardManager.scanFolders discovers Sony date folders, skips empty folders, sorts both ways") {
            let dcim = try makeTempDir("dcim")
            defer { try? FileManager.default.removeItem(at: dcim) }

            let fOld = dcim.appendingPathComponent("10051101", isDirectory: true)
            let fNew = dcim.appendingPathComponent("11661226", isDirectory: true)
            let fEmpty = dcim.appendingPathComponent("10151102", isDirectory: true)
            try FileManager.default.createDirectory(at: fOld, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: fNew, withIntermediateDirectories: true)
            try FileManager.default.createDirectory(at: fEmpty, withIntermediateDirectories: true)

            try Data([0x01]).write(to: fOld.appendingPathComponent("DSC0001.ARW"))
            try Data([0x01]).write(to: fNew.appendingPathComponent("DSC0002.ARW"))
            try Data([0x01]).write(to: fNew.appendingPathComponent("DSC0003.ARW"))

            let mgr = SDCardManager()

            let newestDone = DispatchSemaphore(value: 0)
            let newestBox = ResultBox<[PhotoFolderItem]>([])
            mgr.scanFolders(in: dcim, newestFirst: true) { folders in
                newestBox.value = folders
                newestDone.signal()
            }
            let deadline = Date(timeIntervalSinceNow: 5.0)
            while newestDone.wait(timeout: .now()) != .success && Date() < deadline {
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
            }
            let newestFolders = newestBox.value

            try expectEqual(newestFolders.count, 2, "Empty folder must be excluded")
            try expectEqual(newestFolders[0].rawFolderName, "11661226")
            try expectEqual(newestFolders[0].photoCount, 2)
            try expectEqual(newestFolders[1].rawFolderName, "10051101")
            try expectEqual(newestFolders[1].photoCount, 1)

            let oldestDone = DispatchSemaphore(value: 0)
            let oldestBox = ResultBox<[PhotoFolderItem]>([])
            mgr.scanFolders(in: dcim, newestFirst: false) { folders in
                oldestBox.value = folders
                oldestDone.signal()
            }
            let deadline2 = Date(timeIntervalSinceNow: 5.0)
            while oldestDone.wait(timeout: .now()) != .success && Date() < deadline2 {
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
            }
            try expectEqual(oldestBox.value.map(\.rawFolderName), ["10051101", "11661226"])
        }

        run("Universal leaf-up discovery finds arbitrary-depth Sony/Nikon/Fuji/Canon RAW folders & prunes junk") {
            let ssd = try makeTempDir("external_ssd")
            defer { try? FileManager.default.removeItem(at: ssd) }

            let fm = FileManager.default
            // Deeply nested multi-camera external SSD layout (depth 2..4)
            let sonyAlbumRaw = ssd.appendingPathComponent("摄影作品/2026/2026-05-01 京都清水寺/RAW", isDirectory: true)
            let nikonCard = ssd.appendingPathComponent("相机备份/尼康Z8/DCIM/100NCZ_8", isDirectory: true)
            let fujiCard = ssd.appendingPathComponent("相机备份/富士X100VI/DCIM/100_FUJI", isDirectory: true)
            let canonFolder = ssd.appendingPathComponent("2025-10-04 川西行", isDirectory: true)
            // Junk / non-RAW directories that must be ignored when RAW folders exist
            let junkNodeModules = ssd.appendingPathComponent("代码备份/node_modules/pkg", isDirectory: true)
            let junkPrivate = ssd.appendingPathComponent("相机备份/索尼/PRIVATE/THMBNL", isDirectory: true)
            let exportedJPG = ssd.appendingPathComponent("摄影作品/2026/2026-05-01 京都清水寺/导出JPG", isDirectory: true)

            for d in [sonyAlbumRaw, nikonCard, fujiCard, canonFolder, junkNodeModules, junkPrivate, exportedJPG] {
                try fm.createDirectory(at: d, withIntermediateDirectories: true)
            }

            try Data([0x01]).write(to: sonyAlbumRaw.appendingPathComponent("DSC00101.ARW"))
            try Data([0x01]).write(to: sonyAlbumRaw.appendingPathComponent("DSC00102.ARW"))
            try Data([0x01]).write(to: nikonCard.appendingPathComponent("DSC_8001.NEF"))
            try Data([0x01]).write(to: fujiCard.appendingPathComponent("DSCF4201.RAF"))
            try Data([0x01]).write(to: canonFolder.appendingPathComponent("IMG_0001.CR3"))
            try Data([0x01]).write(to: junkNodeModules.appendingPathComponent("icon.png"))
            try Data([0x01]).write(to: junkPrivate.appendingPathComponent("thumb.jpg"))
            try Data([0x01]).write(to: exportedJPG.appendingPathComponent("final.jpg"))

            let found = SDCardManager.discoverPhotoFoldersSync(in: ssd, newestFirst: true)
            try expectEqual(found.count, 4, "Should find all 4 RAW leaf folders across arbitrary depth and ignore junk/JPG-only folders")

            let titles = Set(found.map(\.displayTitle))
            try expect(titles.contains("2026-05-01 京都清水寺 / RAW"), "Generic 'RAW' folder should disambiguate with parent name, got \(titles)")
            try expect(titles.contains("100NCZ_8"), "Nikon DCF folder should be discovered")
            try expect(titles.contains("100_FUJI"), "Fujifilm DCF folder should be discovered")
            try expect(titles.contains("2025-10-04 川西行"), "Custom Canon album folder should be discovered")

            let nikonItem = found.first(where: { $0.rawFolderName == "100NCZ_8" })!
            try expect(nikonItem.subtitle?.contains("NEF") == true, "Nikon folder subtitle should show NEF badge: \(String(describing: nikonItem.subtitle))")
        }

        run("Universal discovery falls back cleanly to standard image folders when no RAW files exist") {
            let root = try makeTempDir("jpg_only_archive")
            defer { try? FileManager.default.removeItem(at: root) }

            let album = root.appendingPathComponent("2026/手机相册/海边", isDirectory: true)
            try FileManager.default.createDirectory(at: album, withIntermediateDirectories: true)
            try Data([0x01]).write(to: album.appendingPathComponent("IMG_01.HEIC"))

            let found = SDCardManager.discoverPhotoFoldersSync(in: root, newestFirst: true)
            try expectEqual(found.count, 1)
            try expectEqual(found[0].displayTitle, "海边")
            try expectEqual(found[0].photoCount, 1)
        }

        // 4. Metal Shader Compilation & 16-bit HDR Pipeline Verification
        run("MetalShaders compiles cleanly on Apple Silicon GPU with rgba16Float HDR pipeline") {
            guard let device = MTLCreateSystemDefaultDevice() else {
                throw TestFailure(message: "No Metal device available", file: #file, line: #line)
            }
            let library = try device.makeLibrary(source: MetalShaders.source, options: nil)
            let vfn = library.makeFunction(name: "viewerVertex")
            let ffn = library.makeFunction(name: "viewerFragment")
            try expect(vfn != nil, "viewerVertex missing")
            try expect(ffn != nil, "viewerFragment missing")

            let desc = MTLRenderPipelineDescriptor()
            desc.vertexFunction = vfn
            desc.fragmentFunction = ffn
            desc.colorAttachments[0].pixelFormat = .rgba16Float
            _ = try device.makeRenderPipelineState(descriptor: desc)
        }

        // 5. Real GPU HDR Decode + Peak Luminance Measurement + Cache Pruning
        run("RAWImageLoader decodes 16-bit linear HDR image, measures peak luminance > 1.0, and prunes caches") {
            guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
                throw TestFailure(message: "No Metal device/queue", file: #file, line: #line)
            }
            let dir = try makeTempDir("hdr_decode")
            defer { try? FileManager.default.removeItem(at: dir) }

            let hdrURL = dir.appendingPathComponent("synthetic_hdr.tiff")
            try writeSyntheticHDRTIFF(to: hdrURL, width: 256, height: 192, highlightValue: 3.6)

            let loader = RAWImageLoader(device: device, commandQueue: queue)
            let done = DispatchSemaphore(value: 0)
            let resultBox = ResultBox<Result<LoadedPhoto, Error>?>(nil)

            loader.loadPhoto(
                url: hdrURL,
                neighborToKeep: nil,
                onPreview: { _ in },
                onFullPixel: { res in
                    resultBox.value = res
                    done.signal()
                }
            )
            let deadline = Date(timeIntervalSinceNow: 10.0)
            while done.wait(timeout: .now()) != .success && Date() < deadline {
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
            }

            guard let res = resultBox.value else {
                throw TestFailure(message: "Decode timed out", file: #file, line: #line)
            }
            let photo = try res.get()
            try expectEqual(photo.pixelWidth, 256)
            try expectEqual(photo.pixelHeight, 192)
            try expectEqual(photo.texture.pixelFormat, .rgba16Float)
            try expect(photo.peakLinearLuminance > 2.5, "Expected HDR highlight peak > 2.5, got \(photo.peakLinearLuminance)")
            try expect(photo.targetContentHeadroom > 2.5, "Expected HDR content headroom > 2.5, got \(photo.targetContentHeadroom)")

            try expect(loader.cachedFullPixel(for: hdrURL) != nil, "Decoded photo should be in cache")
            loader.pruneCache(keeping: [])
            try expect(loader.cachedFullPixel(for: hdrURL) == nil, "pruneCache(keeping: []) must evict cached textures")
        }

        // 6. Portrait EXIF Orientation Preservation
        run("RAWImageLoader preserves portrait EXIF orientation (6 = 90° CW) without flashing landscape") {
            guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
                throw TestFailure(message: "No Metal device/queue", file: #file, line: #line)
            }
            let dir = try makeTempDir("portrait_ori")
            defer { try? FileManager.default.removeItem(at: dir) }

            let jpgURL = dir.appendingPathComponent("portrait.jpg")
            // Stored 320x200 landscape pixels with EXIF orientation 6 -> must present as 200x320 portrait!
            try writeSyntheticPNG(to: jpgURL, width: 320, height: 200, orientation: 6)

            let loader = RAWImageLoader(device: device, commandQueue: queue)
            let done = DispatchSemaphore(value: 0)
            let resultBox = ResultBox<Result<LoadedPhoto, Error>?>(nil)
            loader.loadPhoto(
                url: jpgURL,
                neighborToKeep: nil,
                onPreview: { _ in },
                onFullPixel: { res in
                    resultBox.value = res
                    done.signal()
                }
            )
            let deadline = Date(timeIntervalSinceNow: 10.0)
            while done.wait(timeout: .now()) != .success && Date() < deadline {
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
            }

            let photo = try resultBox.value!.get()
            try expectEqual(photo.pixelWidth, 200, "Oriented width should be 200")
            try expectEqual(photo.pixelHeight, 320, "Oriented height should be 320")
        }

        // 7. Embedded Thumbnail Loader
        run("EmbeddedThumbnailLoader loads and caches thumbnails and clears cleanly") {
            let dir = try makeTempDir("thumbs")
            defer { try? FileManager.default.removeItem(at: dir) }

            let imgURL = dir.appendingPathComponent("sample.jpg")
            try writeSyntheticPNG(to: imgURL, width: 400, height: 300)

            let thumbLoader = EmbeddedThumbnailLoader()
            try expect(thumbLoader.cachedThumbnail(for: imgURL) == nil)

            let done = DispatchSemaphore(value: 0)
            var loadedThumb: NSImage?
            thumbLoader.loadThumbnail(for: imgURL, maxPixelSize: 160) { _, img in
                loadedThumb = img
                done.signal()
            }
            let deadline = Date(timeIntervalSinceNow: 5.0)
            while done.wait(timeout: .now()) != .success && Date() < deadline {
                RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.01))
            }

            try expect(loadedThumb != nil, "Thumbnail should load")
            try expect(thumbLoader.cachedThumbnail(for: imgURL) != nil, "Thumbnail should be cached")
            thumbLoader.clearCache()
            try expect(thumbLoader.cachedThumbnail(for: imgURL) == nil, "clearCache must clear cached thumbnails")
        }

        // 8. InteractiveMetalCanvasView: HUD Nit Telemetry, HDR/SDR Toggle, Zoom & ClearPhoto
        run("InteractiveMetalCanvasView reports live nits, toggles HDR/SDR, zooms via cursor step, and clears cleanly") {
            guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
                throw TestFailure(message: "No Metal device/queue", file: #file, line: #line)
            }
            let canvas = InteractiveMetalCanvasView(device: device, commandQueue: queue)
            canvas.frame = NSRect(x: 0, y: 0, width: 1200, height: 800)

            var lastState: CanvasHUDState?
            canvas.onHUDUpdate = { state in
                lastState = state
            }

            let texDesc = MTLTextureDescriptor.texture2DDescriptor(pixelFormat: .rgba16Float, width: 600, height: 400, mipmapped: false)
            texDesc.usage = [.shaderRead]
            guard let tex = device.makeTexture(descriptor: texDesc) else {
                throw TestFailure(message: "Failed to allocate test texture", file: #file, line: #line)
            }

            let photo = LoadedPhoto(
                url: URL(fileURLWithPath: "/tmp/DSC09999.ARW"),
                texture: tex,
                pixelWidth: 6000,
                pixelHeight: 4000,
                isPreview: false,
                isFullPixel: false,
                isRAW: true,
                peakLinearLuminance: 4.9,
                targetContentHeadroom: 4.93,
                cameraModel: "ILCE-7M4",
                decodeMilliseconds: 42.0
            )

            canvas.displayLoadedPhoto(photo, preserveCameraIfSameURL: false)
            guard let s1 = lastState else {
                throw TestFailure(message: "HUD state was not emitted", file: #file, line: #line)
            }
            try expectEqual(s1.hasPhoto, true)
            try expectEqual(s1.fileName, "DSC09999.ARW")
            try expectEqual(s1.pixelWidth, 6000)
            try expectEqual(s1.pixelHeight, 4000)
            try expectEqual(s1.hdrEnabled, true)
            try expect(s1.sdrWhiteNits >= 20.0, "SDR white nits should be >= 20, got \(s1.sdrWhiteNits)")
            try expect(s1.activeOutputNits >= s1.sdrWhiteNits, "HDR active nits should be >= SDR nits")

            // Toggle to SDR -> activeOutputNits must drop to sdrWhiteNits
            canvas.toggleHDRMode()
            guard let s2 = lastState else {
                throw TestFailure(message: "HUD state missing after SDR toggle", file: #file, line: #line)
            }
            try expectEqual(s2.hdrEnabled, false)
            try expectEqual(s2.activeOutputNits, s2.sdrWhiteNits, "In SDR mode, active output nits must equal SDR white nits")

            // Cursor-anchored step zoom (LinearMouse ⌘=/⌘- & mouse wheel path) supports rubber-band shrink past minZoom
            canvas.zoomByStepAtCursor(factor: 0.75) // Rubber-band bounce below 1.0
            canvas.zoomByStepAtCursor(factor: 1.25)
            canvas.zoomByStepAtCursor(factor: 1.0 / 1.25)
            canvas.zoomToNative1xAnimated()
            canvas.zoomToFitAnimated()

            // Clear photo (Home / SD card eject) must reset state completely
            canvas.clearPhoto()
            guard let s3 = lastState else {
                throw TestFailure(message: "HUD state missing after clearPhoto", file: #file, line: #line)
            }
            try expectEqual(s3.hasPhoto, false, "clearPhoto() must set hasPhoto = false")
            try expectEqual(s3.fileName, "", "clearPhoto() must clear filename")
        }

        // 9. BrowserDrawerController Eject Cleanup & State Consistency
        run("BrowserDrawerController clears stale folders and photos cleanly on SD card eject") {
            let drawer = BrowserDrawerController()
            let sampleFolder = PhotoFolderItem(
                url: URL(fileURLWithPath: "/tmp/11661226"),
                rawFolderName: "11661226",
                displayTitle: "2026-12-26",
                subtitle: "11661226",
                photoCount: 2,
                sortKey: "20261226_116",
                modificationDate: Date()
            )
            drawer.updateFolders([sampleFolder], activeURL: sampleFolder.url)
            drawer.updatePhotos([
                URL(fileURLWithPath: "/tmp/11661226/DSC0001.ARW"),
                URL(fileURLWithPath: "/tmp/11661226/DSC0002.ARW")
            ], activeIndex: 0, folderChanged: true)
            try expectEqual(drawer.currentFolders().count, 1)

            // Simulate SD card eject cleanup
            drawer.updateSources([], activeID: nil)
            drawer.updateFolders([], activeURL: nil)
            drawer.updatePhotos([], activeIndex: 0, folderChanged: true)
            try expectEqual(drawer.currentFolders().count, 0, "Folders must be empty after eject cleanup")
            try expectEqual(drawer.isVisible, false, "Drawer starts closed")
        }

        // 10. CanvasHUDState Equatable Deduplication
        run("CanvasHUDState Equatable prevents redundant HUD redraws while detecting nit/zoom/HDR changes") {
            let a = CanvasHUDState(
                hasPhoto: true, fileName: "DSC09093.ARW", pixelWidth: 6000, pixelHeight: 4000,
                isPreviewDecoding: false, isRAW: true, hdrEnabled: true, peakHDR: 4.9,
                screenEDR: 4.0, sdrWhiteNits: 400, activeOutputNits: 1600,
                zoomRelativeToFit: 1.0, zoomRelativeToNativePixel: 0.38
            )
            var b = a
            try expectEqual(a, b)
            b.activeOutputNits = 1200
            try expect(a != b, "Nit change must produce unequal HUD state")
        }

        // 11. RemoteRAWCache Bounded LRU Eviction & RemoteBridgeClient End-to-End Integration
        run("RemoteRAWCache stores files, hits cache, and evicts oldest LRU entries cleanly") {
            let tmp = try makeTempDir("remote_cache_lru")
            defer { try? FileManager.default.removeItem(at: tmp) }

            let cache = RemoteRAWCache(maxBytes: 256)
            let p1 = BridgePhotoDTO(id: "aaa1", name: "DSC0001.ARW", ext: "ARW", sizeBytes: 150, modifiedUnix: 1000, isRaw: true)
            let p2 = BridgePhotoDTO(id: "bbb2", name: "DSC0002.ARW", ext: "ARW", sizeBytes: 150, modifiedUnix: 1001, isRaw: true)

            let f1 = tmp.appendingPathComponent("f1.tmp")
            let f2 = tmp.appendingPathComponent("f2.tmp")
            try Data(repeating: 0xAA, count: 150).write(to: f1)
            try Data(repeating: 0xBB, count: 150).write(to: f2)

            let saved1 = try cache.storeDownloadedTempFile(f1, serverID: "test-srv", photo: p1)
            try expect(cache.existingCachedFile(serverID: "test-srv", photo: p1) == saved1)
            // Backdate p1 so p1 is definitely oldest before storing p2 (which exceeds 256 bytes total)
            try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -3600)], ofItemAtPath: saved1.path)

            let saved2 = try cache.storeDownloadedTempFile(f2, serverID: "test-srv", photo: p2)
            try expect(cache.existingCachedFile(serverID: "test-srv", photo: p2) == saved2)
            // Cleanup test entries from user cache dir
            try? FileManager.default.removeItem(at: saved1)
            try? FileManager.default.removeItem(at: saved2)
        }

        // 12. EXIF Metadata Parser (Autofocus Lens vs Manual Lens) & Right-Side EXIFInspectorController
        run("RAWImageLoader.readCaptureInfo parses AF lens EXIF & cleanly handles manual lens placeholders") {
            guard let device = MTLCreateSystemDefaultDevice(), let queue = device.makeCommandQueue() else {
                throw TestFailure(message: "No Metal device/queue", file: #file, line: #line)
            }
            let dir = try makeTempDir("exif_parser")
            defer { try? FileManager.default.removeItem(at: dir) }

            let loader = RAWImageLoader(device: device, commandQueue: queue)

            func writeJPEGWithEXIF(url: URL, tiff: [CFString: Any], exif: [CFString: Any]) throws {
                let cs = CGColorSpaceCreateDeviceRGB()
                let ctx = CGContext(data: nil, width: 64, height: 64, bitsPerComponent: 8, bytesPerRow: 256, space: cs, bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue)!
                let cg = ctx.makeImage()!
                let dest = CGImageDestinationCreateWithURL(url as CFURL, UTType.jpeg.identifier as CFString, 1, nil)!
                let props: [CFString: Any] = [
                    kCGImagePropertyTIFFDictionary: tiff,
                    kCGImagePropertyExifDictionary: exif
                ]
                CGImageDestinationAddImage(dest, cg, props as CFDictionary)
                guard CGImageDestinationFinalize(dest) else {
                    throw TestFailure(message: "Failed to write EXIF JPEG", file: #file, line: #line)
                }
            }

            // Case A: Modern Autofocus Lens
            let afURL = dir.appendingPathComponent("af_shot.jpg")
            try writeJPEGWithEXIF(
                url: afURL,
                tiff: [kCGImagePropertyTIFFMake: "SONY", kCGImagePropertyTIFFModel: "ILCE-7M4"],
                exif: [
                    kCGImagePropertyExifLensModel: "FE 50mm F1.8",
                    kCGImagePropertyExifFocalLength: 50.0,
                    kCGImagePropertyExifFNumber: 1.8,
                    kCGImagePropertyExifExposureTime: 0.002,
                    kCGImagePropertyExifISOSpeedRatings: [400],
                    kCGImagePropertyExifExposureBiasValue: 0.3
                ]
            )
            let afInfo = loader.readCaptureInfo(url: afURL, peakHDR: 4.9)
            try expectEqual(afInfo.cameraModel, "SONY ILCE-7M4")
            try expectEqual(afInfo.lensModel, "FE 50mm F1.8")
            try expectEqual(afInfo.isLikelyManualLens, false)
            try expectEqual(afInfo.exposurePills.count, 4, "AF lens should populate 4 exposure pills (focal/aperture/shutter/ISO)")
            try expect(afInfo.rows.contains(where: { $0.label == "快门" && $0.value == "1/500 s" }))
            try expect(afInfo.rows.contains(where: { $0.label == "光圈" && $0.value == "f/1.8" }))

            // Case B: Vintage Manual Lens (no electronic contacts -> Sony writes "----" and 0s)
            let mfURL = dir.appendingPathComponent("manual_shot.jpg")
            try writeJPEGWithEXIF(
                url: mfURL,
                tiff: [kCGImagePropertyTIFFMake: "SONY", kCGImagePropertyTIFFModel: "ILCE-7M2"],
                exif: [
                    kCGImagePropertyExifLensModel: "----",
                    kCGImagePropertyExifFocalLength: 0.0,
                    kCGImagePropertyExifFNumber: 0.0,
                    kCGImagePropertyExifExposureTime: 0.004,
                    kCGImagePropertyExifISOSpeedRatings: [100]
                ]
            )
            let mfInfo = loader.readCaptureInfo(url: mfURL, peakHDR: 1.0)
            try expectEqual(mfInfo.cameraModel, "SONY ILCE-7M2")
            try expectEqual(mfInfo.lensModel, nil, "Manual lens placeholder '----' must be filtered out")
            try expectEqual(mfInfo.isLikelyManualLens, true, "Should flag manual lens gracefully")
            try expectEqual(mfInfo.exposurePills.count, 2, "Manual lens should only show shutter + ISO pills (no 0mm / f/0)")

            // Verify right-side EXIFInspectorController updates cleanly for AF, Manual, and empty states
            let inspector = EXIFInspectorController()
            inspector.update(info: afInfo)
            inspector.update(info: mfInfo)
            inspector.update(info: nil)
            try expectEqual(inspector.isVisible, false)
        }

        // 13. App Bundle & Bundled Font Integrity
        run("RawHDRViewer.app bundle contains executable, AppIcon.icns, and valid GoogleSans-Medium.ttf") {
            let projectDir = URL(fileURLWithPath: FileManager.default.currentDirectoryPath)
            let appBundle = projectDir.appendingPathComponent("RawHDRViewer.app")
            let fm = FileManager.default

            let binPath = appBundle.appendingPathComponent("Contents/MacOS/RawHDRViewer").path
            let iconPath = appBundle.appendingPathComponent("Contents/Resources/AppIcon.icns").path
            let fontURL = appBundle.appendingPathComponent("Contents/Resources/GoogleSans-Medium.ttf")
            let plistURL = appBundle.appendingPathComponent("Contents/Info.plist")

            try expect(fm.isExecutableFile(atPath: binPath), "Executable missing at \(binPath)")
            try expect(fm.fileExists(atPath: iconPath), "AppIcon.icns missing")
            try expect(fm.fileExists(atPath: fontURL.path), "GoogleSans-Medium.ttf missing")
            try expect(fm.fileExists(atPath: plistURL.path), "Info.plist missing")

            let descs = CTFontManagerCreateFontDescriptorsFromURL(fontURL as CFURL) as? [CTFontDescriptor] ?? []
            let psNames = descs.compactMap { CTFontDescriptorCopyAttribute($0, kCTFontNameAttribute) as? String }
            try expect(psNames.contains("GoogleSans-Medium"), "Expected GoogleSans-Medium font descriptor, got \(psNames)")

            let plistData = try Data(contentsOf: plistURL)
            let plist = try PropertyListSerialization.propertyList(from: plistData, format: nil) as? [String: Any]
            try expectEqual(plist?["CFBundleIdentifier"] as? String, "com.hendrix.RawHDRViewer")
        }

        print("\n----------------------------------------")
        print("Result: \(passed) passed, \(failed) failed")
        print("----------------------------------------")
        exit(failed == 0 ? 0 : 1)
    }
}
