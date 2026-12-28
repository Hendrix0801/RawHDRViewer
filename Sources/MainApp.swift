import AppKit
import Metal
import UniformTypeIdentifiers

// MARK: - Crisp Interactive Button inside Individual Liquid Glass Capsule (like iOS 27 Photos top-right buttons)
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
            if !text.isEmpty {
                attr.append(NSAttributedString(string: " "))
            }
        }
        if !text.isEmpty {
            attr.append(NSAttributedString(string: text, attributes: [
                .font: font,
                .foregroundColor: color
            ]))
        }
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
            // Native macOS/Windows titlebar double-click: zoom window to fill screen / restore!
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

    // Playlist / Folder State
    private var photoURLs: [URL] = []
    private var currentIndex: Int = 0
    private var lastNavDirection: Int = 1
    private var activeScopedFolderURL: URL?

    // Empty-state view (removed completely once a photo loads so CAMetalLayer has zero subviews)
    private var emptyOverlayView: NSView?

    // Completely transparent detached top HUD child NSWindow:
    // Floats pure crisp fixed-column text + individual Liquid Glass (NSGlassEffectView) action capsules
    // right over the seamless borderless progressive frosted glass rendered in canvasView's Metal shader!
    private var hudWindow: NSPanel!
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

    private var currentPhotoURL: URL? {
        guard currentIndex >= 0 && currentIndex < photoURLs.count else { return nil }
        return photoURLs[currentIndex]
    }

    // 记录上一帧 HUD，避免缩放过程中反复改文字、重建按钮图标。
    private var lastHUDFileName: String = ""
    private var lastHUDResolution: String = ""
    private var lastHUDPeak: String = ""
    private var lastHUDScreenEDR: String = ""
    private var lastHUDZoom: String = ""
    private var lastHUDHDREnabled: Bool?
    private var lastHUDIndexText: String = ""
    private var lastHUDHasMultiple: Bool?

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
        setupMenuBar()
        setupWindow(device: device, queue: queue)
        setupBorderlessTopOverlay()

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
        let winW = min(max(1140.0, screenRect.width * 0.78), 1680.0)
        let winH = min(max(740.0, screenRect.height * 0.82), 1120.0)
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
        window.minSize = NSSize(width: 760, height: 460)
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
        canvasView.onOpenInCameraRaw = { [weak self] in
            self?.openCurrentInCameraRaw(nil)
        }
        canvasView.onNeedsFullPixel = { [weak self] in
            self?.loadFullPixelForCurrentPhoto()
        }
        canvasView.onReleaseFullPixel = { [weak self] in
            guard let self = self, let url = self.currentPhotoURL else { return }
            self.loader.releaseFullPixel(for: url)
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
                selector: #selector(repositionHUDWindow),
                name: name,
                object: window
            )
        }

        window.makeKeyAndOrderFront(nil)
        window.makeFirstResponder(canvasView)
    }

    private func setupEmptyStateOverlay(in parent: NSView) {
        let container = NSView()
        container.translatesAutoresizingMaskIntoConstraints = false
        parent.addSubview(container)

        let title = NSTextField(labelWithString: "拖入 RAW 文件夹或索尼 .ARW 照片")
        title.font = NSFont.systemFont(ofSize: 20, weight: .semibold)
        title.textColor = NSColor(white: 0.92, alpha: 1.0)
        title.alignment = .center

        let subtitle = NSTextField(
            labelWithString: "100% 全像素加载  ·  XDR 真 1600nits 硬件背光激发\n触控板双指捏合  ·  ⌘+滚轮定点缩放  ·  ←/→ 翻页  ·  E 跳转 Camera Raw"
        )
        subtitle.font = NSFont.systemFont(ofSize: 13, weight: .regular)
        subtitle.textColor = NSColor(white: 0.58, alpha: 1.0)
        subtitle.alignment = .center
        subtitle.maximumNumberOfLines = 2

        let openFolderBtn = NSButton(title: "打开 RAW 文件夹… (⌘⇧O)", target: self, action: #selector(openFolderAction(_:)))
        openFolderBtn.bezelStyle = .rounded
        openFolderBtn.controlSize = .large

        let openFileBtn = NSButton(title: "打开照片… (⌘O)", target: self, action: #selector(openDocument(_:)))
        openFileBtn.bezelStyle = .rounded
        openFileBtn.controlSize = .large

        let btnRow = NSStackView(views: [openFolderBtn, openFileBtn])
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
    }

    // MARK: - Borderless Floating Typography + Individual Liquid Glass Controls (iOS 27 Photos Style)
    private func makeFloatingTextLabel(width: CGFloat, alignment: NSTextAlignment = .center, size: CGFloat = 12, weight: NSFont.Weight = .medium, alpha: CGFloat = 0.94) -> NSTextField {
        let tf = NSTextField(labelWithString: "")
        tf.font = NSFont.monospacedDigitSystemFont(ofSize: size, weight: weight)
        tf.textColor = NSColor(white: 1.0, alpha: alpha)
        tf.alignment = alignment
        tf.lineBreakMode = .byTruncatingMiddle
        tf.translatesAutoresizingMaskIntoConstraints = false
        // Soft optical drop shadow keeps floating borderless text crisp over bright sunlit areas without dark boxes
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

    private func setupBorderlessTopOverlay() {
        let overlayHeight: CGFloat = 44.0
        let panel = NSPanel(
            contentRect: NSRect(x: 0, y: 0, width: 960, height: overlayHeight),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.appearance = NSAppearance(named: .darkAqua)
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = false // ZERO rectangular window shadow!
        panel.level = .normal
        panel.hidesOnDeactivate = true
        panel.collectionBehavior = [.fullScreenAuxiliary]

        let root = TransparentTopDragView(frame: NSRect(x: 0, y: 0, width: 960, height: overlayHeight))
        root.mainWindow = window

        // 1) Left section: Borderless crisp filename + folder index directly over the seamless progressive top blur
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

        indexLabel = makeFloatingTextLabel(width: 58, alignment: .center, size: 12, weight: .semibold, alpha: 0.88)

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

        fileNameLabel = makeFloatingTextLabel(width: 136, alignment: .left, size: 13, weight: .semibold, alpha: 1.0)

        let leftStack = NSStackView(views: [navStack, fileNameLabel])
        leftStack.orientation = .horizontal
        leftStack.alignment = .centerY
        leftStack.spacing = 8
        leftStack.translatesAutoresizingMaskIntoConstraints = false

        // 2) Center section: Strictly Fixed-Width Floating Columns (ZERO horizontal jitter!)
        resolutionLabel = makeFloatingTextLabel(width: 82, alignment: .center, size: 12, weight: .medium, alpha: 0.90)
        peakHDRLabel    = makeFloatingTextLabel(width: 74, alignment: .center, size: 12, weight: .medium, alpha: 0.90)
        screenEDRLabel  = makeFloatingTextLabel(width: 74, alignment: .center, size: 12, weight: .medium, alpha: 0.90)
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

        // 3) Right section: Individual Native Liquid Glass Capsules (matching iOS 27 Photos top-right ≡ & 選擇!)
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

        cameraRawButton = FloatingGlassActionButton()
        cameraRawButton.target = self
        cameraRawButton.action = #selector(openCurrentInCameraRaw(_:))
        cameraRawButton.toolTip = "在 Photoshop Camera Raw 中直接打开编辑 (E / ⌘E)"
        cameraRawButton.setContent(
            text: "Camera Raw",
            symbolName: "slider.horizontal.3",
            color: NSColor(calibratedRed: 0.56, green: 0.86, blue: 1.0, alpha: 1.0)
        )
        let cameraRawGlass = wrapInLiquidGlassCapsule(
            cameraRawButton,
            width: 108,
            height: 28,
            tint: NSColor(calibratedRed: 0.12, green: 0.52, blue: 0.96, alpha: 0.16)
        )

        let rightStack = NSStackView(views: [hdrGlassWrapper, cameraRawGlass])
        rightStack.orientation = .horizontal
        rightStack.alignment = .centerY
        rightStack.spacing = 8
        rightStack.translatesAutoresizingMaskIntoConstraints = false

        // Batch the right-side Liquid Glass capsules inside NSGlassEffectContainerView on macOS 26+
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

        root.addSubview(leftStack)
        root.addSubview(centerStack)
        root.addSubview(rightContainer)

        let centerXConstraint = centerStack.centerXAnchor.constraint(equalTo: root.centerXAnchor)
        centerXConstraint.priority = .defaultHigh

        NSLayoutConstraint.activate([
            leftStack.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 6),
            leftStack.centerYAnchor.constraint(equalTo: root.centerYAnchor),

            centerXConstraint,
            centerStack.centerYAnchor.constraint(equalTo: root.centerYAnchor),
            centerStack.leadingAnchor.constraint(greaterThanOrEqualTo: leftStack.trailingAnchor, constant: 10),
            centerStack.trailingAnchor.constraint(lessThanOrEqualTo: rightContainer.leadingAnchor, constant: -10),

            rightContainer.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -14),
            rightContainer.centerYAnchor.constraint(equalTo: root.centerYAnchor)
        ])

        panel.contentView = root
        self.hudWindow = panel
    }

    @objc private func repositionHUDWindow() {
        guard let hudWindow = hudWindow, hudWindow.parent != nil else { return }
        let isFullScreen = window.styleMask.contains(.fullScreen)
        let leftSafeInset: CGFloat = isFullScreen ? 16.0 : 80.0 // Clear macOS top-left traffic lights cleanly
        let overlayHeight: CGFloat = 44.0

        let winFrame = window.frame
        let overlayWidth = max(660.0, winFrame.width - leftSafeInset)
        let targetFrame = NSRect(
            x: round(winFrame.minX + leftSafeInset),
            y: round(winFrame.maxY - overlayHeight - 1.0),
            width: round(overlayWidth),
            height: overlayHeight
        )
        if hudWindow.frame != targetFrame {
            hudWindow.setFrame(targetFrame, display: true)
        }
    }

    private func updateHUD(_ state: CanvasHUDState) {
        if state.hasPhoto {
            if let empty = emptyOverlayView {
                empty.removeFromSuperview()
                emptyOverlayView = nil
            }
            if hudWindow.parent == nil {
                window.addChildWindow(hudWindow, ordered: .above)
                repositionHUDWindow()
            }
        } else {
            return
        }

        let hasMultiple = photoURLs.count > 1
        if lastHUDHasMultiple != hasMultiple {
            navGroupView.isHidden = !hasMultiple
            lastHUDHasMultiple = hasMultiple
        }
        if hasMultiple {
            let indexText = "\(currentIndex + 1)/\(photoURLs.count)"
            if lastHUDIndexText != indexText {
                indexLabel.stringValue = indexText
                prevButton.isEnabled = currentIndex > 0
                nextButton.isEnabled = currentIndex < photoURLs.count - 1
                lastHUDIndexText = indexText
            }
        }

        if lastHUDFileName != state.fileName {
            fileNameLabel.stringValue = state.fileName
            lastHUDFileName = state.fileName
        }

        let resolutionText = "\(state.pixelWidth)×\(state.pixelHeight)"
        if lastHUDResolution != resolutionText {
            resolutionLabel.stringValue = resolutionText
            lastHUDResolution = resolutionText
        }

        let edr = max(1.0, state.screenEDR)
        let peakText: String
        if state.isPreviewDecoding {
            peakText = "解码中…"
        } else {
            let peak = max(1.0, state.peakHDR)
            peakText = String(format: "高光 %.1f×", peak)
        }
        if lastHUDPeak != peakText {
            peakHDRLabel.stringValue = peakText
            lastHUDPeak = peakText
        }

        let screenEDRText = String(format: "激发 %.1f×", edr)
        if lastHUDScreenEDR != screenEDRText {
            screenEDRLabel.stringValue = screenEDRText
            lastHUDScreenEDR = screenEDRText
        }

        let nativePct = Int(round(state.zoomRelativeToNativePixel * 100.0))
        let zoomText: String
        if abs(state.zoomRelativeToFit - 1.0) < 0.008 {
            zoomText = "适应 \(nativePct)%"
        } else if abs(state.zoomRelativeToNativePixel - 1.0) < 0.015 {
            zoomText = "100% 1:1"
        } else {
            zoomText = "\(nativePct)%"
        }
        if lastHUDZoom != zoomText {
            zoomLabel.stringValue = zoomText
            lastHUDZoom = zoomText
        }

        // 只有 HDR/SDR 真正切换时才重建 SF Symbol，缩放时不要走这条重路径。
        if lastHUDHDREnabled != state.hdrEnabled {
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
            lastHUDHDREnabled = state.hdrEnabled
        }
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
        panel.title = "选择包含 RAW 照片的文件夹"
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

            let scanned = RAWImageLoader.scanFolderForPhotos(folderURL: first)
            guard !scanned.urls.isEmpty else {
                let alert = NSAlert()
                alert.alertStyle = .informational
                alert.messageText = "该文件夹中未找到 RAW 照片"
                alert.informativeText = "目录：\(first.lastPathComponent)"
                alert.beginSheetModal(for: window)
                return
            }

            photoURLs = scanned.urls
            currentIndex = 0
            lastNavDirection = 1
            openPhotoAtCurrentIndex()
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
            openPhotoAtCurrentIndex()
        }
    }

    private func navigate(by delta: Int) {
        guard photoURLs.count > 1 else { return }
        let nextIdx = currentIndex + delta
        guard nextIdx >= 0 && nextIdx < photoURLs.count else { return }
        lastNavDirection = delta >= 0 ? 1 : -1
        currentIndex = nextIdx
        openPhotoAtCurrentIndex()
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

    private func openPhotoAtCurrentIndex() {
        guard let url = currentPhotoURL else { return }
        let neighbor = neighborPrefetchURL()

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

    private func loadFullPixelForCurrentPhoto() {
        guard let url = currentPhotoURL else { return }
        loader.requestFullPixel(url: url) { [weak self] result in
            Task { @MainActor in
                guard let self = self, self.currentPhotoURL == url else { return }
                switch result {
                case .success(let fullPhoto):
                    self.canvasView.displayLoadedPhoto(fullPhoto, preserveCameraIfSameURL: true)
                case .failure:
                    // 全像素失败时继续显示当前分辨率，并允许下次放大再试。
                    self.canvasView.fullPixelRequestDidFail()
                }
            }
        }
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

        let config = NSWorkspace.OpenConfiguration()
        config.activates = true
        NSWorkspace.shared.open([url], withApplicationAt: psAppURL, configuration: config) { [weak self] _, error in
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
        viewMenu.addItem(withTitle: "适应窗口大小", action: #selector(fitToWindowAction(_:)), keyEquivalent: "0")
        viewMenu.addItem(withTitle: "100% 原始像素 (1:1)", action: #selector(actualPixelsAction(_:)), keyEquivalent: "1")
        viewMenu.addItem(.separator())
        let hdrItem = NSMenuItem(title: "切换 HDR / SDR 高光对比", action: #selector(toggleHDRClicked(_:)), keyEquivalent: "h")
        hdrItem.keyEquivalentModifierMask = []
        viewMenu.addItem(hdrItem)
        viewMenuItem.submenu = viewMenu

        NSApp.mainMenu = mainMenu
    }
}
