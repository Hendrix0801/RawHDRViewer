import AppKit
import CoreText
import Darwin
import Metal
import UniformTypeIdentifiers

// MARK: - Crisp Interactive Button inside Individual Liquid Glass Capsule
private final class FloatingGlassActionButton: NSButton {
    private var hoverOverlay: CALayer!
    private var isHovered: Bool = false {
        didSet { updateHover() }
    }

    override init(frame frameRect: NSRect) {
        super.init(frame: frameRect)
        isBordered = false
        wantsLayer = true
        layer?.cornerRadius = 14
        layer?.masksToBounds = true

        let ov = CALayer()
        ov.backgroundColor = NSColor(white: 1.0, alpha: 0.0).cgColor
        layer?.addSublayer(ov)
        hoverOverlay = ov
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    override func layout() {
        super.layout()
        hoverOverlay.frame = bounds
    }

    func setContent(text: String, symbolName: String? = nil, color: NSColor) {
        // Pure icon-only circular button: use NSButton's native .imageOnly layout so the SF Symbol
        // sits at the exact geometric (width/2, height/2) center (no text baseline/descender offset!).
        if text.isEmpty, let sym = symbolName,
           let img = NSImage(systemSymbolName: sym, accessibilityDescription: nil) {
            let cfg = NSImage.SymbolConfiguration(pointSize: 12.5, weight: .semibold)
            let configured = img.withSymbolConfiguration(cfg) ?? img
            self.title = ""
            self.attributedTitle = NSAttributedString()
            self.imagePosition = .imageOnly
            self.imageScaling = .scaleNone
            self.image = tintedSymbolImage(configured, color: color)
            return
        }

        self.image = nil
        self.imagePosition = .noImage
        let font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        let attr = NSMutableAttributedString()
        if let sym = symbolName,
           let img = NSImage(systemSymbolName: sym, accessibilityDescription: nil) {
            let cfg = NSImage.SymbolConfiguration(pointSize: 11, weight: .semibold)
            let configured = img.withSymbolConfiguration(cfg) ?? img
            let tinted = tintedSymbolImage(configured, color: color)
            let attachment = NSTextAttachment()
            attachment.image = tinted
            let yOffset = round((font.capHeight - tinted.size.height) * 0.5)
            attachment.bounds = CGRect(x: 0, y: yOffset, width: tinted.size.width, height: tinted.size.height)
            attr.append(NSAttributedString(attachment: attachment))
            attr.append(NSAttributedString(string: " "))
        }
        attr.append(NSAttributedString(string: text, attributes: [
            .font: font,
            .foregroundColor: color
        ]))
        self.attributedTitle = attr
    }

    private func tintedSymbolImage(_ image: NSImage, color: NSColor) -> NSImage {
        let size = image.size
        let result = NSImage(size: size, flipped: false) { rect in
            image.draw(in: rect)
            color.set()
            rect.fill(using: .sourceAtop)
            return true
        }
        result.isTemplate = false
        return result
    }

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        for area in trackingAreas { removeTrackingArea(area) }
        addTrackingArea(NSTrackingArea(
            rect: bounds,
            options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self,
            userInfo: nil
        ))
    }

    override func mouseEntered(with event: NSEvent) {
        isHovered = true
    }

    override func mouseExited(with event: NSEvent) {
        isHovered = false
    }

    private func updateHover() {
        hoverOverlay.backgroundColor = (isHovered && isEnabled)
            ? NSColor(white: 1.0, alpha: 0.12).cgColor
            : NSColor.clear.cgColor
        alphaValue = isEnabled ? 1.0 : 0.35
    }

    override var isEnabled: Bool {
        didSet { updateHover() }
    }
}

// MARK: - Transparent Top Drag & Titlebar-Zoom Host
private final class TransparentTopDragView: NSView {
    weak var mainWindow: NSWindow?

    override func mouseDown(with event: NSEvent) {
        guard let mainWindow = mainWindow else {
            super.mouseDown(with: event)
            return
        }
        if event.clickCount == 2 {
            mainWindow.zoom(nil)
        } else {
            mainWindow.performDrag(with: event)
        }
    }
}

@MainActor
@main
final class AppDelegate: NSObject, NSApplicationDelegate {
    private var window: NSWindow!
    private var canvasView: InteractiveMetalCanvasView!
    private var loader: RAWImageLoader!
    private var sdManager: SDCardManager!
    private var browserDrawer: BrowserDrawerController!
    private var exifInspector: EXIFInspectorController!

    // Sources & Folder / Playlist State
    private var customLocalSources: [MediaSource] = []
    private var allSources: [MediaSource] = []
    private var activeSource: MediaSource?
    private var activeFolders: [PhotoFolderItem] = []
    private var activeFolderURL: URL?

    private var photoURLs: [URL] = []
    private var currentIndex: Int = 0
    private var lastNavDirection: Int = 1
    private var activeScopedFolderURL: URL?

    // Remote Rust LAN Bridge state (Windows / Linux companion server + 2 GB local NVMe LRU cache)
    private let sharedRemoteCache = RemoteRAWCache()
    private var bridgeClients: [String: RemoteBridgeClient] = [:]
    private var activeBridgeClient: RemoteBridgeClient?
    private var bridgeFolderIDByURL: [URL: String] = [:]
    private var bridgePhotosByURL: [URL: BridgePhotoDTO] = [:]
    private var remoteHDRUpgradeWorkItem: DispatchWorkItem?

    // Empty-state view (removed completely once a photo loads so CAMetalLayer has zero subviews)
    private var emptyOverlayView: NSView?
    private var emptySDCardButton: NSButton?

    // Completely transparent detached top child NSWindows (2-row native macOS layout):
    // Row 1 (brandWindow, centered 180x28): balanced with macOS traffic lights without ever touching them!
    // Row 2 (hudWindow, full-width 44pt directly below Row 1): photo info & Liquid Glass controls.
    private var brandWindow: NSPanel!
    private var hudWindow: NSPanel!
    private var sidebarToggleButton: FloatingGlassActionButton!
    private var sidebarGlassWrapper: NSView!
    private var navGroupView: NSView!
    private var prevButton: FloatingGlassActionButton!
    private var nextButton: FloatingGlassActionButton!
    private var indexLabel: NSTextField!
    private var fileNameLabel: NSTextField!
    private var resolutionLabel: NSTextField!
    private var peakHDRLabel: NSTextField!
    private var screenEDRLabel: NSTextField!
    private var zoomLabel: NSTextField!
    private var hdrToggleButton: FloatingGlassActionButton!
    private var hdrGlassWrapper: NSView!
    private var cameraRawButton: FloatingGlassActionButton!
    private var exifToggleButton: FloatingGlassActionButton!
    private var exifGlassWrapper: NSView!
    private var currentPeakHDRForEXIF: Float?
    private var exifFetchGeneration: UInt64 = 0

    private var currentPhotoURL: URL? {
        guard currentIndex >= 0 && currentIndex < photoURLs.count else { return nil }
        return photoURLs[currentIndex]
    }

    static func main() {
        let app = NSApplication.shared
        app.setActivationPolicy(.regular)
        let delegate = AppDelegate()
        app.delegate = delegate
        app.run()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let device = MTLCreateSystemDefaultDevice(),
              let queue = device.makeCommandQueue() else {
            fatalError("当前设备不支持 Metal GPU 加速")
        }

        self.loader = RAWImageLoader(device: device, commandQueue: queue)
        self.sdManager = SDCardManager()
        self.browserDrawer = BrowserDrawerController()
        self.exifInspector = EXIFInspectorController()

        setupMenuBar()
        setupWindow(device: device, queue: queue)
        setupBorderlessTopOverlay()
        wireBrowserDrawerCallbacks()
        wireEXIFInspectorCallbacks()
        refreshMediaSources(autoSelectSDIfNoneActive: false)

        sdManager.onVolumesChanged = { [weak self] in
            Task { @MainActor in
                self?.refreshMediaSources(autoSelectSDIfNoneActive: false)
            }
        }

        let cliURLs = CommandLine.arguments
            .dropFirst()
            .filter { !$0.hasPrefix("-") }
            .map { URL(fileURLWithPath: $0) }
            .filter { FileManager.default.fileExists(atPath: $0.path) }

        if !cliURLs.isEmpty {
            handleIncomingURLs(cliURLs)
        }

        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        true
    }

    func applicationWillTerminate(_ notification: Notification) {
        activeScopedFolderURL?.stopAccessingSecurityScopedResource()
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        if !urls.isEmpty {
            handleIncomingURLs(urls)
        }
    }

    // MARK: - Main Pure-CAMetalLayer Window
    private func setupWindow(device: MTLDevice, queue: MTLCommandQueue) {
        let screenRect = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let winW = min(max(1180.0, screenRect.width * 0.80), 1680.0)
        let winH = min(max(760.0, screenRect.height * 0.84), 1120.0)
        let contentRect = NSRect(
            x: screenRect.midX - winW * 0.5,
            y: screenRect.midY - winH * 0.5,
            width: winW,
            height: winH
        )

        window = NSWindow(
            contentRect: contentRect,
            styleMask: [.titled, .closable, .miniaturizable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.appearance = NSAppearance(named: .darkAqua)
        window.title = "RAW HDR Viewer"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovableByWindowBackground = false
        window.backgroundColor = NSColor(calibratedWhite: 0.01, alpha: 1.0)
        window.minSize = NSSize(width: 820, height: 480)
        window.collectionBehavior = [.fullScreenPrimary]

        canvasView = InteractiveMetalCanvasView(device: device, commandQueue: queue)
        canvasView.frame = NSRect(origin: .zero, size: contentRect.size)
        canvasView.autoresizingMask = [.width, .height]
        canvasView.onFilesDropped = { [weak self] urls in
            self?.handleIncomingURLs(urls)
        }
        canvasView.onHUDUpdate = { [weak self] state in
            self?.updateHUD(state)
        }
        canvasView.onNavigateDelta = { [weak self] delta in
            self?.navigate(by: delta)
        }
        canvasView.onNavigateFolderDelta = { [weak self] delta in
            self?.navigateFolder(by: delta)
        }
        canvasView.onToggleBrowser = { [weak self] in
            self?.toggleBrowserDrawer(nil)
        }
        canvasView.onToggleEXIF = { [weak self] in
            self?.toggleEXIFInspector(nil)
        }
        canvasView.onOpenInCameraRaw = { [weak self] in
            self?.openCurrentInCameraRaw(nil)
        }

        window.contentView = canvasView
        setupEmptyStateOverlay(in: canvasView)

        let repEvents: [Notification.Name] = [
            NSWindow.didResizeNotification,
            NSWindow.didMoveNotification,
            NSWindow.didEnterFullScreenNotification,
            NSWindow.didExitFullScreenNotification
        ]
        for name in repEvents {
            NotificationCenter.default.addObserver(
                self,
                selector: #selector(repositionChildOverlays),
                name: name,
                object: window
            )
        }

        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(canvasView)
    }

    private func setupEmptyStateOverlay(in parent: NSView, animated: Bool = false) {
        if let existing = emptyOverlayView {
            existing.removeFromSuperview()
        }

        let container = NSView()
        container.wantsLayer = true
        container.translatesAutoresizingMaskIntoConstraints = false
        parent.addSubview(container)

        let title = NSTextField(labelWithString: "拖入 SD 卡、文件夹或照片")
        title.font = NSFont.systemFont(ofSize: 19, weight: .semibold)
        title.textColor = NSColor(white: 0.92, alpha: 1.0)
        title.alignment = .center

        let subtitle = NSTextField(
            labelWithString: "Tab 目录面板  ·  [ / ] 切换目录  ·  ← / → 翻页  ·  E 跳转 Camera Raw"
        )
        subtitle.font = NSFont.systemFont(ofSize: 12.5, weight: .regular)
        subtitle.textColor = NSColor(white: 0.52, alpha: 1.0)
        subtitle.alignment = .center
        subtitle.maximumNumberOfLines = 1

        let sdBtn = NSButton(title: "读取 SD 卡", target: self, action: #selector(openFirstSDCardAction(_:)))
        sdBtn.bezelStyle = .rounded
        sdBtn.controlSize = .large
        sdBtn.bezelColor = NSColor(calibratedRed: 0.16, green: 0.56, blue: 0.98, alpha: 1.0)
        sdBtn.isHidden = true
        self.emptySDCardButton = sdBtn

        let openFolderBtn = NSButton(title: "打开文件夹… (⌘⇧O)", target: self, action: #selector(openFolderAction(_:)))
        openFolderBtn.bezelStyle = .rounded
        openFolderBtn.controlSize = .large

        let openFileBtn = NSButton(title: "打开照片… (⌘O)", target: self, action: #selector(openDocument(_:)))
        openFileBtn.bezelStyle = .rounded
        openFileBtn.controlSize = .large

        let btnRow = NSStackView(views: [sdBtn, openFolderBtn, openFileBtn])
        btnRow.orientation = .horizontal
        btnRow.spacing = 12

        let stack = NSStackView(views: [title, subtitle, btnRow])
        stack.orientation = .vertical
        stack.alignment = .centerX
        stack.spacing = 14
        stack.translatesAutoresizingMaskIntoConstraints = false
        container.addSubview(stack)

        NSLayoutConstraint.activate([
            container.centerXAnchor.constraint(equalTo: parent.centerXAnchor),
            container.centerYAnchor.constraint(equalTo: parent.centerYAnchor),
            stack.topAnchor.constraint(equalTo: container.topAnchor),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor)
        ])

        self.emptyOverlayView = container

        if animated {
            container.alphaValue = 0.0
            NSAnimationContext.runAnimationGroup { ctx in
                ctx.duration = 0.28
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.16, 1.0, 0.30, 1.0)
                ctx.allowsImplicitAnimation = true
                container.animator().alphaValue = 1.0
            }
        }
    }

    private func dismissEmptyStateOverlayAnimated() {
        guard let empty = emptyOverlayView else { return }
        emptyOverlayView = nil
        emptySDCardButton = nil

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.20
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.4, 0.0, 1.0, 1.0)
            ctx.allowsImplicitAnimation = true
            empty.animator().alphaValue = 0.0
        }, completionHandler: {
            Task { @MainActor in
                // Remove from canvasView completely so 16-bit XDR Metal scanout keeps zero subviews!
                empty.removeFromSuperview()
            }
        })
    }

    private func presentHUDWindowAnimated() {
        guard hudWindow.parent == nil else { return }
        window.addChildWindow(hudWindow, ordered: .above)
        repositionChildOverlays()

        let targetFrame = hudWindow.frame
        var startFrame = targetFrame
        startFrame.origin.y += 8.0
        hudWindow.alphaValue = 0.0
        hudWindow.setFrame(startFrame, display: true)

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.30
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.16, 1.0, 0.30, 1.0)
            ctx.allowsImplicitAnimation = true
            hudWindow.animator().setFrame(targetFrame, display: true)
            hudWindow.animator().alphaValue = 1.0
        }
    }

    private func dismissHUDWindowAnimated() {
        guard hudWindow.parent != nil else { return }
        let targetWindow = hudWindow!
        var endFrame = targetWindow.frame
        endFrame.origin.y += 6.0

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.18
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.4, 0.0, 1.0, 1.0)
            ctx.allowsImplicitAnimation = true
            targetWindow.animator().setFrame(endFrame, display: true)
            targetWindow.animator().alphaValue = 0.0
        }, completionHandler: { [weak self] in
            Task { @MainActor in
                guard let self = self, self.photoURLs.isEmpty else { return }
                if let parent = targetWindow.parent {
                    parent.removeChildWindow(targetWindow)
                }
                targetWindow.orderOut(nil)
                targetWindow.alphaValue = 1.0
            }
        })
    }

    private func clearLoadedSessionToWelcome(hideDrawer: Bool) {
        _ = loader.nextGeneration()
        loader.cancelPrefetch()
        loader.pruneCache(keeping: [])

        activeFolderURL = nil
        activeFolders = []
        photoURLs = []
        currentIndex = 0

        browserDrawer.updateFolders([], activeURL: nil)
        browserDrawer.updatePhotos([], activeIndex: 0, folderChanged: true)
        if hideDrawer && browserDrawer.isVisible {
            browserDrawer.hide(animated: true)
            updateSidebarButtonTint()
        }
        if exifInspector.isVisible {
            exifInspector.hide(animated: true)
            updateEXIFButtonTint()
        }
        exifInspector.update(info: nil)

        canvasView.clearPhoto()
        dismissHUDWindowAnimated()
        window.title = "RAW HDR Viewer"

        if emptyOverlayView == nil {
            setupEmptyStateOverlay(in: canvasView, animated: true)
            if let sdBtn = emptySDCardButton {
                if let firstVol = sdManager.detectMountedCameraVolumes().first {
                    sdBtn.title = firstVol.quickButtonTitle
                    sdBtn.isHidden = false
                } else {
                    sdBtn.isHidden = true
                }
            }
        }
    }

    // MARK: - Borderless Top Overlay (iOS 27 Progressive Glass Typography + Individual Liquid Glass Controls)
    private func makeFloatingTextLabel(width: CGFloat, alignment: NSTextAlignment = .center, size: CGFloat = 12, weight: NSFont.Weight = .medium, alpha: CGFloat = 0.94) -> NSTextField {
        let tf = NSTextField(labelWithString: "")
        tf.font = NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
        tf.textColor = NSColor(white: 1.0, alpha: alpha)
        tf.alignment = alignment
        tf.lineBreakMode = .byTruncatingMiddle
        tf.translatesAutoresizingMaskIntoConstraints = false
        let shadow = NSShadow()
        shadow.shadowColor = NSColor(white: 0.0, alpha: 0.72)
        shadow.shadowOffset = NSSize(width: 0, height: -0.5)
        shadow.shadowBlurRadius = 4.5
        tf.shadow = shadow
        tf.widthAnchor.constraint(equalToConstant: width).isActive = true
        return tf
    }

    private func makeDotSeparator() -> NSTextField {
        let dot = NSTextField(labelWithString: "·")
        dot.font = NSFont.systemFont(ofSize: 12, weight: .bold)
        dot.textColor = NSColor(white: 1.0, alpha: 0.42)
        let shadow = NSShadow()
        shadow.shadowColor = NSColor(white: 0.0, alpha: 0.45)
        shadow.shadowOffset = NSSize(width: 0, height: -0.5)
        shadow.shadowBlurRadius = 2.5
        dot.shadow = shadow
        return dot
    }

    private func wrapInLiquidGlassCapsule(_ child: NSView, width: CGFloat, height: CGFloat, tint: NSColor? = nil) -> NSView {
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView()
            glass.style = .clear
            glass.cornerRadius = height * 0.5
            glass.tintColor = tint
            if #available(macOS 27.0, *) {
                glass.effectIsInteractive = true
            }
            glass.contentView = child
            glass.translatesAutoresizingMaskIntoConstraints = false
            NSLayoutConstraint.activate([
                glass.widthAnchor.constraint(equalToConstant: width),
                glass.heightAnchor.constraint(equalToConstant: height)
            ])
            return glass
        } else {
            let box = NSView()
            box.wantsLayer = true
            box.layer?.backgroundColor = (tint ?? NSColor(white: 0.1, alpha: 0.45)).cgColor
            box.layer?.cornerRadius = height * 0.5
            box.layer?.borderWidth = 0.5
            box.layer?.borderColor = NSColor(white: 1.0, alpha: 0.22).cgColor
            box.translatesAutoresizingMaskIntoConstraints = false
            child.translatesAutoresizingMaskIntoConstraints = false
            box.addSubview(child)
            NSLayoutConstraint.activate([
                box.widthAnchor.constraint(equalToConstant: width),
                box.heightAnchor.constraint(equalToConstant: height),
                child.leadingAnchor.constraint(equalTo: box.leadingAnchor),
                child.trailingAnchor.constraint(equalTo: box.trailingAnchor),
                child.topAnchor.constraint(equalTo: box.topAnchor),
                child.bottomAnchor.constraint(equalTo: box.bottomAnchor)
            ])
            return box
        }
    }

    private func loadBrandFont(size: CGFloat) -> NSFont {
        if let fontURL = Bundle.main.url(forResource: "GoogleSans-Medium", withExtension: "ttf") {
            CTFontManagerRegisterFontsForURL(fontURL as CFURL, .process, nil)
        }
        if let googleSans = NSFont(name: "GoogleSans-Medium", size: size) {
            return googleSans
        }
        return NSFont.systemFont(ofSize: size, weight: .medium)
    }

    /// Bespoke transparent floating brand mark derived from our AppIcon prism-frame identity
    /// (no square tile background, matching Antigravity's floating header lockup).
    private func makeFloatingBrandMarkImage(size: CGSize = NSSize(width: 19, height: 19)) -> NSImage {
        let img = NSImage(size: size, flipped: false) { rect in
            guard let ctx = NSGraphicsContext.current?.cgContext else { return false }
            ctx.setAllowsAntialiasing(true)
            ctx.setShouldAntialias(true)

            let s = min(rect.width, rect.height)
            let ox = (rect.width - s) * 0.5
            let oy = (rect.height - s) * 0.5
            let colorSpace = CGColorSpaceCreateDeviceRGB()

            // Subtle ambient shadow so the transparent glyph stays crisp even over bright HDR clouds
            ctx.saveGState()
            ctx.setShadow(offset: CGSize(width: 0, height: -0.6), blur: 2.6, color: NSColor(white: 0.0, alpha: 0.50).cgColor)

            // 1) Radiant HDR diagonal beam + upper-right solar flare (signature blue -> white -> warm amber)
            let beamPath = CGMutablePath()
            beamPath.move(to: CGPoint(x: ox + s * 0.22, y: oy + s * 0.14))
            beamPath.addLine(to: CGPoint(x: ox + s * 0.44, y: oy + s * 0.14))
            beamPath.addLine(to: CGPoint(x: ox + s * 0.84, y: oy + s * 0.88))
            beamPath.addLine(to: CGPoint(x: ox + s * 0.62, y: oy + s * 0.88))
            beamPath.closeSubpath()

            ctx.saveGState()
            ctx.addPath(beamPath)
            ctx.clip()
            let beamColors = [
                NSColor(calibratedRed: 0.44, green: 0.78, blue: 1.00, alpha: 0.92).cgColor,
                NSColor(calibratedRed: 0.97, green: 0.99, blue: 1.00, alpha: 1.00).cgColor,
                NSColor(calibratedRed: 1.00, green: 0.78, blue: 0.36, alpha: 0.96).cgColor
            ] as CFArray
            if let grad = CGGradient(colorsSpace: colorSpace, colors: beamColors, locations: [0.0, 0.52, 1.0]) {
                ctx.drawLinearGradient(
                    grad,
                    start: CGPoint(x: ox + s * 0.24, y: oy + s * 0.18),
                    end: CGPoint(x: ox + s * 0.82, y: oy + s * 0.84),
                    options: [.drawsBeforeStartLocation, .drawsAfterEndLocation]
                )
            }
            ctx.restoreGState()

            // Soft specular flare dot where the beam pierces the upper-right rim
            ctx.saveGState()
            let flareCenter = CGPoint(x: ox + s * 0.70, y: oy + s * 0.76)
            let flareColors = [
                NSColor(white: 1.0, alpha: 0.95).cgColor,
                NSColor(calibratedRed: 1.0, green: 0.86, blue: 0.54, alpha: 0.45).cgColor,
                NSColor(calibratedRed: 0.62, green: 0.84, blue: 1.0, alpha: 0.0).cgColor
            ] as CFArray
            if let flareGrad = CGGradient(colorsSpace: colorSpace, colors: flareColors, locations: [0.0, 0.45, 1.0]) {
                ctx.drawRadialGradient(
                    flareGrad,
                    startCenter: flareCenter,
                    startRadius: 0,
                    endCenter: flareCenter,
                    endRadius: s * 0.24,
                    options: []
                )
            }
            ctx.restoreGState()

            // 2) Clean frosted glass vertical viewfinder frame (matches AppIconMaster.png silhouette)
            let frameRect = CGRect(
                x: ox + s * 0.21,
                y: oy + s * 0.12,
                width: s * 0.58,
                height: s * 0.74
            )
            let framePath = CGPath(roundedRect: frameRect, cornerWidth: s * 0.16, cornerHeight: s * 0.16, transform: nil)
            let strokeWidth = max(1.6, s * 0.115)
            let strokedFrame = framePath.copy(strokingWithWidth: strokeWidth, lineCap: .round, lineJoin: .round, miterLimit: 2)

            ctx.saveGState()
            ctx.addPath(strokedFrame)
            ctx.clip()
            let rimColors = [
                NSColor(white: 1.0, alpha: 0.95).cgColor,
                NSColor(white: 0.88, alpha: 0.78).cgColor,
                NSColor(white: 0.76, alpha: 0.72).cgColor
            ] as CFArray
            if let rimGrad = CGGradient(colorsSpace: colorSpace, colors: rimColors, locations: [0.0, 0.5, 1.0]) {
                ctx.drawLinearGradient(
                    rimGrad,
                    start: CGPoint(x: frameRect.midX, y: frameRect.maxY),
                    end: CGPoint(x: frameRect.midX, y: frameRect.minY),
                    options: []
                )
            }
            ctx.restoreGState()

            ctx.restoreGState()
            return true
        }
        img.isTemplate = false
        return img
    }

    private func setupBorderlessTopOverlay() {
        // --- ROW 1: Bespoke floating brand lockup (transparent vector glyph + Google Sans Medium) ---
        // Vertically centered directly on the live screen midY of macOS traffic light buttons.
        let bPanel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 236, height: 32),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        bPanel.appearance = NSAppearance(named: .darkAqua)
        bPanel.isOpaque = false
        bPanel.backgroundColor = .clear
        bPanel.hasShadow = false
        bPanel.level = .normal
        bPanel.hidesOnDeactivate = true
        bPanel.collectionBehavior = [.fullScreenAuxiliary]

        let row1 = TransparentTopDragView(frame: NSRect(x: 0, y: 0, width: 236, height: 32))
        row1.mainWindow = window

        let brandMark = NSImageView()
        brandMark.image = makeFloatingBrandMarkImage(size: NSSize(width: 19, height: 19))
        brandMark.imageScaling = .scaleProportionallyUpOrDown
        brandMark.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            brandMark.widthAnchor.constraint(equalToConstant: 19),
            brandMark.heightAnchor.constraint(equalToConstant: 19)
        ])

        let brandFont = loadBrandFont(size: 14.5)
        let brandShadow = NSShadow()
        brandShadow.shadowColor = NSColor(white: 0.0, alpha: 0.62)
        brandShadow.shadowOffset = NSSize(width: 0, height: -0.5)
        brandShadow.shadowBlurRadius = 4.0

        let brandAttrs: [NSAttributedString.Key: Any] = [
            .font: brandFont,
            .foregroundColor: NSColor(white: 1.0, alpha: 0.94),
            .kern: -0.25,
            .baselineOffset: -0.8,
            .shadow: brandShadow
        ]
        let appBrandLabel = NSTextField(labelWithAttributedString: NSAttributedString(string: "RAW HDR Viewer", attributes: brandAttrs))
        appBrandLabel.translatesAutoresizingMaskIntoConstraints = false

        let brandStack = NSStackView(views: [brandMark, appBrandLabel])
        brandStack.orientation = .horizontal
        brandStack.alignment = .centerY
        brandStack.spacing = 7
        brandStack.translatesAutoresizingMaskIntoConstraints = false
        row1.addSubview(brandStack)

        NSLayoutConstraint.activate([
            brandStack.centerXAnchor.constraint(equalTo: row1.centerXAnchor),
            brandStack.centerYAnchor.constraint(equalTo: row1.centerYAnchor)
        ])

        bPanel.contentView = row1
        self.brandWindow = bPanel

        // --- ROW 2: Full-width edge-to-edge photo bar (42pt tall) cleanly below the 28pt traffic-light strip ---
        let row2Height: CGFloat = 42.0
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 980, height: row2Height),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false
        panel.level = .normal
        panel.hidesOnDeactivate = true
        panel.collectionBehavior = [.fullScreenAuxiliary]

        let row2 = TransparentTopDragView(frame: NSRect(x: 0, y: 0, width: 980, height: row2Height))
        row2.mainWindow = window

        // 1) Left section: Clean Apple-HIG circular Liquid Glass Home + Sidebar toggle + Folder Nav + Filename
        let homeButton = FloatingGlassActionButton()
        homeButton.target = self
        homeButton.action = #selector(returnToHomeAction(_:))
        homeButton.toolTip = "返回首页重新选择照片、文件夹或 SD 卡"
        homeButton.setContent(text: "", symbolName: "house", color: NSColor(white: 1.0, alpha: 0.92))
        let homeGlassWrapper = wrapInLiquidGlassCapsule(homeButton, width: 28, height: 28, tint: nil)

        sidebarToggleButton = FloatingGlassActionButton()
        sidebarToggleButton.target = self
        sidebarToggleButton.action = #selector(toggleBrowserDrawer(_:))
        sidebarToggleButton.toolTip = "显示 / 隐藏目录侧边栏 (Tab / ⌘B)"
        sidebarToggleButton.setContent(text: "", symbolName: "sidebar.left", color: NSColor(white: 1.0, alpha: 0.94))
        sidebarGlassWrapper = wrapInLiquidGlassCapsule(sidebarToggleButton, width: 28, height: 28, tint: nil)

        prevButton = FloatingGlassActionButton()
        prevButton.target = self
        prevButton.action = #selector(prevPhotoClicked(_:))
        prevButton.toolTip = "上一张 (←)"
        prevButton.setContent(text: "", symbolName: "chevron.left", color: NSColor(white: 1.0, alpha: 0.92))
        prevButton.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            prevButton.widthAnchor.constraint(equalToConstant: 24),
            prevButton.heightAnchor.constraint(equalToConstant: 24)
        ])

        indexLabel = makeFloatingTextLabel(width: 56, alignment: .center, size: 12, weight: .semibold, alpha: 0.88)

        nextButton = FloatingGlassActionButton()
        nextButton.target = self
        nextButton.action = #selector(nextPhotoClicked(_:))
        nextButton.toolTip = "下一张 (→)"
        nextButton.setContent(text: "", symbolName: "chevron.right", color: NSColor(white: 1.0, alpha: 0.92))
        nextButton.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            nextButton.widthAnchor.constraint(equalToConstant: 24),
            nextButton.heightAnchor.constraint(equalToConstant: 24)
        ])

        let navStack = NSStackView(views: [prevButton, indexLabel, nextButton])
        navStack.orientation = .horizontal
        navStack.alignment = .centerY
        navStack.spacing = 2
        navStack.translatesAutoresizingMaskIntoConstraints = false
        self.navGroupView = navStack

        fileNameLabel = makeFloatingTextLabel(width: 132, alignment: .left, size: 13, weight: .semibold, alpha: 1.0)

        let leftStack = NSStackView(views: [homeGlassWrapper, sidebarGlassWrapper, navStack, fileNameLabel])
        leftStack.orientation = .horizontal
        leftStack.alignment = .centerY
        leftStack.spacing = 10
        leftStack.setCustomSpacing(6, after: homeGlassWrapper)
        leftStack.setCustomSpacing(12, after: sidebarGlassWrapper)
        leftStack.translatesAutoresizingMaskIntoConstraints = false

        // 2) Center section: Strictly Fixed-Width Floating Telemetry Columns
        resolutionLabel = makeFloatingTextLabel(width: 82, alignment: .center, size: 12, weight: .medium, alpha: 0.90)
        peakHDRLabel    = makeFloatingTextLabel(width: 86, alignment: .center, size: 12, weight: .medium, alpha: 0.90)
        peakHDRLabel.toolTip = "RAW 照片本身包含的高光动态范围余量（超出标准白点的档数 EV）"
        screenEDRLabel  = makeFloatingTextLabel(width: 98, alignment: .center, size: 12, weight: .medium, alpha: 0.94)
        screenEDRLabel.toolTip = "当前 Mac 屏幕实时激发输出的高光峰值亮度（尼特 nit）"
        zoomLabel       = makeFloatingTextLabel(width: 78, alignment: .center, size: 12, weight: .semibold, alpha: 0.98)

        let centerStack = NSStackView(views: [
            resolutionLabel, makeDotSeparator(),
            peakHDRLabel, makeDotSeparator(),
            screenEDRLabel, makeDotSeparator(),
            zoomLabel
        ])
        centerStack.orientation = .horizontal
        centerStack.alignment = .centerY
        centerStack.spacing = 6
        centerStack.translatesAutoresizingMaskIntoConstraints = false

        // 3) Right section: Individual Native Liquid Glass Capsules
        hdrToggleButton = FloatingGlassActionButton()
        hdrToggleButton.target = self
        hdrToggleButton.action = #selector(toggleHDRClicked(_:))
        hdrToggleButton.toolTip = "点击或按 H 键切换 HDR / SDR 高光对比"
        hdrGlassWrapper = wrapInLiquidGlassCapsule(
            hdrToggleButton,
            width: 74,
            height: 28,
            tint: NSColor(calibratedRed: 0.14, green: 0.72, blue: 0.38, alpha: 0.16)
        )

        let hasPhotoshop = (findPhotoshopAppURL() != nil)
        cameraRawButton = FloatingGlassActionButton()
        cameraRawButton.target = self
        cameraRawButton.action = #selector(openCurrentInCameraRaw(_:))
        if hasPhotoshop {
            cameraRawButton.toolTip = "在 Photoshop Camera Raw 中直接打开编辑 (E / ⌘E)"
            cameraRawButton.setContent(
                text: "Camera Raw",
                symbolName: "arrow.up.forward.app",
                color: NSColor(calibratedRed: 0.56, green: 0.86, blue: 1.0, alpha: 1.0)
            )
        } else {
            // Greyed-out visual state when Adobe Photoshop is not installed; clicking still explains gently
            cameraRawButton.toolTip = "未检测到 Adobe Photoshop（安装后可一键跳转 Camera Raw）"
            cameraRawButton.setContent(
                text: "Camera Raw",
                symbolName: "arrow.up.forward.app",
                color: NSColor(white: 0.72, alpha: 0.45)
            )
        }
        let cameraRawGlass = wrapInLiquidGlassCapsule(
            cameraRawButton,
            width: 110,
            height: 28,
            tint: hasPhotoshop ? NSColor(calibratedRed: 0.12, green: 0.52, blue: 0.96, alpha: 0.16) : nil
        )

        exifToggleButton = FloatingGlassActionButton()
        exifToggleButton.target = self
        exifToggleButton.action = #selector(toggleEXIFInspector(_:))
        exifToggleButton.toolTip = "显示 / 隐藏照片 EXIF 拍摄信息 (I / ⌘I)"
        exifToggleButton.setContent(text: "", symbolName: "info.circle", color: NSColor(white: 1.0, alpha: 0.90))
        exifGlassWrapper = wrapInLiquidGlassCapsule(exifToggleButton, width: 28, height: 28, tint: nil)

        let rightStack = NSStackView(views: [hdrGlassWrapper, cameraRawGlass, exifGlassWrapper])
        rightStack.orientation = .horizontal
        rightStack.alignment = .centerY
        rightStack.spacing = 8
        rightStack.translatesAutoresizingMaskIntoConstraints = false

        let rightContainer: NSView
        if #available(macOS 26.0, *) {
            let glassContainer = NSGlassEffectContainerView()
            glassContainer.spacing = 8
            glassContainer.contentView = rightStack
            glassContainer.translatesAutoresizingMaskIntoConstraints = false
            rightContainer = glassContainer
        } else {
            rightContainer = rightStack
        }

        row2.addSubview(leftStack)
        row2.addSubview(centerStack)
        row2.addSubview(rightContainer)

        let centerXConstraint = centerStack.centerXAnchor.constraint(equalTo: row2.centerXAnchor)
        centerXConstraint.priority = .defaultHigh

        NSLayoutConstraint.activate([
            leftStack.leadingAnchor.constraint(equalTo: row2.leadingAnchor, constant: 14),
            leftStack.centerYAnchor.constraint(equalTo: row2.centerYAnchor),

            centerXConstraint,
            centerStack.centerYAnchor.constraint(equalTo: row2.centerYAnchor),
            centerStack.leadingAnchor.constraint(greaterThanOrEqualTo: leftStack.trailingAnchor, constant: 10),
            centerStack.trailingAnchor.constraint(lessThanOrEqualTo: rightContainer.leadingAnchor, constant: -10),

            rightContainer.trailingAnchor.constraint(equalTo: row2.trailingAnchor, constant: -14),
            rightContainer.centerYAnchor.constraint(equalTo: row2.centerYAnchor)
        ])

        panel.contentView = row2
        self.hudWindow = panel

        // Attach Row 1 centered brand immediately so even the empty welcome screen has the clean centered logo!
        window.addChildWindow(brandWindow, ordered: .above)
        repositionChildOverlays()
        DispatchQueue.main.async { [weak self] in
            self?.repositionChildOverlays()
        }
    }

    @objc private func repositionChildOverlays() {
        let isFullScreen = window.styleMask.contains(.fullScreen)
        let winFrame = window.frame

        // Measure the exact live screen midY of the macOS traffic-light close button so Row 1 is pixel-parallel!
        var trafficCenterY = winFrame.maxY - 19.0
        var row1BottomY = winFrame.maxY - 34.0
        if !isFullScreen, let closeBtn = window.standardWindowButton(.closeButton) {
            let rectInWin = closeBtn.convert(closeBtn.bounds, to: nil)
            let rectInScreen = window.convertToScreen(rectInWin)
            if rectInScreen.height > 1.0 {
                trafficCenterY = rectInScreen.midY
                row1BottomY = min(rectInScreen.minY - 6.0, winFrame.maxY - 32.0)
            }
        }

        if let brandWindow = brandWindow {
            if isFullScreen {
                if brandWindow.parent != nil {
                    window.removeChildWindow(brandWindow)
                }
                brandWindow.orderOut(nil)
            } else {
                if brandWindow.parent == nil {
                    window.addChildWindow(brandWindow, ordered: .above)
                }
                let bw: CGFloat = 236.0
                let bh: CGFloat = 32.0
                let bFrame = NSRect(
                    x: round(winFrame.midX - bw * 0.5),
                    y: round(trafficCenterY - bh * 0.5),
                    width: bw,
                    height: bh
                )
                if brandWindow.frame != bFrame {
                    brandWindow.setFrame(bFrame, display: true)
                }
            }
        }

        if let hudWindow = hudWindow, hudWindow.parent != nil {
            let row2Height: CGFloat = 42.0
            let row2TopY = isFullScreen ? (winFrame.maxY - 4.0) : row1BottomY
            let targetFrame = NSRect(
                x: round(winFrame.minX),
                y: round(row2TopY - row2Height),
                width: round(winFrame.width),
                height: row2Height
            )
            if hudWindow.frame != targetFrame {
                hudWindow.setFrame(targetFrame, display: true)
            }
        }

        if browserDrawer.isVisible {
            browserDrawer.reposition(relativeTo: window)
        }
        if exifInspector.isVisible {
            exifInspector.reposition(relativeTo: window)
        }
    }

    private func updateEXIFButtonTint() {
        let open = exifInspector.isVisible
        exifToggleButton.setContent(
            text: "",
            symbolName: open ? "info.circle.fill" : "info.circle",
            color: NSColor(white: 1.0, alpha: open ? 1.0 : 0.86)
        )
        if #available(macOS 26.0, *), let g = exifGlassWrapper as? NSGlassEffectView {
            g.tintColor = open ? NSColor(white: 0.0, alpha: 0.14) : nil
        }
    }

    private func updateSidebarButtonTint() {
        // Follow Apple macOS HIG: keep the sidebar toggle button clean neutral Liquid Glass (no muddy blue fill!)
        let open = browserDrawer.isVisible
        sidebarToggleButton.setContent(
            text: "",
            symbolName: "sidebar.left",
            color: NSColor(white: 1.0, alpha: open ? 1.0 : 0.86)
        )
        if #available(macOS 26.0, *), let g = sidebarGlassWrapper as? NSGlassEffectView {
            g.tintColor = open ? NSColor(white: 0.0, alpha: 0.14) : nil
        }
    }

    private func updateHUD(_ state: CanvasHUDState) {
        if state.hasPhoto {
            dismissEmptyStateOverlayAnimated()
            if hudWindow.parent == nil {
                presentHUDWindowAnimated()
            }
        } else {
            return
        }

        let hasMultiple = photoURLs.count > 1
        navGroupView.isHidden = !hasMultiple
        if hasMultiple {
            indexLabel.stringValue = "\(currentIndex + 1)/\(photoURLs.count)"
            prevButton.isEnabled = currentIndex > 0
            nextButton.isEnabled = currentIndex < photoURLs.count - 1
        }

        fileNameLabel.stringValue = state.fileName
        resolutionLabel.stringValue = "\(state.pixelWidth)×\(state.pixelHeight)"

        if state.isPreviewDecoding {
            peakHDRLabel.stringValue = "解码中…"
        } else {
            let peak = max(1.0, state.peakHDR)
            let stops = log2(peak)
            if stops >= 0.1 {
                peakHDRLabel.stringValue = String(format: "HDR +%.1f EV", stops)
            } else {
                peakHDRLabel.stringValue = "标准动态范围"
            }
        }

        // Round nicely to nearest 10 nits for calm, readable hardware telemetry
        let roundedOutputNits = Int(round(state.activeOutputNits / 10.0) * 10.0)
        if state.hdrEnabled && state.activeOutputNits > state.sdrWhiteNits * 1.08 {
            screenEDRLabel.stringValue = "激发 \(roundedOutputNits) nit"
        } else {
            let roundedSDR = Int(round(state.sdrWhiteNits / 10.0) * 10.0)
            screenEDRLabel.stringValue = "SDR \(roundedSDR) nit"
        }

        let nativePct = Int(round(state.zoomRelativeToNativePixel * 100.0))
        if abs(state.zoomRelativeToFit - 1.0) < 0.008 {
            zoomLabel.stringValue = "适应 \(nativePct)%"
        } else if abs(state.zoomRelativeToNativePixel - 1.0) < 0.015 {
            zoomLabel.stringValue = "100% 1:1"
        } else {
            zoomLabel.stringValue = "\(nativePct)%"
        }

        if state.hdrEnabled {
            hdrToggleButton.setContent(
                text: "HDR",
                symbolName: "sun.max.fill",
                color: NSColor(calibratedRed: 0.48, green: 1.0, blue: 0.68, alpha: 1.0)
            )
            if #available(macOS 26.0, *), let g = hdrGlassWrapper as? NSGlassEffectView {
                g.tintColor = NSColor(calibratedRed: 0.14, green: 0.72, blue: 0.38, alpha: 0.16)
            }
        } else {
            hdrToggleButton.setContent(
                text: "SDR",
                symbolName: "sun.min",
                color: NSColor(white: 0.92, alpha: 0.88)
            )
            if #available(macOS 26.0, *), let g = hdrGlassWrapper as? NSGlassEffectView {
                g.tintColor = nil
            }
        }
    }

    // MARK: - SD Card & Multi-Folder Browser Wiring
    private func wireBrowserDrawerCallbacks() {
        browserDrawer.onSelectSource = { [weak self] source in
            self?.selectMediaSource(source, openFirstFolder: true)
        }
        browserDrawer.onRequestEjectVolume = { [weak self] volumeURL in
            self?.ejectSDCard(volumeURL: volumeURL)
        }
        browserDrawer.onRequestSortToggle = { [weak self] newestFirst in
            guard let self = self, let src = self.activeSource else { return }
            self.scanAndDisplayFolders(for: src, newestFirst: newestFirst, autoOpenFirst: false)
        }
        browserDrawer.onSelectFolder = { [weak self] folder in
            self?.openFolderItem(folder)
        }
        browserDrawer.onSelectPhotoIndex = { [weak self] idx in
            guard let self = self, idx >= 0 && idx < self.photoURLs.count else { return }
            self.lastNavDirection = idx >= self.currentIndex ? 1 : -1
            self.currentIndex = idx
            self.openPhotoAtCurrentIndex(syncDrawerList: false)
        }
        browserDrawer.onResolveRemoteMeta = { [weak self] url in
            guard let dto = self?.bridgePhotosByURL[url] else { return nil }
            let sizeMB = Double(dto.sizeBytes) / (1024.0 * 1024.0)
            return sizeMB >= 0.1
                ? String(format: "%@ · %.1f MB", dto.ext.uppercased(), sizeMB)
                : dto.ext.uppercased()
        }
        browserDrawer.onCachedRemoteThumbnail = { [weak self] url in
            guard let self = self,
                  let dto = self.bridgePhotosByURL[url],
                  let client = self.activeBridgeClient else { return nil }
            return client.cachedThumbnail(photoID: dto.id)
        }
        browserDrawer.onLoadRemoteThumbnail = { [weak self] url, completion in
            guard let self = self,
                  let dto = self.bridgePhotosByURL[url],
                  let client = self.activeBridgeClient else {
                Task { @MainActor in completion(nil) }
                return
            }
            client.fetchThumbnail(photoID: dto.id, completion: completion)
        }
        browserDrawer.onForwardedKeyEvent = { [weak self] event in
            guard let self = self else { return false }
            let isCmd = event.modifierFlags.contains(.command)
            switch event.keyCode {
            case 48: // Tab
                self.toggleBrowserDrawer(nil)
                return true
            case 123: // Left Arrow
                self.navigate(by: -1)
                return true
            case 124: // Right Arrow
                self.navigate(by: 1)
                return true
            case 126 where isCmd: // Cmd+Up
                self.navigateFolder(by: -1)
                return true
            case 125 where isCmd: // Cmd+Down
                self.navigateFolder(by: 1)
                return true
            case 24, 69: // ⌘+ / =
                self.canvasView.zoomByStepAtCursor(factor: 1.25)
                return true
            case 27, 78: // ⌘- / -
                self.canvasView.zoomByStepAtCursor(factor: 1.0 / 1.25)
                return true
            default:
                break
            }
            if let ch = event.charactersIgnoringModifiers?.lowercased() {
                switch ch {
                case "[":
                    self.navigateFolder(by: -1)
                    return true
                case "]":
                    self.navigateFolder(by: 1)
                    return true
                case "h":
                    self.canvasView.toggleHDRMode()
                    return true
                case "i":
                    self.toggleEXIFInspector(nil)
                    return true
                case "e":
                    self.openCurrentInCameraRaw(nil)
                    return true
                default:
                    break
                }
            }
            return false
        }
    }

    private func wireEXIFInspectorCallbacks() {
        exifInspector.onRequestClose = { [weak self] in
            self?.toggleEXIFInspector(nil)
        }
        exifInspector.onForwardedKeyEvent = { [weak self] event in
            guard let self = self else { return false }
            let isCmd = event.modifierFlags.contains(.command)
            switch event.keyCode {
            case 48: // Tab
                self.toggleBrowserDrawer(nil)
                return true
            case 123: // Left Arrow
                self.navigate(by: -1)
                return true
            case 124: // Right Arrow
                self.navigate(by: 1)
                return true
            case 126 where isCmd:
                self.navigateFolder(by: -1)
                return true
            case 125 where isCmd:
                self.navigateFolder(by: 1)
                return true
            case 24, 69:
                self.canvasView.zoomByStepAtCursor(factor: 1.25)
                return true
            case 27, 78:
                self.canvasView.zoomByStepAtCursor(factor: 1.0 / 1.25)
                return true
            default:
                break
            }
            if let ch = event.charactersIgnoringModifiers?.lowercased() {
                switch ch {
                case "[":
                    self.navigateFolder(by: -1)
                    return true
                case "]":
                    self.navigateFolder(by: 1)
                    return true
                case "h":
                    self.canvasView.toggleHDRMode()
                    return true
                case "i":
                    self.toggleEXIFInspector(nil)
                    return true
                case "e":
                    self.openCurrentInCameraRaw(nil)
                    return true
                default:
                    break
                }
            }
            return false
        }
    }

    @objc private func toggleEXIFInspector(_ sender: Any?) {
        if exifInspector.isVisible {
            exifInspector.hide(animated: true)
        } else {
            refreshEXIFInspectorForCurrentPhoto()
            exifInspector.show(attachedTo: window, animated: true)
        }
        updateEXIFButtonTint()
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(canvasView)
    }

    private func refreshEXIFInspectorForCurrentPhoto(peakHDR: Float? = nil) {
        if let peakHDR {
            currentPeakHDRForEXIF = peakHDR
        }
        guard let url = currentPhotoURL else {
            exifInspector.update(info: nil)
            return
        }

        exifFetchGeneration &+= 1
        let gen = exifFetchGeneration
        let effectivePeak = currentPeakHDRForEXIF

        // Remote LAN Bridge photo: read full EXIF from local 2 GB NVMe cache if available,
        // otherwise show immediate basic info until background RAW arrives.
        if url.scheme == "rawhdr-bridge" {
            guard let dto = bridgePhotosByURL[url], let client = activeBridgeClient else { return }
            if let cachedLocal = client.rawCache.existingCachedFile(serverID: client.config.id, photo: dto) {
                let rawLoader = self.loader!
                DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                    let info = rawLoader.readCaptureInfo(url: cachedLocal, peakHDR: effectivePeak)
                    let displayInfo = PhotoCaptureInfo(
                        fileName: dto.name,
                        fileMetaSummary: info.fileMetaSummary,
                        cameraModel: info.cameraModel,
                        lensModel: info.lensModel,
                        isLikelyManualLens: info.isLikelyManualLens,
                        exposurePills: info.exposurePills,
                        rows: info.rows
                    )
                    Task { @MainActor in
                        guard let self = self, self.exifFetchGeneration == gen else { return }
                        self.exifInspector.update(info: displayInfo)
                    }
                }
            } else {
                let basic = RAWImageLoader.makeBasicCaptureInfo(
                    fileName: dto.name,
                    ext: dto.ext,
                    sizeBytes: dto.sizeBytes,
                    width: 0,
                    height: 0,
                    peakHDR: effectivePeak,
                    statusNote: "原片缓存后自动补全"
                )
                exifInspector.update(info: basic)
            }
            return
        }

        let rawLoader = self.loader!
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            let info = rawLoader.readCaptureInfo(url: url, peakHDR: effectivePeak)
            Task { @MainActor in
                guard let self = self, self.exifFetchGeneration == gen else { return }
                self.exifInspector.update(info: info)
            }
        }
    }

    private func bridgeMediaSources() -> [MediaSource] {
        let configs = BridgeConfigStore.loadServers()
        return configs.map { cfg in
            if bridgeClients[cfg.id]?.config != cfg {
                bridgeClients[cfg.id] = RemoteBridgeClient(config: cfg, rawCache: sharedRemoteCache)
            }
            let rootURL = URL(string: cfg.baseURL) ?? URL(fileURLWithPath: "/")
            return MediaSource(
                id: "bridge:\(cfg.id)",
                displayName: cfg.name,
                browseRootURL: rootURL,
                kind: .remoteBridge(config: cfg)
            )
        }
    }

    private func refreshMediaSources(autoSelectSDIfNoneActive: Bool) {
        let sdSources = sdManager.detectMountedCameraVolumes()
        let bridgeSources = bridgeMediaSources()
        allSources = sdSources + bridgeSources + customLocalSources

        // Update quick SD card / external drive / LAN bridge button on the empty welcome screen
        if let sdBtn = emptySDCardButton {
            if let firstVol = (sdSources + bridgeSources).first {
                sdBtn.title = firstVol.quickButtonTitle
                sdBtn.isHidden = false
            } else {
                sdBtn.isHidden = true
            }
        }

        // Detect if the previously active source (e.g. an ejected SD card) disappeared,
        // or if the currently displayed photo's file vanished from disk.
        let activeSourceDisappeared: Bool
        if let current = activeSource, !allSources.contains(where: { $0.id == current.id }) {
            activeSourceDisappeared = true
            activeSource = allSources.first
        } else {
            activeSourceDisappeared = false
            if activeSource == nil && autoSelectSDIfNoneActive {
                activeSource = allSources.first
            }
        }

        let currentFileDisappeared: Bool = {
            guard let url = currentPhotoURL else { return false }
            if url.scheme == "rawhdr-bridge" { return false }
            return !FileManager.default.fileExists(atPath: url.path)
        }()

        if activeSourceDisappeared || currentFileDisappeared {
            // Immediately purge stale photo list & canvas from the ejected SD card!
            _ = loader.nextGeneration()
            loader.cancelPrefetch()
            loader.pruneCache(keeping: [])
            activeFolderURL = nil
            activeFolders = []
            photoURLs = []
            currentIndex = 0
            browserDrawer.updateFolders([], activeURL: nil)
            browserDrawer.updatePhotos([], activeIndex: 0, folderChanged: true)
        }

        browserDrawer.updateSources(allSources, activeID: activeSource?.id)

        if let src = activeSource {
            scanAndDisplayFolders(for: src, newestFirst: browserDrawer.sortNewestFirst, autoOpenFirst: photoURLs.isEmpty)
        } else {
            clearLoadedSessionToWelcome(hideDrawer: true)
        }
    }

    private func selectMediaSource(_ source: MediaSource, openFirstFolder: Bool) {
        activeSource = source
        browserDrawer.updateSources(allSources, activeID: source.id)
        scanAndDisplayFolders(for: source, newestFirst: browserDrawer.sortNewestFirst, autoOpenFirst: openFirstFolder)
    }

    private func scanAndDisplayFolders(for source: MediaSource, newestFirst: Bool, autoOpenFirst: Bool) {
        let targetSourceID = source.id
        browserDrawer.setScanningState()

        if case .remoteBridge(let cfg) = source.kind {
            let client = bridgeClients[cfg.id] ?? RemoteBridgeClient(config: cfg, rawCache: sharedRemoteCache)
            bridgeClients[cfg.id] = client
            activeBridgeClient = client

            Task {
                do {
                    let remoteFolders = try await client.fetchFolders(newestFirst: newestFirst)
                    await MainActor.run {
                        guard self.activeSource?.id == targetSourceID else { return }
                        var items: [PhotoFolderItem] = []
                        var idMap: [URL: String] = [:]
                        for rf in remoteFolders {
                            let vURL = RemoteBridgeClient.virtualFolderURL(serverID: cfg.id, folderID: rf.id)
                            idMap[vURL] = rf.id
                            items.append(PhotoFolderItem(
                                url: vURL,
                                rawFolderName: rf.rawFolderName,
                                displayTitle: rf.displayTitle,
                                subtitle: rf.subtitle,
                                photoCount: rf.photoCount,
                                sortKey: rf.sortKey,
                                modificationDate: Date(timeIntervalSince1970: TimeInterval(rf.modifiedUnix))
                            ))
                        }
                        self.bridgeFolderIDByURL = idMap
                        self.activeFolders = items
                        self.browserDrawer.updateFolders(items, activeURL: self.activeFolderURL)
                        if autoOpenFirst, let firstFolder = items.first {
                            self.openFolderItem(firstFolder)
                        }
                    }
                } catch {
                    await MainActor.run {
                        guard self.activeSource?.id == targetSourceID else { return }
                        self.activeFolders = []
                        self.browserDrawer.updateFolders([], activeURL: nil)
                        let alert = NSAlert()
                        alert.alertStyle = .warning
                        alert.messageText = "无法连接局域网服务「\(cfg.name)」"
                        alert.informativeText = "\(cfg.baseURL)\n\(error.localizedDescription)\n\n请确认 Windows / Linux 主机已开机且 raw-hdr-bridge 正在运行。"
                        alert.beginSheetModal(for: self.window)
                    }
                }
            }
            return
        }

        activeBridgeClient = nil
        bridgeFolderIDByURL = [:]
        bridgePhotosByURL = [:]

        sdManager.scanFolders(in: source.browseRootURL, newestFirst: newestFirst) { [weak self] folders in
            Task { @MainActor in
                guard let self = self, self.activeSource?.id == targetSourceID else { return }
                self.activeFolders = folders
                self.browserDrawer.updateFolders(folders, activeURL: self.activeFolderURL)

                if autoOpenFirst, let firstFolder = folders.first {
                    self.openFolderItem(firstFolder)
                }
            }
        }
    }

    private func openFolderItem(_ folder: PhotoFolderItem) {
        activeFolderURL = folder.url
        browserDrawer.updateFolders(activeFolders, activeURL: folder.url)

        if let folderID = bridgeFolderIDByURL[folder.url], let client = activeBridgeClient {
            let serverID = client.config.id
            let targetFolderURL = folder.url
            Task {
                do {
                    let remotePhotos = try await client.fetchPhotos(folderID: folderID)
                    await MainActor.run {
                        guard self.activeFolderURL == targetFolderURL else { return }
                        var urls: [URL] = []
                        var map: [URL: BridgePhotoDTO] = [:]
                        for rp in remotePhotos {
                            let vURL = RemoteBridgeClient.virtualPhotoURL(serverID: serverID, photo: rp)
                            urls.append(vURL)
                            map[vURL] = rp
                        }
                        self.bridgePhotosByURL = map
                        self.photoURLs = urls
                        self.currentIndex = 0
                        self.lastNavDirection = 1
                        self.browserDrawer.updatePhotos(urls, activeIndex: 0, folderChanged: true)
                        if !urls.isEmpty {
                            self.openPhotoAtCurrentIndex(syncDrawerList: false)
                        }
                    }
                } catch {
                    await MainActor.run {
                        let alert = NSAlert()
                        alert.alertStyle = .warning
                        alert.messageText = "无法读取远程目录照片"
                        alert.informativeText = error.localizedDescription
                        alert.beginSheetModal(for: self.window)
                    }
                }
            }
            return
        }

        let scanned = RAWImageLoader.scanFolderForPhotos(folderURL: folder.url)
        guard !scanned.urls.isEmpty else { return }

        photoURLs = scanned.urls
        currentIndex = 0
        lastNavDirection = 1
        browserDrawer.updatePhotos(photoURLs, activeIndex: 0, folderChanged: true)
        openPhotoAtCurrentIndex(syncDrawerList: false)
    }

    private func registerCustomLocalRoot(_ folderURL: URL) -> MediaSource {
        // If user dropped/selected an SD card root (contains DCIM), route straight to its DCIM directory!
        let dcimURL = folderURL.appendingPathComponent("DCIM", isDirectory: true)
        var isDir: ObjCBool = false
        let browseRoot = (FileManager.default.fileExists(atPath: dcimURL.path, isDirectory: &isDir) && isDir.boolValue)
            ? dcimURL
            : folderURL

        // Check if this already matches a detected SD card
        if let existingSD = allSources.first(where: { $0.browseRootURL.standardizedFileURL == browseRoot.standardizedFileURL }) {
            return existingSD
        }

        let id = "local:\(browseRoot.standardizedFileURL.path)"
        if let existing = customLocalSources.first(where: { $0.id == id }) {
            return existing
        }

        let src = MediaSource(
            id: id,
            displayName: folderURL.lastPathComponent,
            browseRootURL: browseRoot,
            kind: .localFolder
        )
        customLocalSources.insert(src, at: 0)
        if customLocalSources.count > 8 {
            customLocalSources = Array(customLocalSources.prefix(8))
        }
        allSources = sdManager.detectMountedCameraVolumes() + customLocalSources
        return src
    }

    private nonisolated static func detectLockingProcesses(for volumeURL: URL) -> [(app: String, file: String)] {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/sbin/lsof")
        proc.arguments = ["-F", "cn", "-w", "--", volumeURL.path]
        let pipe = Pipe()
        proc.standardOutput = pipe
        proc.standardError = FileHandle.nullDevice

        do {
            try proc.run()
        } catch {
            return []
        }

        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        proc.waitUntilExit()
        guard let output = String(data: data, encoding: .utf8), !output.isEmpty else { return [] }

        var results: [(app: String, file: String)] = []
        var seen = Set<String>()
        var currentCmd = ""
        for rawLine in output.split(separator: "\n") {
            let line = String(rawLine)
            if line.hasPrefix("c") {
                currentCmd = String(line.dropFirst())
            } else if line.hasPrefix("n"), !currentCmd.isEmpty {
                let path = String(line.dropFirst())
                let fileName = URL(fileURLWithPath: path).lastPathComponent
                let displayApp: String
                switch currentCmd {
                case "Preview": displayApp = "预览 (Preview)"
                case "Finder": displayApp = "访达 (Finder)"
                case "mds", "mds_stores": displayApp = "Spotlight 索引 (\(currentCmd))"
                case "QuickLookUIService", "quicklookd": displayApp = "快速查看 (QuickLook)"
                default: displayApp = currentCmd
                }
                let key = "\(displayApp)|\(fileName)"
                if seen.insert(key).inserted {
                    results.append((displayApp, fileName))
                    if results.count >= 5 { break }
                }
            }
        }
        return results
    }

    private func ejectSDCard(volumeURL: URL, force: Bool = false) {
        // Free active cache & security-scoped access first so our own app never holds the volume busy
        loader.cancelPrefetch()
        loader.pruneCache(keeping: [])
        if let scoped = activeScopedFolderURL, scoped.path.hasPrefix(volumeURL.path) {
            scoped.stopAccessingSecurityScopedResource()
            activeScopedFolderURL = nil
        }

        let volName = volumeURL.lastPathComponent
        // Resolve the underlying BSD device node (e.g. /dev/disk4s1) before unmounting so `diskutil eject` still works after unmount!
        var deviceIdentifier = volumeURL.path
        var fsStat = statfs()
        if statfs(volumeURL.path, &fsStat) == 0 {
            let devName = withUnsafePointer(to: &fsStat.f_mntfromname) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MNAMELEN)) {
                    String(cString: $0)
                }
            }
            if !devName.isEmpty {
                deviceIdentifier = devName
            }
        }

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            if force {
                let unmountProc = Process()
                unmountProc.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
                unmountProc.arguments = ["unmountDisk", "force", deviceIdentifier]
                let errPipe = Pipe()
                unmountProc.standardOutput = FileHandle.nullDevice
                unmountProc.standardError = errPipe
                var forceError: String?
                do {
                    try unmountProc.run()
                    let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
                    unmountProc.waitUntilExit()
                    if unmountProc.terminationStatus != 0 {
                        forceError = String(data: errData, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    } else {
                        let ejectProc = Process()
                        ejectProc.executableURL = URL(fileURLWithPath: "/usr/sbin/diskutil")
                        ejectProc.arguments = ["eject", deviceIdentifier]
                        ejectProc.standardOutput = FileHandle.nullDevice
                        ejectProc.standardError = FileHandle.nullDevice
                        try? ejectProc.run()
                        ejectProc.waitUntilExit()
                    }
                } catch {
                    forceError = error.localizedDescription
                }

                Task { @MainActor in
                    guard let self = self else { return }
                    if let msg = forceError, !msg.isEmpty {
                        let alert = NSAlert()
                        alert.alertStyle = .warning
                        alert.messageText = "强制推出「\(volName)」失败"
                        alert.informativeText = msg
                        alert.beginSheetModal(for: self.window)
                    } else {
                        self.refreshMediaSources(autoSelectSDIfNoneActive: false)
                    }
                }
                return
            }

            do {
                try NSWorkspace.shared.unmountAndEjectDevice(at: volumeURL)
                Task { @MainActor in
                    self?.refreshMediaSources(autoSelectSDIfNoneActive: false)
                }
            } catch {
                let nsErr = error as NSError
                let isBusy = (nsErr.code == -47) || (nsErr.underlyingErrors.contains { ($0 as NSError).code == -47 })
                let blockers = Self.detectLockingProcesses(for: volumeURL)

                Task { @MainActor in
                    guard let self = self else { return }
                    let alert = NSAlert()
                    alert.alertStyle = .warning
                    if !blockers.isEmpty {
                        alert.messageText = "无法推出「\(volName)」：正被其他应用占用"
                        let lines = blockers.map { "• \($0.app) — \($0.file)" }.joined(separator: "\n")
                        alert.informativeText = "以下应用正在打开该 SD 卡上的文件：\n\(lines)\n\n请先关闭这些文件后点击「重试推出」，或直接强制推出。"
                    } else if isBusy {
                        alert.messageText = "无法推出「\(volName)」：文件正在被占用"
                        alert.informativeText = "有其他应用或系统进程（如预览、Spotlight 索引）正在访问这张 SD 卡。\n你可以稍候重试，或直接强制推出。"
                    } else {
                        alert.messageText = "无法推出「\(volName)」"
                        alert.informativeText = error.localizedDescription
                    }
                    alert.addButton(withTitle: "重试推出")
                    alert.addButton(withTitle: "强制推出")
                    alert.addButton(withTitle: "取消")

                    alert.beginSheetModal(for: self.window) { [weak self] response in
                        switch response {
                        case .alertFirstButtonReturn:
                            self?.ejectSDCard(volumeURL: volumeURL, force: false)
                        case .alertSecondButtonReturn:
                            self?.ejectSDCard(volumeURL: volumeURL, force: true)
                        default:
                            break
                        }
                    }
                }
            }
        }
    }

    @objc private func openFirstSDCardAction(_ sender: Any?) {
        let sdSources = sdManager.detectMountedCameraVolumes()
        let bridgeSources = bridgeMediaSources()
        let candidates = sdSources + bridgeSources
        guard let firstVol = candidates.first else {
            let alert = NSAlert()
            alert.alertStyle = .informational
            alert.messageText = "未检测到外接 SD 卡、移动硬盘或局域网极速桥"
            alert.informativeText = "请插入相机 SD 卡 / 移动硬盘，或通过菜单「文件 → 连接局域网 Rust 服务 (⌘⇧L)」添加 Windows / Linux 极速桥。"
            alert.beginSheetModal(for: window)
            return
        }
        // Immediate tactile animation: fade out welcome screen + glide Liquid Glass drawer in from left!
        dismissEmptyStateOverlayAnimated()
        allSources = sdSources + bridgeSources + customLocalSources
        selectMediaSource(firstVol, openFirstFolder: true)
        if !browserDrawer.isVisible {
            browserDrawer.show(attachedTo: window, animated: true)
            updateSidebarButtonTint()
        }
    }

    @objc private func connectBridgeServerAction(_ sender: Any?) {
        let existing = BridgeConfigStore.loadServers().first
        let alert = NSAlert()
        alert.alertStyle = .informational
        alert.messageText = "连接局域网 Rust 极速桥服务"
        alert.informativeText = "输入部署在 Windows 或 Linux 上的 raw-hdr-bridge 地址与 Bearer Token，彻底绕开 SMB 慢速瓶颈。"

        let container = NSView(frame: NSRect(x: 0, y: 0, width: 340, height: 96))

        let nameField = NSTextField(frame: NSRect(x: 78, y: 66, width: 256, height: 24))
        nameField.placeholderString = "例如：My-Photo-Server"
        nameField.stringValue = existing?.name ?? "My-Photo-Server"

        let urlField = NSTextField(frame: NSRect(x: 78, y: 34, width: 256, height: 24))
        urlField.placeholderString = "http://192.168.1.100:19470"
        urlField.stringValue = existing?.baseURL ?? "http://192.168.1.100:19470"

        let tokenField = NSTextField(frame: NSRect(x: 78, y: 2, width: 256, height: 24))
        tokenField.placeholderString = "bridge-config.json 中的 token"
        tokenField.stringValue = existing?.token ?? ""

        for (y, title) in [(69, "名称："), (37, "地址："), (5, "Token：")] {
            let lbl = NSTextField(labelWithString: title)
            lbl.frame = NSRect(x: 0, y: y, width: 72, height: 18)
            lbl.alignment = .right
            container.addSubview(lbl)
        }
        container.addSubview(nameField)
        container.addSubview(urlField)
        container.addSubview(tokenField)

        alert.accessoryView = container
        alert.addButton(withTitle: "测试并连接")
        alert.addButton(withTitle: "取消")

        alert.beginSheetModal(for: window) { [weak self] response in
            guard let self = self, response == .alertFirstButtonReturn else { return }
            let name = nameField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            var baseURL = urlField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            let token = tokenField.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
            if !baseURL.hasPrefix("http://") && !baseURL.hasPrefix("https://") {
                baseURL = "http://\(baseURL)"
            }
            guard !baseURL.isEmpty, !token.isEmpty else { return }

            let cfg = BridgeServerConfig(
                id: existing?.id ?? "lan-primary",
                name: name.isEmpty ? "LAN Bridge" : name,
                baseURL: baseURL,
                token: token
            )
            let testClient = RemoteBridgeClient(config: cfg, rawCache: self.sharedRemoteCache)
            Task {
                do {
                    let info = try await testClient.fetchInfo()
                    await MainActor.run {
                        var saved = BridgeConfigStore.loadServers().filter { $0.id != cfg.id }
                        var updatedCfg = cfg
                        if name.isEmpty { updatedCfg.name = info.hostName }
                        saved.insert(updatedCfg, at: 0)
                        BridgeConfigStore.saveServers(saved)

                        self.dismissEmptyStateOverlayAnimated()
                        self.refreshMediaSources(autoSelectSDIfNoneActive: false)
                        if let bridgeSrc = self.allSources.first(where: { $0.id == "bridge:\(updatedCfg.id)" }) {
                            self.selectMediaSource(bridgeSrc, openFirstFolder: true)
                            if !self.browserDrawer.isVisible {
                                self.browserDrawer.show(attachedTo: self.window, animated: true)
                                self.updateSidebarButtonTint()
                            }
                        }
                    }
                } catch {
                    await MainActor.run {
                        let errAlert = NSAlert()
                        errAlert.alertStyle = .warning
                        errAlert.messageText = "连接测试失败"
                        errAlert.informativeText = error.localizedDescription
                        errAlert.beginSheetModal(for: self.window)
                    }
                }
            }
        }
    }

    @objc private func returnToHomeAction(_ sender: Any?) {
        activeSource = nil
        clearLoadedSessionToWelcome(hideDrawer: true)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(canvasView)
    }

    @objc private func toggleBrowserDrawer(_ sender: Any?) {
        if browserDrawer.isVisible {
            browserDrawer.hide(animated: true)
        } else {
            if activeSource == nil {
                refreshMediaSources(autoSelectSDIfNoneActive: true)
            }
            browserDrawer.show(attachedTo: window, animated: true)
        }
        updateSidebarButtonTint()
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(canvasView)
    }

    // MARK: - Folder & File Loading
    @objc private func openDocument(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.title = "打开照片或 RAW 文件夹"
        panel.canChooseFiles = true
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = true
        panel.allowedContentTypes = [.image, .rawImage]

        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, !panel.urls.isEmpty else { return }
            self?.handleIncomingURLs(panel.urls)
        }
    }

    @objc private func openFolderAction(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.title = "选择 SD 卡或包含 RAW 照片的文件夹"
        panel.prompt = "加载文件夹"
        panel.canChooseFiles = false
        panel.canChooseDirectories = true
        panel.allowsMultipleSelection = false

        panel.beginSheetModal(for: window) { [weak self] response in
            guard response == .OK, let folderURL = panel.url else { return }
            self?.handleIncomingURLs([folderURL])
        }
    }

    private func handleIncomingURLs(_ urls: [URL]) {
        guard let first = urls.first else { return }

        var isDir: ObjCBool = false
        if urls.count == 1 && FileManager.default.fileExists(atPath: first.path, isDirectory: &isDir) && isDir.boolValue {
            activeScopedFolderURL?.stopAccessingSecurityScopedResource()
            activeScopedFolderURL = first.startAccessingSecurityScopedResource() ? first : nil

            // Check if this folder directly contains RAW photos OR is a parent/SD root containing photo subfolders
            let directScan = RAWImageLoader.scanFolderForPhotos(folderURL: first)
            let source = registerCustomLocalRoot(first)

            if !directScan.urls.isEmpty {
                // Directly contains RAWs -> open immediately, and also populate parent/self in browser drawer!
                let parentURL = first.deletingLastPathComponent()
                let parentSource = registerCustomLocalRoot(parentURL)
                activeSource = parentSource
                activeFolderURL = first
                browserDrawer.updateSources(allSources, activeID: parentSource.id)
                scanAndDisplayFolders(for: parentSource, newestFirst: browserDrawer.sortNewestFirst, autoOpenFirst: false)

                photoURLs = directScan.urls
                currentIndex = 0
                lastNavDirection = 1
                browserDrawer.updatePhotos(photoURLs, activeIndex: 0, folderChanged: true)
                openPhotoAtCurrentIndex(syncDrawerList: false)
            } else {
                // Parent folder, external HDD, or SD card root -> recursively discover RAW leaf folders & open drawer!
                dismissEmptyStateOverlayAnimated()
                selectMediaSource(source, openFirstFolder: true)
                if !browserDrawer.isVisible {
                    browserDrawer.show(attachedTo: window, animated: true)
                    updateSidebarButtonTint()
                }
            }
        } else {
            let fileURLs = urls.filter { u in
                var d: ObjCBool = false
                return FileManager.default.fileExists(atPath: u.path, isDirectory: &d) && !d.boolValue
            }.sorted {
                $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending
            }
            guard !fileURLs.isEmpty else { return }
            photoURLs = fileURLs
            currentIndex = 0
            lastNavDirection = 1
            browserDrawer.updatePhotos(photoURLs, activeIndex: 0, folderChanged: true)
            openPhotoAtCurrentIndex(syncDrawerList: false)
        }
    }

    private func navigate(by delta: Int) {
        guard photoURLs.count > 1 else { return }
        let nextIdx = currentIndex + delta
        guard nextIdx >= 0 && nextIdx < photoURLs.count else { return }
        lastNavDirection = delta >= 0 ? 1 : -1
        currentIndex = nextIdx
        openPhotoAtCurrentIndex(syncDrawerList: true)
    }

    private func navigateFolder(by delta: Int) {
        guard activeFolders.count > 1 else { return }
        let curIdx = activeFolders.firstIndex(where: { $0.url == activeFolderURL }) ?? 0
        let nextIdx = curIdx + delta
        guard nextIdx >= 0 && nextIdx < activeFolders.count else { return }
        openFolderItem(activeFolders[nextIdx])
    }

    private func neighborPrefetchURL() -> URL? {
        guard photoURLs.count > 1 else { return nil }
        let preferred = currentIndex + lastNavDirection
        if preferred >= 0 && preferred < photoURLs.count {
            return photoURLs[preferred]
        }
        let fallback = currentIndex - lastNavDirection
        if fallback >= 0 && fallback < photoURLs.count {
            return photoURLs[fallback]
        }
        return nil
    }

    private func openPhotoAtCurrentIndex(syncDrawerList: Bool) {
        guard let url = currentPhotoURL else { return }
        currentPeakHDRForEXIF = nil
        if exifInspector.isVisible {
            refreshEXIFInspectorForCurrentPhoto()
        }

        // Remote Rust LAN Bridge path:
        // 1) Local 2 GB NVMe LRU cache HIT -> instant 0ms Apple CIRAWFilter 1600-nit HDR!
        // 2) Cache MISS -> instant ~0.12s embedded JPEG preview + 0.28s pause-to-HDR RAW stream!
        if url.scheme == "rawhdr-bridge" {
            remoteHDRUpgradeWorkItem?.cancel()
            remoteHDRUpgradeWorkItem = nil
            activeBridgeClient?.cancelActivePhotoTransfers()

            guard let dto = bridgePhotosByURL[url], let client = activeBridgeClient else { return }
            if syncDrawerList {
                browserDrawer.updateActivePhotoIndex(currentIndex)
            }
            window.title = photoURLs.count > 1
                ? "\(dto.name) (\(currentIndex + 1)/\(photoURLs.count))"
                : dto.name
            window.makeFirstResponder(canvasView)

            if let cachedLocal = client.rawCache.existingCachedFile(serverID: client.config.id, photo: dto) {
                loader.loadCachedRemotePhoto(
                    localFileURL: cachedLocal,
                    virtualURL: url,
                    onPreview: { [weak self] previewPhoto in
                        Task { @MainActor in
                            guard self?.currentPhotoURL == url else { return }
                            self?.canvasView.displayLoadedPhoto(previewPhoto, preserveCameraIfSameURL: false)
                        }
                    },
                    onFullPixel: { [weak self] res in
                        Task { @MainActor in
                            guard let self = self, self.currentPhotoURL == url else { return }
                            if case .success(let full) = res {
                                self.canvasView.displayLoadedPhoto(full, preserveCameraIfSameURL: true)
                            }
                        }
                    }
                )
                return
            }

            // Stage 1: Instant ~450 KB embedded camera preview (~0.12s over dorm Wi-Fi!)
            let rawLoader = self.loader!
            client.fetchPreview(photoID: dto.id) { [weak self] res in
                if case .success(let payload) = res {
                    let previewPhoto = rawLoader.buildRemotePreviewPhoto(
                        cgImage: payload.cgImage,
                        orientation: payload.orientation,
                        originalWidth: payload.originalWidth,
                        originalHeight: payload.originalHeight,
                        virtualURL: url,
                        isRAW: dto.isRaw
                    )
                    Task { @MainActor in
                        guard let self = self, self.currentPhotoURL == url, let previewPhoto = previewPhoto else { return }
                        self.canvasView.displayLoadedPhoto(previewPhoto, preserveCameraIfSameURL: false)
                    }
                }
            }

            // Stage 2: 0.28s pause-to-HDR debounce so rapid flipping NEVER clogs dorm Wi-Fi!
            let work = DispatchWorkItem { [weak self] in
                guard let self = self, self.currentPhotoURL == url else { return }
                client.downloadRawToCache(photo: dto) { [weak self] res in
                    if case .success(let localCachedURL) = res {
                        Task { @MainActor in
                            guard let self = self, self.currentPhotoURL == url else { return }
                            self.loader.loadCachedRemotePhoto(
                                localFileURL: localCachedURL,
                                virtualURL: url,
                                onPreview: { _ in },
                                onFullPixel: { decodeRes in
                                    Task { @MainActor in
                                        guard self.currentPhotoURL == url else { return }
                                        if case .success(let hdrPhoto) = decodeRes {
                                            self.canvasView.displayLoadedPhoto(hdrPhoto, preserveCameraIfSameURL: true)
                                            if self.exifInspector.isVisible {
                                                self.refreshEXIFInspectorForCurrentPhoto(peakHDR: hdrPhoto.peakLinearLuminance)
                                            }
                                        }
                                    }
                                }
                            )
                        }
                    }
                }
            }
            remoteHDRUpgradeWorkItem = work
            DispatchQueue.main.asyncAfter(deadline: .now() + 0.28, execute: work)
            return
        }

        guard FileManager.default.fileExists(atPath: url.path) else {
            refreshMediaSources(autoSelectSDIfNoneActive: false)
            return
        }
        let neighbor = neighborPrefetchURL()

        if syncDrawerList {
            browserDrawer.updateActivePhotoIndex(currentIndex)
        }

        window.title = photoURLs.count > 1
            ? "\(url.lastPathComponent) (\(currentIndex + 1)/\(photoURLs.count))"
            : url.lastPathComponent
        window.makeFirstResponder(canvasView)

        loader.loadPhoto(
            url: url,
            neighborToKeep: neighbor,
            onPreview: { [weak self] previewPhoto in
                Task { @MainActor in
                    guard self?.currentPhotoURL == url else { return }
                    self?.canvasView.displayLoadedPhoto(previewPhoto, preserveCameraIfSameURL: false)
                }
            },
            onFullPixel: { [weak self] result in
                Task { @MainActor in
                    guard let self = self, self.currentPhotoURL == url else { return }
                    switch result {
                    case .success(let fullPhoto):
                        self.canvasView.displayLoadedPhoto(fullPhoto, preserveCameraIfSameURL: true)
                        if self.exifInspector.isVisible {
                            self.refreshEXIFInspectorForCurrentPhoto(peakHDR: fullPhoto.peakLinearLuminance)
                        }
                        if let nextURL = self.neighborPrefetchURL() {
                            self.loader.prefetchFullPixel(url: nextURL, keepingWith: url)
                        }
                    case .failure(let error):
                        let alert = NSAlert()
                        alert.alertStyle = .warning
                        alert.messageText = "无法加载该照片"
                        alert.informativeText = error.localizedDescription
                        alert.beginSheetModal(for: self.window)
                    }
                }
            }
        )
    }

    // MARK: - Photoshop Camera Raw Quick Jump
    private func findPhotoshopAppURL() -> URL? {
        if let appURL = NSWorkspace.shared.urlForApplication(withBundleIdentifier: "com.adobe.Photoshop") {
            return appURL
        }
        let fm = FileManager.default
        if let topEntries = try? fm.contentsOfDirectory(atPath: "/Applications") {
            let psDirs = topEntries
                .filter { $0.localizedCaseInsensitiveContains("Adobe Photoshop") }
                .sorted(by: >)
            for dir in psDirs {
                let fullDir = "/Applications/\(dir)"
                if dir.hasSuffix(".app") {
                    return URL(fileURLWithPath: fullDir)
                }
                if let sub = try? fm.contentsOfDirectory(atPath: fullDir),
                   let appName = sub.first(where: { $0.hasSuffix(".app") && $0.localizedCaseInsensitiveContains("Photoshop") }) {
                    return URL(fileURLWithPath: "\(fullDir)/\(appName)")
                }
            }
        }
        return nil
    }

    @objc private func openCurrentInCameraRaw(_ sender: Any?) {
        guard let url = currentPhotoURL else { return }
        guard let psAppURL = findPhotoshopAppURL() else {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = "未找到 Adobe Photoshop"
            alert.informativeText = "请确认已将 Adobe Photoshop 安装在「应用程序」目录中。"
            alert.beginSheetModal(for: window)
            return
        }

        let launchPhotoshop: @MainActor (URL) -> Void = { [weak self] localURL in
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            NSWorkspace.shared.open([localURL], withApplicationAt: psAppURL, configuration: config) { [weak self] _, error in
                if let error = error {
                    Task { @MainActor in
                        guard let self = self else { return }
                        let alert = NSAlert()
                        alert.alertStyle = .warning
                        alert.messageText = "无法通过 Photoshop 打开该文件"
                        alert.informativeText = error.localizedDescription
                        alert.beginSheetModal(for: self.window)
                    }
                }
            }
        }

        if url.scheme == "rawhdr-bridge" {
            guard let dto = bridgePhotosByURL[url], let client = activeBridgeClient else { return }
            if let cached = client.rawCache.existingCachedFile(serverID: client.config.id, photo: dto) {
                launchPhotoshop(cached)
            } else {
                client.downloadRawToCache(photo: dto) { res in
                    Task { @MainActor in
                        switch res {
                        case .success(let localCached):
                            launchPhotoshop(localCached)
                        case .failure(let error):
                            let alert = NSAlert()
                            alert.alertStyle = .warning
                            alert.messageText = "下载远程 RAW 失败"
                            alert.informativeText = error.localizedDescription
                            alert.beginSheetModal(for: self.window)
                        }
                    }
                }
            }
            return
        }

        launchPhotoshop(url)
    }

    // MARK: - Controls & Menu Actions
    @objc private func prevPhotoClicked(_ sender: Any?) {
        navigate(by: -1)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(canvasView)
    }

    @objc private func nextPhotoClicked(_ sender: Any?) {
        navigate(by: 1)
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(canvasView)
    }

    @objc private func toggleHDRClicked(_ sender: Any?) {
        canvasView.toggleHDRMode()
        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(canvasView)
    }

    @objc private func fitToWindowAction(_ sender: Any?) {
        canvasView.zoomToFitAnimated()
    }

    @objc private func actualPixelsAction(_ sender: Any?) {
        canvasView.zoomToNative1xAnimated()
    }

    @objc private func zoomInAction(_ sender: Any?) {
        canvasView.zoomByStepAtCursor(factor: 1.25)
    }

    @objc private func zoomOutAction(_ sender: Any?) {
        canvasView.zoomByStepAtCursor(factor: 1.0 / 1.25)
    }

    @objc private func prevFolderMenuAction(_ sender: Any?) {
        navigateFolder(by: -1)
    }

    @objc private func nextFolderMenuAction(_ sender: Any?) {
        navigateFolder(by: 1)
    }

    // MARK: - Minimal Menu Bar
    private func setupMenuBar() {
        let mainMenu = NSMenu()

        let appMenuItem = NSMenuItem()
        mainMenu.addItem(appMenuItem)
        let appMenu = NSMenu()
        appMenu.addItem(withTitle: "关于 RAW HDR Viewer", action: #selector(NSApplication.orderFrontStandardAboutPanel(_:)), keyEquivalent: "")
        appMenu.addItem(.separator())
        appMenu.addItem(withTitle: "退出 RAW HDR Viewer", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        appMenuItem.submenu = appMenu

        let fileMenuItem = NSMenuItem()
        mainMenu.addItem(fileMenuItem)
        let fileMenu = NSMenu(title: "文件")
        fileMenu.addItem(withTitle: "返回首页", action: #selector(returnToHomeAction(_:)), keyEquivalent: "H")
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: "读取已挂载的 SD 卡或移动硬盘", action: #selector(openFirstSDCardAction(_:)), keyEquivalent: "d")
        let bridgeItem = NSMenuItem(title: "连接局域网 Rust 极速桥…", action: #selector(connectBridgeServerAction(_:)), keyEquivalent: "L")
        bridgeItem.keyEquivalentModifierMask = [.command, .shift]
        fileMenu.addItem(bridgeItem)
        fileMenu.addItem(withTitle: "打开照片或文件夹…", action: #selector(openDocument(_:)), keyEquivalent: "o")
        let openFolderItem = NSMenuItem(title: "打开 RAW 文件夹…", action: #selector(openFolderAction(_:)), keyEquivalent: "O")
        openFolderItem.keyEquivalentModifierMask = [.command, .shift]
        fileMenu.addItem(openFolderItem)
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: "在 Photoshop (Camera Raw) 中打开", action: #selector(openCurrentInCameraRaw(_:)), keyEquivalent: "e")
        fileMenu.addItem(.separator())
        fileMenu.addItem(withTitle: "关闭窗口", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        fileMenuItem.submenu = fileMenu

        let viewMenuItem = NSMenuItem()
        mainMenu.addItem(viewMenuItem)
        let viewMenu = NSMenu(title: "显示")
        viewMenu.addItem(withTitle: "显示 / 隐藏 SD 卡与目录面板", action: #selector(toggleBrowserDrawer(_:)), keyEquivalent: "b")
        viewMenu.addItem(withTitle: "显示 / 隐藏 EXIF 拍摄信息", action: #selector(toggleEXIFInspector(_:)), keyEquivalent: "i")
        viewMenu.addItem(withTitle: "上一个拍摄目录", action: #selector(prevFolderMenuAction(_:)), keyEquivalent: "[")
        viewMenu.addItem(withTitle: "下一个拍摄目录", action: #selector(nextFolderMenuAction(_:)), keyEquivalent: "]")
        viewMenu.addItem(.separator())
        viewMenu.addItem(withTitle: "适应窗口大小", action: #selector(fitToWindowAction(_:)), keyEquivalent: "0")
        viewMenu.addItem(withTitle: "100% 原始像素 (1:1)", action: #selector(actualPixelsAction(_:)), keyEquivalent: "1")
        viewMenu.addItem(withTitle: "放大", action: #selector(zoomInAction(_:)), keyEquivalent: "=")
        viewMenu.addItem(withTitle: "缩小", action: #selector(zoomOutAction(_:)), keyEquivalent: "-")
        viewMenu.addItem(.separator())
        let hdrItem = NSMenuItem(title: "切换 HDR / SDR 高光对比", action: #selector(toggleHDRClicked(_:)), keyEquivalent: "h")
        hdrItem.keyEquivalentModifierMask = []
        viewMenu.addItem(hdrItem)
        viewMenuItem.submenu = viewMenu

        NSApp.mainMenu = mainMenu
    }
}
