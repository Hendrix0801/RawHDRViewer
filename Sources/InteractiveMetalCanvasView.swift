import AppKit
import Darwin
import Metal
import QuartzCore
import simd

/// Lightweight live hardware luminance meter using macOS CoreDisplay + DisplayServices.
/// Reads exact panel peak SDR/HDR nits and current linear backlight brightness so the HUD can
/// display real physical nits (e.g. "激发 1600 nit" / "SDR 400 nit") instead of abstract EDR multipliers.
private final class DisplayLuminanceMeter {
    private typealias CreateInfoDictFn = @convention(c) (CGDirectDisplayID) -> Unmanaged<CFDictionary>?
    private typealias GetLinearBrightnessFn = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32

    private let createInfoDict: CreateInfoDictFn?
    private let getLinearBrightness: GetLinearBrightnessFn?

    private var cachedDisplayID: CGDirectDisplayID = 0
    private var cachedPeakSDR: Float = 500.0
    private var cachedPeakHDR: Float = 1600.0

    init() {
        var infoFn: CreateInfoDictFn?
        if let cd = dlopen("/System/Library/Frameworks/CoreDisplay.framework/CoreDisplay", RTLD_LAZY),
           let sym = dlsym(cd, "CoreDisplay_DisplayCreateInfoDictionary") {
            infoFn = unsafeBitCast(sym, to: CreateInfoDictFn.self)
        }
        self.createInfoDict = infoFn

        var brightFn: GetLinearBrightnessFn?
        if let ds = dlopen("/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices", RTLD_LAZY),
           let sym = dlsym(ds, "DisplayServicesGetLinearBrightness") {
            brightFn = unsafeBitCast(sym, to: GetLinearBrightnessFn.self)
        }
        self.getLinearBrightness = brightFn
    }

    func measure(screen: NSScreen?, liveEDR: Float, peakHDRLuminance: Float, hdrEnabled: Bool) -> (sdrWhiteNits: Float, activeOutputNits: Float) {
        let targetScreen = screen ?? NSScreen.main
        let displayID = (targetScreen?.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value ?? CGMainDisplayID()

        if displayID != cachedDisplayID {
            cachedDisplayID = displayID
            var peakSDR: Float = 500.0
            var peakHDR: Float = 1600.0
            if let fn = createInfoDict, let cfDict = fn(displayID)?.takeRetainedValue() as? [String: Any] {
                if let sdr = cfDict["NonReferencePeakSDRLuminance"] as? NSNumber, sdr.floatValue > 50 {
                    peakSDR = sdr.floatValue
                }
                if let hdr = cfDict["NonReferencePeakHDRLuminance"] as? NSNumber, hdr.floatValue > peakSDR {
                    peakHDR = hdr.floatValue
                } else {
                    peakHDR = peakSDR
                }
            }
            cachedPeakSDR = peakSDR
            cachedPeakHDR = peakHDR
        }

        var linearBright: Float = 0.667
        if let fn = getLinearBrightness {
            var lb: Float = 0
            if fn(displayID, &lb) == 0, lb > 0.01, lb <= 1.05 {
                linearBright = lb
            }
        }

        let sdrWhite = max(20.0, cachedPeakSDR * linearBright)
        let activeCeiling = min(cachedPeakHDR, sdrWhite * max(1.0, liveEDR))
        let activeOutput: Float = hdrEnabled
            ? min(activeCeiling, sdrWhite * max(1.0, peakHDRLuminance))
            : sdrWhite
        return (sdrWhite, activeOutput)
    }
}

struct CanvasHUDState: Equatable {
    var hasPhoto: Bool
    var fileName: String
    var pixelWidth: Int
    var pixelHeight: Int
    var isPreviewDecoding: Bool
    var isRAW: Bool
    var hdrEnabled: Bool
    var peakHDR: Float
    var screenEDR: Float
    var sdrWhiteNits: Float
    var activeOutputNits: Float
    var zoomRelativeToFit: Double
    var zoomRelativeToNativePixel: Double
}

final class InteractiveMetalCanvasView: NSView {
    // MARK: - Metal Core
    let device: MTLDevice
    let commandQueue: MTLCommandQueue
    private var pipelineState: MTLRenderPipelineState!
    private var trilinearAnisoSampler: MTLSamplerState!
    private var linearZeroMipSampler: MTLSamplerState!
    private var metalLayer: CAMetalLayer!
    private let drawableInflightSemaphore = DispatchSemaphore(value: 3)
    private let linearP3 = CGColorSpace(name: CGColorSpace.extendedLinearDisplayP3)!

    // MARK: - Photo State (Strictly 1 active texture in VRAM at a time)
    private var currentTexture: MTLTexture?
    private var displayTexture: MTLTexture?
    private var fullTexture: MTLTexture?
    private var currentTextureIsFullPixel: Bool = false
    private var fullPixelRequestInFlight: Bool = false
    private var imageWidth: Double = 1.0
    private var imageHeight: Double = 1.0
    private var currentFileName: String = ""
    private var isPreviewDecoding: Bool = false
    private var isRAWPhoto: Bool = false
    private var peakHDRLuminance: Float = 1.0
    private var activeContentHeadroom: Float = 4.93

    // MARK: - HDR / XDR Hardware Backlight Scheduling State
    private(set) var hdrEnabled: Bool = true
    private var hdrMixCurrent: Float = 1.0
    private var hdrMixTarget: Float = 1.0
    private var hdrRampHoldTimer: Double = 0.0 // Tracks ~2.5s XDR Mini-LED hardware backlight ramp for live HUD update
    private var imageOpacity: Float = 1.0
    private let luminanceMeter = DisplayLuminanceMeter()

    // MARK: - Camera Transform State (Double precision)
    private var zoom: Double = 1.0
    private var offset: SIMD2<Double> = .zero
    private let minZoom: Double = 1.0

    // MARK: - Gesture & 120Hz Physics State
    private var displayLink: CADisplayLink?
    private var lastFrameTimestamp: CFTimeInterval = 0
    // 手势回调只改相机，真正提交 GPU 放到 DisplayLink，避免主线程堵在 nextDrawable。
    private var needsRedraw: Bool = false
    private var needsHUDRefresh: Bool = false
    private var lastPublishedHUDState: CanvasHUDState?

    // 1) Trackpad Pinch-to-Zoom
    private var isPinching: Bool = false
    private var pinchRawZoom: Double = 1.0
    private var lastPinchFocalPoint: SIMD2<Double> = .zero

    // 2) Command + Scroll Wheel Smooth Zoom
    private var wheelZoomActive: Bool = false
    private var wheelTargetZoom: Double = 1.0
    private var wheelRawTargetZoom: Double = 1.0
    private var wheelAnchorPoint: SIMD2<Double> = .zero
    private var wheelBounceHoldTimer: Double = 0.0

    // 3) Critically-Damped 120Hz iOS Spring
    private var springActive: Bool = false
    private var springTargetZoom: Double = 1.0
    private var springTargetOffset: SIMD2<Double> = .zero
    private var springLogZoomVelocity: Double = 0.0
    private var springOffsetVelocity: SIMD2<Double> = .zero

    // 4) Mouse Drag & Inertia Panning
    private var isMouseDragging: Bool = false
    private var lastDragPoint: SIMD2<Double> = .zero
    private var dragVelocity: SIMD2<Double> = .zero
    private var lastDragTimestamp: TimeInterval = 0
    private var mouseCoastActive: Bool = false

    // 5) Trackpad Two-Finger Pan State
    private var isTrackpadPanning: Bool = false

    // Callbacks
    var onFilesDropped: (([URL]) -> Void)?
    var onHUDUpdate: ((CanvasHUDState) -> Void)?
    var onNavigateDelta: ((Int) -> Void)?
    var onNavigateFolderDelta: ((Int) -> Void)?
    var onToggleBrowser: (() -> Void)?
    var onToggleEXIF: (() -> Void)?
    var onOpenInCameraRaw: (() -> Void)?
    var onNeedsFullPixel: (() -> Void)?
    var onReleaseFullPixel: (() -> Void)?

    override var isFlipped: Bool { true }
    override var acceptsFirstResponder: Bool { true }

    // MARK: - Init
    init(device: MTLDevice, commandQueue: MTLCommandQueue) {
        self.device = device
        self.commandQueue = commandQueue
        super.init(frame: .zero)

        wantsLayer = true
        layerContentsRedrawPolicy = .duringViewResize
        registerForDraggedTypes([.fileURL])

        setupMetalPipeline()
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(screenParametersChanged),
            name: NSApplication.didChangeScreenParametersNotification,
            object: nil
        )
    }

    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    deinit {
        displayLink?.invalidate()
        NotificationCenter.default.removeObserver(self)
    }

    override func makeBackingLayer() -> CALayer {
        let layer = CAMetalLayer()
        layer.device = device
        layer.pixelFormat = .rgba16Float
        layer.colorspace = linearP3
        layer.edrMetadata = nil
        if #available(macOS 15.0, *) {
            // CRITICAL: Do NOT let CAHDRProcessor double-tonemap our already display-referred linear Display P3 float16 values!
            // With .never, linear 1.0 = SDR white and linear 4.0 = 4.0x physical XDR brightness (1600 nits) direct to IOMFBDisplay!
            layer.toneMapMode = .never
        }
        if #available(macOS 26.0, *) {
            layer.preferredDynamicRange = .standard
            layer.contentsHeadroom = 1.0
        }
        layer.wantsExtendedDynamicRangeContent = false
        layer.isOpaque = true
        layer.framebufferOnly = true
        layer.maximumDrawableCount = 3
        layer.presentsWithTransaction = false
        self.metalLayer = layer
        return layer
    }

    private func syncLayerHardwareEDRState(engageXDR: Bool) {
        guard let layer = metalLayer else { return }
        let headroom = engageXDR ? CGFloat(max(activeContentHeadroom, 4.93)) : 1.0
        let shouldEnableHDR = engageXDR

        if #available(macOS 15.0, *) {
            if layer.toneMapMode != .never {
                layer.toneMapMode = .never
            }
        }
        if #available(macOS 26.0, *) {
            let desiredRange: CALayer.DynamicRange = shouldEnableHDR ? .high : .standard
            if layer.preferredDynamicRange != desiredRange {
                layer.preferredDynamicRange = desiredRange
            }
            if abs(layer.contentsHeadroom - headroom) > 0.01 {
                layer.contentsHeadroom = headroom
            }
        }
        if layer.wantsExtendedDynamicRangeContent != shouldEnableHDR {
            layer.wantsExtendedDynamicRangeContent = shouldEnableHDR
        }
    }

    private func setupMetalPipeline() {
        let library = try! device.makeLibrary(source: MetalShaders.source, options: nil)
        let desc = MTLRenderPipelineDescriptor()
        desc.vertexFunction = library.makeFunction(name: "viewerVertex")
        desc.fragmentFunction = library.makeFunction(name: "viewerFragment")
        desc.colorAttachments[0].pixelFormat = .rgba16Float
        pipelineState = try! device.makeRenderPipelineState(descriptor: desc)

        let anisoDesc = MTLSamplerDescriptor()
        anisoDesc.minFilter = .linear
        anisoDesc.magFilter = .linear
        anisoDesc.mipFilter = .linear
        anisoDesc.maxAnisotropy = 16
        anisoDesc.sAddressMode = .clampToEdge
        anisoDesc.tAddressMode = .clampToEdge
        trilinearAnisoSampler = device.makeSamplerState(descriptor: anisoDesc)!

        let sharpDesc = MTLSamplerDescriptor()
        sharpDesc.minFilter = .linear
        sharpDesc.magFilter = .linear
        sharpDesc.mipFilter = .notMipmapped
        sharpDesc.sAddressMode = .clampToEdge
        sharpDesc.tAddressMode = .clampToEdge
        linearZeroMipSampler = device.makeSamplerState(descriptor: sharpDesc)!
    }

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        guard window != nil else {
            displayLink?.invalidate()
            displayLink = nil
            return
        }
        setupDisplayLink()
        syncDrawableSize()
        renderSingleFrame()
    }

    override func viewDidChangeBackingProperties() {
        super.viewDidChangeBackingProperties()
        syncDrawableSize()
        renderSingleFrame()
    }

    override func layout() {
        super.layout()
        syncDrawableSize()
        if !isPinching {
            offset = clampedOffset(for: offset, atZoom: zoom)
        }
        // 窗口尺寸变化必须立刻出帧，否则拉伸过程中会露黑边。
        renderSingleFrame()
        notifyHUD(force: true)
    }

    private func syncDrawableSize() {
        guard let metalLayer = metalLayer else { return }
        let scale = window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0
        metalLayer.contentsScale = scale
        let pixelW = max(1.0, round(bounds.width * scale))
        let pixelH = max(1.0, round(bounds.height * scale))
        let targetSize = CGSize(width: pixelW, height: pixelH)
        if metalLayer.drawableSize != targetSize {
            metalLayer.drawableSize = targetSize
        }
    }

    // MARK: - 120Hz ProMotion DisplayLink
    private func setupDisplayLink() {
        displayLink?.invalidate()
        let link = self.displayLink(target: self, selector: #selector(displayLinkTick(_:)))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 80, maximum: 120, preferred: 120)
        link.isPaused = true
        link.add(to: .main, forMode: .common)
        self.displayLink = link
    }

    private func wakeDisplayLink() {
        guard let link = displayLink else {
            renderSingleFrame()
            return
        }
        if link.isPaused {
            lastFrameTimestamp = CACurrentMediaTime()
            link.isPaused = false
        }
    }

    // 交互路径统一走这里：合并同一帧里的多次手势事件，等下一次 vsync 再画。
    private func requestInteractiveFrame(updateHUD: Bool = false) {
        needsRedraw = true
        if updateHUD {
            needsHUDRefresh = true
        }
        if displayLink == nil {
            renderSingleFrame()
            if updateHUD {
                notifyHUD()
            }
            needsRedraw = false
            needsHUDRefresh = false
            return
        }
        wakeDisplayLink()
    }

    @objc private func screenParametersChanged() {
        hdrRampHoldTimer = max(hdrRampHoldTimer, 0.5)
        wakeDisplayLink()
    }

    // MARK: - Public Photo Presentation API
    func clearPhoto() {
        cancelAllAnimations()
        currentTexture = nil
        displayTexture = nil
        fullTexture = nil
        currentTextureIsFullPixel = false
        fullPixelRequestInFlight = false
        imageWidth = 1.0
        imageHeight = 1.0
        currentFileName = ""
        isPreviewDecoding = false
        isRAWPhoto = false
        peakHDRLuminance = 1.0
        activeContentHeadroom = 1.0
        zoom = 1.0
        offset = .zero
        hdrMixCurrent = 0.0
        hdrMixTarget = 0.0
        hdrRampHoldTimer = 0.0
        imageOpacity = 0.0
        syncLayerHardwareEDRState(engageXDR: false)
        displayLink?.isPaused = true
        renderSingleFrame()
        notifyHUD(force: true)
    }

    func displayLoadedPhoto(_ photo: LoadedPhoto, preserveCameraIfSameURL: Bool) {
        let wasEmpty = (currentTexture == nil)
        let isUpgradeFromPreview = preserveCameraIfSameURL && (currentFileName == photo.url.lastPathComponent) && currentTexture != nil

        let wasPreview = isPreviewDecoding
        if photo.isFullPixel {
            fullTexture = photo.texture
            currentTexture = photo.texture
            currentTextureIsFullPixel = true
            fullPixelRequestInFlight = false
        } else {
            if !photo.isPreview {
                displayTexture = photo.texture
            }
            currentTexture = photo.texture
            currentTextureIsFullPixel = false
            if !preserveCameraIfSameURL {
                fullTexture = nil
                fullPixelRequestInFlight = false
            }
        }
        imageWidth = Double(max(1, photo.pixelWidth))
        imageHeight = Double(max(1, photo.pixelHeight))
        currentFileName = photo.url.lastPathComponent
        isPreviewDecoding = photo.isPreview
        isRAWPhoto = photo.isRAW
        peakHDRLuminance = photo.peakLinearLuminance
        activeContentHeadroom = photo.targetContentHeadroom

        // Immediately tell QuartzCore/WindowServer to schedule the XDR Mini-LED backlight boost!
        syncLayerHardwareEDRState(engageXDR: hdrEnabled)

        if !isUpgradeFromPreview {
            cancelAllAnimations()
            zoom = 1.0
            offset = .zero
            // Silky 120Hz bloom-in when transitioning from empty welcome screen -> first photo;
            // subsequent photo-to-photo flips remain instant for rapid culling.
            imageOpacity = wasEmpty ? 0.0 : 1.0
            hdrMixCurrent = hdrEnabled ? 1.0 : 0.0
            hdrMixTarget = hdrEnabled ? 1.0 : 0.0
        } else {
            imageOpacity = 1.0
            // 只有从嵌入预览切到 HDR 时才做高光渐入；显示分辨率升级到全像素时保持当前曝光。
            if wasPreview && hdrEnabled {
                hdrMixCurrent = 0.15
                hdrMixTarget = 1.0
            }
        }

        // Keep polling live NSScreen.maximumExtendedDynamicRangeColorComponentValue during the ~2.2s XDR hardware ramp
        hdrRampHoldTimer = 2.6
        requestInteractiveFrame(updateHUD: true)
        notifyHUD(force: true)
        maybeRequestFullPixel()
    }

    func fullPixelRequestDidFail() {
        fullPixelRequestInFlight = false
    }

    func toggleHDRMode() {
        guard currentTexture != nil else { return }
        hdrEnabled.toggle()
        if hdrEnabled {
            // Engage hardware XDR backlight immediately on turning HDR ON
            syncLayerHardwareEDRState(engageXDR: true)
        }
        hdrMixTarget = hdrEnabled ? 1.0 : 0.0
        hdrRampHoldTimer = max(hdrRampHoldTimer, 2.4)
        requestInteractiveFrame(updateHUD: true)
        notifyHUD(force: true)
    }

    func zoomToFitAnimated() {
        guard currentTexture != nil else { return }
        startSpring(toZoom: 1.0, toOffset: .zero)
    }

    func zoomToNative1xAnimated(anchor: SIMD2<Double>? = nil) {
        guard currentTexture != nil else { return }
        let target = max(1.0, nativePixelZoom)
        let focal = anchor ?? .zero
        let projectedOffset = focal - (focal - offset) * (target / zoom)
        let clamped = clampedOffset(for: projectedOffset, atZoom: target)
        startSpring(toZoom: target, toOffset: clamped)
    }

    /// Smooth 120Hz cursor-anchored step zoom used by ⌘+/⌘=/⌘- shortcuts AND LinearMouse's
    /// `Command + Mouse Wheel -> zoom` interception (which injects ⌘= / ⌘- key events).
    func zoomByStepAtCursor(factor: Double) {
        guard currentTexture != nil else { return }
        var focal: SIMD2<Double> = .zero
        if let win = window {
            let winPt = win.mouseLocationOutsideOfEventStream
            let local = convert(winPt, from: nil)
            if bounds.contains(local) {
                focal = SIMD2<Double>(
                    Double(local.x - bounds.width * 0.5),
                    Double(local.y - bounds.height * 0.5)
                )
            }
        }
        applyWheelZoomStep(factor: factor, anchor: focal)
    }

    /// Unified smooth wheel/step zoom with iOS-style rubber-band resistance past minZoom/maxZoom
    /// and automatic 120Hz spring snap-back — matching trackpad pinch behavior 1:1.
    private func applyWheelZoomStep(factor: Double, anchor: SIMD2<Double>) {
        if !wheelZoomActive {
            springActive = false
            mouseCoastActive = false
            wheelRawTargetZoom = inverseRubberBandZoom(from: zoom)
            wheelZoomActive = true
        }
        let rawMin = minZoom * 0.60
        let rawMax = maxZoom * 1.90
        wheelRawTargetZoom = min(max(wheelRawTargetZoom * factor, rawMin), rawMax)
        wheelTargetZoom = rubberBandZoom(from: wheelRawTargetZoom)
        wheelAnchorPoint = anchor

        if wheelTargetZoom < minZoom - 1e-4 || wheelTargetZoom > maxZoom + 1e-4 {
            wheelBounceHoldTimer = 0.12
        } else {
            wheelBounceHoldTimer = 0.0
        }
        wakeDisplayLink()
    }

    // MARK: - Camera Geometry Helpers
    private var fitScale: Double {
        let vw = max(1.0, Double(bounds.width))
        let vh = max(1.0, Double(bounds.height))
        return min(vw / imageWidth, vh / imageHeight)
    }

    private var backingScale: Double {
        Double(window?.backingScaleFactor ?? NSScreen.main?.backingScaleFactor ?? 2.0)
    }

    private var nativePixelZoom: Double {
        1.0 / max(1e-6, fitScale * backingScale)
    }

    private var maxZoom: Double {
        max(nativePixelZoom * 24.0, 32.0)
    }

    private func maxAllowedOffset(atZoom z: Double) -> SIMD2<Double> {
        let vw = max(1.0, Double(bounds.width))
        let vh = max(1.0, Double(bounds.height))
        let dispW = imageWidth * fitScale * z
        let dispH = imageHeight * fitScale * z
        return SIMD2<Double>(
            max(0.0, (dispW - vw) * 0.5),
            max(0.0, (dispH - vh) * 0.5)
        )
    }

    private func clampedOffset(for candidate: SIMD2<Double>, atZoom z: Double) -> SIMD2<Double> {
        let lim = maxAllowedOffset(atZoom: z)
        return SIMD2<Double>(
            min(max(candidate.x, -lim.x), lim.x),
            min(max(candidate.y, -lim.y), lim.y)
        )
    }

    private func viewCenteredPoint(from event: NSEvent) -> SIMD2<Double> {
        let local = convert(event.locationInWindow, from: nil)
        return SIMD2<Double>(
            Double(local.x) - Double(bounds.width) * 0.5,
            Double(local.y) - Double(bounds.height) * 0.5
        )
    }

    private func rubberBandZoom(from rawZoom: Double) -> Double {
        let hi = maxZoom
        if rawZoom < minZoom {
            let ratio = max(rawZoom / minZoom, 1e-4)
            let logUnder = -log(ratio)
            return minZoom * exp(-0.48 * log1p(logUnder / 0.48))
        } else if rawZoom > hi {
            let ratio = rawZoom / hi
            let logOver = log(ratio)
            return hi * exp(0.35 * log1p(logOver / 0.35))
        } else {
            return rawZoom
        }
    }

    private func inverseRubberBandZoom(from displayZoom: Double) -> Double {
        let hi = maxZoom
        if displayZoom < minZoom {
            let logDisp = -log(max(displayZoom / minZoom, 1e-3))
            let logUnder = 0.48 * (exp(min(logDisp / 0.48, 8.0)) - 1.0)
            return minZoom * exp(-logUnder)
        } else if displayZoom > hi {
            let logDisp = log(displayZoom / hi)
            let logOver = 0.35 * (exp(min(logDisp / 0.35, 8.0)) - 1.0)
            return hi * exp(logOver)
        } else {
            return displayZoom
        }
    }

    private func applyPanDeltaWithRubberBand(_ delta: SIMD2<Double>, to current: SIMD2<Double>, atZoom z: Double) -> SIMD2<Double> {
        let lim = maxAllowedOffset(atZoom: z)
        var next = current
        for axis in 0..<2 {
            let c = current[axis]
            let d = delta[axis]
            let l = lim[axis]
            let outside = (c > l && d > 0) || (c < -l && d < 0)
            if outside {
                let overDist = abs(c) - l
                let resistance = 1.0 / (1.0 + overDist / 180.0) * 0.36
                next[axis] = c + d * resistance
            } else {
                next[axis] = c + d
            }
        }
        return next
    }

    private func cancelAllAnimations() {
        wheelZoomActive = false
        wheelBounceHoldTimer = 0.0
        springActive = false
        mouseCoastActive = false
        springLogZoomVelocity = 0.0
        springOffsetVelocity = .zero
        dragVelocity = .zero
    }

    private func startSpring(toZoom targetZ: Double, toOffset targetOff: SIMD2<Double>) {
        wheelZoomActive = false
        wheelBounceHoldTimer = 0.0
        mouseCoastActive = false
        springTargetZoom = min(max(targetZ, minZoom), maxZoom)
        springTargetOffset = targetOff
        springActive = true
        wakeDisplayLink()
    }

    private func snapBackIfNeeded(focalPoint: SIMD2<Double> = .zero) {
        let targetZ = min(max(zoom, minZoom), maxZoom)
        var projectedOff = offset
        if abs(targetZ - zoom) > 1e-5 {
            if zoom < minZoom {
                projectedOff = .zero
            } else {
                projectedOff = focalPoint - (focalPoint - offset) * (targetZ / zoom)
            }
        }
        let clampedOff = (targetZ <= minZoom + 1e-5) ? .zero : clampedOffset(for: projectedOff, atZoom: targetZ)

        let zoomDiff = abs(zoom - targetZ)
        let offDiff = simd_length(offset - clampedOff)
        if zoomDiff > 1e-4 || offDiff > 0.25 {
            startSpring(toZoom: targetZ, toOffset: clampedOff)
        }
    }

    // MARK: - 1) Trackpad Pinch-to-Zoom (iPhone Photos 120Hz Direct Manipulation + Spring Bounce)
    override func magnify(with event: NSEvent) {
        guard currentTexture != nil else { return }
        let focal = viewCenteredPoint(from: event)
        lastPinchFocalPoint = focal

        if event.phase == .began || !isPinching {
            cancelAllAnimations()
            isPinching = true
            pinchRawZoom = inverseRubberBandZoom(from: zoom)
        }

        if event.phase == .began || event.phase == .changed || event.phase == [] {
            let step = max(0.12, 1.0 + Double(event.magnification))
            pinchRawZoom *= step
            let newZoom = rubberBandZoom(from: pinchRawZoom)

            offset = focal - (focal - offset) * (newZoom / zoom)
            zoom = newZoom

            requestInteractiveFrame(updateHUD: true)
        }

        if event.phase == .ended || event.phase == .cancelled {
            isPinching = false
            snapBackIfNeeded(focalPoint: focal)
        }
    }

    override func smartMagnify(with event: NSEvent) {
        guard currentTexture != nil else { return }
        let focal = viewCenteredPoint(from: event)
        toggleQuickZoom(at: focal)
    }

    // MARK: - 2) Mouse Wheel Zoom (Direct & Cmd+Scroll) & Two-Finger Trackpad Pan
    override func scrollWheel(with event: NSEvent) {
        guard currentTexture != nil else { return }
        let isCmdPressed = event.modifierFlags.contains(.command)
        let isRealTrackpadGesture = event.hasPreciseScrollingDeltas && (event.phase != [] || event.momentumPhase != [])

        // Physical mouse wheel (no touch phase) zooms directly like Windows Photos —
        // whether Command is held or not! Trackpad two-finger scroll still pans unless Command is held.
        if isCmdPressed || !isRealTrackpadGesture {
            if isRealTrackpadGesture && event.momentumPhase != [] { return }

            let focal = viewCenteredPoint(from: event)

            if isRealTrackpadGesture {
                cancelAllAnimations()
                let dy = Double(event.isDirectionInvertedFromDevice ? -event.scrollingDeltaY : event.scrollingDeltaY)
                let factor = exp(dy * 0.0075)
                let newZoom = min(max(zoom * factor, minZoom), maxZoom)
                var nextOffset = focal - (focal - offset) * (newZoom / zoom)
                if newZoom < zoom {
                    nextOffset = clampedOffset(for: nextOffset, atZoom: newZoom)
                }
                zoom = newZoom
                offset = nextOffset
                requestInteractiveFrame(updateHUD: true)
            } else {
                // Mouse wheel (discrete or smooth-scroll utility like LinearMouse/Mos):
                // Respect the desktop scroll direction directly so wheel UP = Zoom IN and wheel DOWN = Zoom OUT (Windows Photos feel).
                let primaryDelta = abs(event.scrollingDeltaY) >= abs(event.deltaY)
                    ? Double(event.scrollingDeltaY)
                    : Double(event.deltaY)
                let rawDeltaY = primaryDelta
                if abs(rawDeltaY) < 1e-5 { return }

                let zoomStepFactor: Double
                if event.hasPreciseScrollingDeltas {
                    let clampedPts = min(max(rawDeltaY, -90.0), 90.0)
                    zoomStepFactor = exp(clampedPts * 0.006)
                } else {
                    let sign = rawDeltaY >= 0 ? 1.0 : -1.0
                    let mag = abs(rawDeltaY)
                    // Log-compress large line multipliers (e.g. LinearMouse speed boost) so 1 notch feels crisp & controlled
                    let effectiveNotches = min(log2(1.0 + mag), 2.8)
                    zoomStepFactor = pow(1.24, sign * effectiveNotches)
                }

                applyWheelZoomStep(factor: zoomStepFactor, anchor: focal)
            }
            return
        }

        // Trackpad Two-Finger Panning
        let dx = Double(event.scrollingDeltaX)
        let dy = Double(event.scrollingDeltaY)

        if isPinching {
            if event.momentumPhase == [] {
                offset.x += dx
                offset.y += dy
                requestInteractiveFrame()
            }
            return
        }

        guard zoom > 1.001 else { return }

        if event.phase == .began {
            isTrackpadPanning = true
            cancelAllAnimations()
        }

        if event.phase == .began || event.phase == .changed {
            offset = applyPanDeltaWithRubberBand(SIMD2<Double>(dx, dy), to: offset, atZoom: zoom)
            requestInteractiveFrame()
        } else if event.momentumPhase == .began || event.momentumPhase == .changed {
            let next = applyPanDeltaWithRubberBand(SIMD2<Double>(dx, dy), to: offset, atZoom: zoom)
            offset = next
            let lim = maxAllowedOffset(atZoom: zoom)
            let overshoot = max(max(0.0, abs(offset.x) - lim.x), max(0.0, abs(offset.y) - lim.y))
            if overshoot > 36.0 {
                snapBackIfNeeded()
                return
            }
            requestInteractiveFrame()
        }

        if event.phase == .ended || event.phase == .cancelled {
            isTrackpadPanning = false
            if event.momentumPhase == [] {
                snapBackIfNeeded()
            }
        }
        if event.momentumPhase == .ended || event.momentumPhase == .cancelled {
            snapBackIfNeeded()
        }
    }

    // MARK: - 3) Mouse Left-Click Drag Pan & Double-Click 1:1 Toggle
    override func mouseDown(with event: NSEvent) {
        window?.makeFirstResponder(self)
        let local = convert(event.locationInWindow, from: nil)

        // Top titlebar + control header zone behaves like a native titlebar (double-click zooms window, never photo!)
        let isFullScreen = window?.styleMask.contains(.fullScreen) ?? false
        let headerSafeHeight: CGFloat = isFullScreen ? 52.0 : 76.0
        if local.y < headerSafeHeight {
            if event.clickCount == 2 {
                window?.zoom(nil)
            } else {
                window?.performDrag(with: event)
            }
            return
        }

        guard currentTexture != nil else { return }
        if event.clickCount == 2 {
            let focal = viewCenteredPoint(from: event)
            toggleQuickZoom(at: focal)
            return
        }

        guard zoom > 1.001 else { return }
        cancelAllAnimations()
        isMouseDragging = true
        lastDragPoint = viewCenteredPoint(from: event)
        lastDragTimestamp = event.timestamp
        dragVelocity = .zero
        NSCursor.closedHand.set()
    }

    override func mouseDragged(with event: NSEvent) {
        guard isMouseDragging, currentTexture != nil else { return }
        let pt = viewCenteredPoint(from: event)
        let delta = pt - lastDragPoint
        let dt = max(1.0 / 240.0, event.timestamp - lastDragTimestamp)

        let instVel = delta / dt
        dragVelocity = dragVelocity * 0.4 + instVel * 0.6

        lastDragPoint = pt
        lastDragTimestamp = event.timestamp

        offset = applyPanDeltaWithRubberBand(delta, to: offset, atZoom: zoom)
        requestInteractiveFrame()
    }

    override func mouseUp(with event: NSEvent) {
        guard isMouseDragging else { return }
        isMouseDragging = false
        NSCursor.arrow.set()

        let timeSinceLastMove = event.timestamp - lastDragTimestamp
        let lim = maxAllowedOffset(atZoom: zoom)
        let isOutOfBounds = abs(offset.x) > lim.x + 0.5 || abs(offset.y) > lim.y + 0.5

        if isOutOfBounds {
            snapBackIfNeeded()
        } else if timeSinceLastMove < 0.06 && simd_length(dragVelocity) > 140.0 {
            mouseCoastActive = true
            wakeDisplayLink()
        }
    }

    private func toggleQuickZoom(at focal: SIMD2<Double>) {
        let target1x = max(2.0, nativePixelZoom)
        if zoom < min(1.15, target1x * 0.85) {
            let projected = focal - (focal - offset) * (target1x / zoom)
            let clamped = clampedOffset(for: projected, atZoom: target1x)
            startSpring(toZoom: target1x, toOffset: clamped)
        } else {
            startSpring(toZoom: 1.0, toOffset: .zero)
        }
    }

    // MARK: - Keyboard Shortcuts
    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        if event.modifierFlags.contains(.command) {
            switch event.keyCode {
            case 24, 69: // ⌘= / ⌘+ / Numpad + (also injected by LinearMouse Command+Scroll!)
                zoomByStepAtCursor(factor: 1.25)
                return true
            case 27, 78: // ⌘- / Numpad - (also injected by LinearMouse Command+Scroll!)
                zoomByStepAtCursor(factor: 1.0 / 1.25)
                return true
            default:
                break
            }
        }
        return super.performKeyEquivalent(with: event)
    }

    override func keyDown(with event: NSEvent) {
        let isCmd = event.modifierFlags.contains(.command)
        switch event.keyCode {
        case 48: // Tab -> Toggle SD Card / Folder Browser Drawer
            onToggleBrowser?()
            return
        case 123: // Left Arrow -> Previous Photo
            onNavigateDelta?(-1)
            return
        case 124: // Right Arrow -> Next Photo
            onNavigateDelta?(1)
            return
        case 126 where isCmd: // Cmd + Up -> Previous Folder
            onNavigateFolderDelta?(-1)
            return
        case 125 where isCmd: // Cmd + Down -> Next Folder
            onNavigateFolderDelta?(1)
            return
        case 24, 69: // = / + / Numpad +
            zoomByStepAtCursor(factor: 1.25)
            return
        case 27, 78: // - / Numpad -
            zoomByStepAtCursor(factor: 1.0 / 1.25)
            return
        default:
            break
        }
        guard let chars = event.charactersIgnoringModifiers?.lowercased() else {
            super.keyDown(with: event)
            return
        }
        switch chars {
        case "[":
            onNavigateFolderDelta?(-1)
        case "]":
            onNavigateFolderDelta?(1)
        case "h":
            toggleHDRMode()
        case "i":
            onToggleEXIF?()
        case "e":
            onOpenInCameraRaw?()
        case "0":
            zoomToFitAnimated()
        case "1":
            zoomToNative1xAnimated()
        case " ":
            toggleQuickZoom(at: .zero)
        default:
            super.keyDown(with: event)
        }
    }

    // MARK: - Drag & Drop Support
    override func draggingEntered(_ sender: NSDraggingInfo) -> NSDragOperation {
        if !extractDroppedURLs(from: sender).isEmpty {
            return .copy
        }
        return []
    }

    override func performDragOperation(_ sender: NSDraggingInfo) -> Bool {
        let urls = extractDroppedURLs(from: sender)
        guard !urls.isEmpty else { return false }
        onFilesDropped?(urls)
        return true
    }

    private func extractDroppedURLs(from sender: NSDraggingInfo) -> [URL] {
        guard let urls = sender.draggingPasteboard.readObjects(
            forClasses: [NSURL.self],
            options: [.urlReadingFileURLsOnly: true]
        ) as? [URL] else {
            return []
        }
        return urls
    }

    // MARK: - 120Hz Physics Step & Render Loop
    @objc private func displayLinkTick(_ link: CADisplayLink) {
        let now = link.targetTimestamp
        var dt = now - lastFrameTimestamp
        lastFrameTimestamp = now
        if dt <= 0 || dt > 0.1 { dt = 1.0 / 120.0 }

        var keepAlive = false
        var shouldRender = needsRedraw

        if currentTexture != nil && imageOpacity < 0.999 {
            let alpha = Float(1.0 - exp(-12.0 * dt))
            imageOpacity += (1.0 - imageOpacity) * alpha
            if imageOpacity > 0.995 { imageOpacity = 1.0 }
            keepAlive = true
            shouldRender = true
        } else if currentTexture != nil {
            imageOpacity = 1.0
        }

        if abs(hdrMixCurrent - hdrMixTarget) > 0.001 {
            let alpha = Float(1.0 - exp(-8.0 * dt))
            hdrMixCurrent += (hdrMixTarget - hdrMixCurrent) * alpha
            keepAlive = true
            shouldRender = true
        } else {
            hdrMixCurrent = hdrMixTarget
            if !hdrEnabled {
                // Once SDR transition finishes, release hardware XDR backlight boost cleanly back to SDR 1.0x
                syncLayerHardwareEDRState(engageXDR: false)
            }
        }

        if hdrRampHoldTimer > 0 {
            hdrRampHoldTimer -= dt
            keepAlive = true
            // XDR 背光爬升期间只刷新 HUD 读数，不必每帧重画已经稳定的照片。
            needsHUDRefresh = true
        }

        if wheelZoomActive {
            let currentLog = log(max(zoom, 1e-4))
            let targetLog = log(max(wheelTargetZoom, 1e-4))
            let diff = targetLog - currentLog

            if abs(diff) < 0.00025 {
                let nextZoom = wheelTargetZoom
                var nextOffset = wheelAnchorPoint - (wheelAnchorPoint - offset) * (nextZoom / zoom)
                nextOffset = clampedOffset(for: nextOffset, atZoom: nextZoom)
                zoom = nextZoom
                offset = nextOffset
                wheelZoomActive = false
                shouldRender = true
                needsHUDRefresh = true
            } else {
                let alpha = 1.0 - exp(-24.0 * dt)
                let nextZoom = exp(currentLog + diff * alpha)
                var nextOffset = wheelAnchorPoint - (wheelAnchorPoint - offset) * (nextZoom / zoom)
                nextOffset = clampedOffset(for: nextOffset, atZoom: nextZoom)
                zoom = nextZoom
                offset = nextOffset
                keepAlive = true
                shouldRender = true
                needsHUDRefresh = true
            }
        }

        // Rubber-band spring snap-back after mouse wheel stops overshooting minZoom or maxZoom
        if wheelBounceHoldTimer > 0 {
            wheelBounceHoldTimer -= dt
            if wheelBounceHoldTimer <= 0 {
                wheelBounceHoldTimer = 0
                if zoom < minZoom - 1e-4 || zoom > maxZoom + 1e-4 ||
                    wheelTargetZoom < minZoom - 1e-4 || wheelTargetZoom > maxZoom + 1e-4 {
                    snapBackIfNeeded(focalPoint: wheelAnchorPoint)
                    keepAlive = true
                }
            } else {
                keepAlive = true
            }
        }

        if springActive {
            let omega = 22.0
            let expTerm = exp(-omega * dt)

            let curLog = log(max(zoom, 1e-4))
            let tgtLog = log(max(springTargetZoom, 1e-4))
            let x0 = curLog - tgtLog
            let v0 = springLogZoomVelocity
            let x1 = (x0 + (v0 + omega * x0) * dt) * expTerm
            let v1 = (v0 - omega * (v0 + omega * x0) * dt) * expTerm
            zoom = exp(tgtLog + x1)
            springLogZoomVelocity = v1

            let p0 = offset - springTargetOffset
            let pv0 = springOffsetVelocity
            let p1 = (p0 + (pv0 + omega * p0) * dt) * expTerm
            let pv1 = (pv0 - omega * (pv0 + omega * p0) * dt) * expTerm
            offset = springTargetOffset + p1
            springOffsetVelocity = pv1

            if abs(x1) < 0.0002 && abs(v1) < 0.002 && simd_length(p1) < 0.15 && simd_length(pv1) < 1.0 {
                zoom = springTargetZoom
                offset = springTargetOffset
                springLogZoomVelocity = 0.0
                springOffsetVelocity = .zero
                springActive = false
                shouldRender = true
                needsHUDRefresh = true
            } else {
                keepAlive = true
                shouldRender = true
                needsHUDRefresh = true
            }
        }

        if mouseCoastActive {
            let decay = exp(-6.5 * dt)
            offset = applyPanDeltaWithRubberBand(dragVelocity * dt, to: offset, atZoom: zoom)
            dragVelocity *= decay

            let lim = maxAllowedOffset(atZoom: zoom)
            let overshoot = max(max(0.0, abs(offset.x) - lim.x), max(0.0, abs(offset.y) - lim.y))
            if overshoot > 28.0 {
                mouseCoastActive = false
                snapBackIfNeeded()
                keepAlive = true
            } else if simd_length(dragVelocity) < 18.0 {
                mouseCoastActive = false
                if overshoot > 0.25 {
                    snapBackIfNeeded()
                    keepAlive = true
                }
            } else {
                keepAlive = true
            }
            shouldRender = true
        }

        if shouldRender {
            renderSingleFrame()
            needsRedraw = false
        }
        maybeRequestFullPixel()
        if needsRedraw {
            renderSingleFrame()
            needsRedraw = false
        }
        if needsHUDRefresh {
            notifyHUD()
            needsHUDRefresh = false
        }

        if !keepAlive && !isPinching && !isMouseDragging && !isTrackpadPanning {
            link.isPaused = true
        }
    }

    // MARK: - Pure GPU Single-Quad Render
    func renderSingleFrame() {
        guard let metalLayer = metalLayer,
              bounds.width > 1, bounds.height > 1 else { return }

        drawableInflightSemaphore.wait()
        guard let drawable = metalLayer.nextDrawable(),
              let cmdBuf = commandQueue.makeCommandBuffer() else {
            drawableInflightSemaphore.signal()
            return
        }

        let passDesc = MTLRenderPassDescriptor()
        passDesc.colorAttachments[0].texture = drawable.texture
        passDesc.colorAttachments[0].loadAction = .clear
        passDesc.colorAttachments[0].clearColor = MTLClearColor(red: 0.008, green: 0.008, blue: 0.009, alpha: 1.0)
        passDesc.colorAttachments[0].storeAction = .store

        if let tex = currentTexture,
           let encoder = cmdBuf.makeRenderCommandEncoder(descriptor: passDesc) {
            let vw = max(1.0, Double(bounds.width))
            let vh = max(1.0, Double(bounds.height))
            let dispW = imageWidth * fitScale * zoom
            let dispH = imageHeight * fitScale * zoom

            let uMin = 0.5 - (vw * 0.5 + offset.x) / dispW
            let uMax = 0.5 + (vw * 0.5 - offset.x) / dispW
            let vMin = 0.5 - (vh * 0.5 + offset.y) / dispH
            let vMax = 0.5 + (vh * 0.5 - offset.y) / dispH

            let texW = Double(tex.width)
            let texH = Double(tex.height)
            let texScaleRatio = imageWidth / max(1.0, texW)
            let screenPxPerTexel = Float(fitScale * zoom * backingScale * texScaleRatio)
            let vpSizePx = SIMD2<Float>(Float(metalLayer.drawableSize.width), Float(metalLayer.drawableSize.height))
            let isFullScreen = window?.styleMask.contains(.fullScreen) ?? false
            let topGlassPx = Float((isFullScreen ? 72.0 : 114.0) * backingScale) // Smooth progressive frosted glass covering both Row 1 (logo) & Row 2 (controls)

            var uniforms = ViewerUniforms(
                uvOrigin: SIMD2<Float>(Float(uMin), Float(vMin)),
                uvSpan: SIMD2<Float>(Float(uMax - uMin), Float(vMax - vMin)),
                texSize: SIMD2<Float>(Float(texW), Float(texH)),
                viewportSizePx: vpSizePx,
                screenPixelsPerTexel: screenPxPerTexel,
                hdrMix: hdrMixCurrent,
                imageOpacity: imageOpacity,
                topEdgeGlassPx: topGlassPx
            )

            encoder.setRenderPipelineState(pipelineState)
            encoder.setVertexBytes(&uniforms, length: MemoryLayout<ViewerUniforms>.stride, index: 0)
            encoder.setFragmentBytes(&uniforms, length: MemoryLayout<ViewerUniforms>.stride, index: 0)
            encoder.setFragmentTexture(tex, index: 0)
            encoder.setFragmentSamplerState(trilinearAnisoSampler, index: 0)
            encoder.setFragmentSamplerState(linearZeroMipSampler, index: 1)
            encoder.drawPrimitives(type: .triangleStrip, vertexStart: 0, vertexCount: 4)
            encoder.endEncoding()
        } else if let encoder = cmdBuf.makeRenderCommandEncoder(descriptor: passDesc) {
            encoder.endEncoding()
        }

        cmdBuf.present(drawable)
        cmdBuf.addCompletedHandler { [drawableInflightSemaphore] _ in
            drawableInflightSemaphore.signal()
        }
        cmdBuf.commit()
    }

    private func maybeRequestFullPixel() {
        guard currentTexture != nil, !isPreviewDecoding else { return }
        let screenPixelsPerImagePixel = fitScale * zoom * backingScale
        if currentTextureIsFullPixel {
            // 缩回适应窗口后丢掉全像素纹理，常驻内存回到显示分辨率。
            if screenPixelsPerImagePixel < 0.45, displayTexture != nil {
                currentTexture = displayTexture
                currentTextureIsFullPixel = false
                fullTexture = nil
                fullPixelRequestInFlight = false
                needsRedraw = true
                onReleaseFullPixel?()
            }
            return
        }
        guard !fullPixelRequestInFlight else { return }
        // 屏幕像素密度接近原图像素时再解全图，适应窗口阶段继续用显示分辨率纹理。
        if screenPixelsPerImagePixel >= 0.72 {
            fullPixelRequestInFlight = true
            onNeedsFullPixel?()
        }
    }

    private func notifyHUD(force: Bool = false) {
        let activeScreen = window?.screen ?? NSScreen.main
        let liveEDR = Float(activeScreen?.maximumExtendedDynamicRangeColorComponentValue ?? 1.0)
        let nits = luminanceMeter.measure(
            screen: activeScreen,
            liveEDR: liveEDR,
            peakHDRLuminance: peakHDRLuminance,
            hdrEnabled: hdrEnabled
        )
        let state = CanvasHUDState(
            hasPhoto: currentTexture != nil,
            fileName: currentFileName,
            pixelWidth: Int(round(imageWidth)),
            pixelHeight: Int(round(imageHeight)),
            isPreviewDecoding: isPreviewDecoding,
            isRAW: isRAWPhoto,
            hdrEnabled: hdrEnabled,
            peakHDR: peakHDRLuminance,
            // HUD 只显示一位小数与 10 nit 步进，量化后再比较，避免 EDR 微抖触发整栏重绘。
            screenEDR: (liveEDR * 10.0).rounded() / 10.0,
            sdrWhiteNits: (nits.sdrWhiteNits / 10.0).rounded() * 10.0,
            activeOutputNits: (nits.activeOutputNits / 10.0).rounded() * 10.0,
            zoomRelativeToFit: zoom,
            zoomRelativeToNativePixel: zoom / max(1e-6, nativePixelZoom)
        )
        if !force, lastPublishedHUDState == state {
            return
        }
        lastPublishedHUDState = state
        onHUDUpdate?(state)
    }
}
