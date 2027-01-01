import AppKit
import QuartzCore

// MARK: - Non-Activating Right-Side Liquid Glass EXIF Inspector Panel
private final class KeyForwardingInspectorPanel: NSPanel {
    var onForwardedKeyDown: ((NSEvent) -> Bool)?

    // Never steal key-window focus from the photo canvas so Liquid Glass never shifts brightness
    // or draws an active key-window shadow outline when clicking the EXIF panel.
    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }

    override func keyDown(with event: NSEvent) {
        if onForwardedKeyDown?(event) == true {
            return
        }
        super.keyDown(with: event)
    }
}

/// Detached right-side floating Liquid Glass EXIF Inspector drawer.
/// Mirrors BrowserDrawerController on the right edge so both can stay open simultaneously without colliding,
/// and never adds subviews onto the 16-bit XDR Metal canvas.
@MainActor
final class EXIFInspectorController: NSObject {
    private let panel: KeyForwardingInspectorPanel
    private var isDrawerOpen: Bool = false
    private var visibilityGeneration: UInt64 = 0

    // UI Elements
    private var fileNameLabel: NSTextField!
    private var fileMetaLabel: NSTextField!
    private var cameraLabel: NSTextField!
    private var lensLabel: NSTextField!
    private var heroCard: NSView!
    private var pillsStack: NSStackView!
    private var rowsStack: NSStackView!
    private var emptyHintLabel: NSTextField!

    var isVisible: Bool { isDrawerOpen }
    var onRequestClose: (() -> Void)?
    var onForwardedKeyEvent: ((NSEvent) -> Bool)?

    override init() {
        let p = KeyForwardingInspectorPanel(
            contentRect: NSRect(x: 0, y: 0, width: 292, height: 520),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.appearance = NSAppearance(named: .darkAqua)
        p.isOpaque = false
        p.backgroundColor = .clear
        // NSGlassEffectView renders its own native squircle depth; disabling legacy NSWindow shadow
        // prevents macOS WindowServer from drawing a rectangular shadow box behind the rounded corners.
        p.hasShadow = false
        p.level = .normal
        p.hidesOnDeactivate = true
        p.collectionBehavior = [.fullScreenAuxiliary]
        self.panel = p

        super.init()

        p.onForwardedKeyDown = { [weak self] event in
            self?.onForwardedKeyEvent?(event) ?? false
        }

        buildUI()
    }

    // MARK: - Window Positioning & Fluid Right-Edge Slide Animation
    private func targetInspectorFrame(for parentWindow: NSWindow) -> NSRect {
        let winFrame = parentWindow.frame
        let isFullScreen = parentWindow.styleMask.contains(.fullScreen)
        let width: CGFloat = min(292.0, max(252.0, winFrame.width * 0.34))
        let topOffset: CGFloat = isFullScreen ? 52.0 : 82.0
        let sideInset: CGFloat = 12.0
        let bottomInset: CGFloat = 12.0
        let maxHeight = max(260.0, winFrame.height - topOffset - bottomInset)
        // Compact card height so all EXIF rows fit cleanly with generous bottom padding
        let h = min(maxHeight, 620.0)
        let y = round(winFrame.maxY - topOffset - h)

        return NSRect(
            x: round(winFrame.maxX - width - sideInset),
            y: max(round(winFrame.minY + bottomInset), y),
            width: round(width),
            height: round(h)
        )
    }

    func show(attachedTo parentWindow: NSWindow, animated: Bool = true) {
        visibilityGeneration &+= 1
        let wasOpen = isDrawerOpen && panel.parent != nil && panel.isVisible
        isDrawerOpen = true

        let target = targetInspectorFrame(for: parentWindow)
        if panel.parent == nil {
            parentWindow.addChildWindow(panel, ordered: .above)
        }

        guard animated && !wasOpen else {
            panel.alphaValue = 1.0
            if panel.frame != target {
                panel.setFrame(target, display: true)
            }
            panel.orderFront(nil)
            return
        }

        var startFrame = target
        startFrame.origin.x += 26.0
        panel.alphaValue = 0.0
        panel.setFrame(startFrame, display: true)
        panel.orderFront(nil)

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.34
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.16, 1.0, 0.30, 1.0)
            ctx.allowsImplicitAnimation = true
            panel.animator().setFrame(target, display: true)
            panel.animator().alphaValue = 1.0
        }
    }

    func hide(animated: Bool = true) {
        visibilityGeneration &+= 1
        let gen = visibilityGeneration
        let wasAttached = (panel.parent != nil)
        isDrawerOpen = false

        guard animated && wasAttached && panel.isVisible else {
            if let parent = panel.parent {
                parent.removeChildWindow(panel)
            }
            panel.alphaValue = 0.0
            panel.orderOut(nil)
            return
        }

        var endFrame = panel.frame
        endFrame.origin.x += 22.0

        NSAnimationContext.runAnimationGroup({ ctx in
            ctx.duration = 0.22
            ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.4, 0.0, 0.8, 1.0)
            ctx.allowsImplicitAnimation = true
            panel.animator().setFrame(endFrame, display: true)
            panel.animator().alphaValue = 0.0
        }, completionHandler: { [weak self] in
            Task { @MainActor in
                guard let self = self, self.visibilityGeneration == gen, !self.isDrawerOpen else { return }
                if let parent = self.panel.parent {
                    parent.removeChildWindow(self.panel)
                }
                self.panel.orderOut(nil)
            }
        })
    }

    func reposition(relativeTo parentWindow: NSWindow) {
        guard isDrawerOpen, panel.parent != nil else { return }
        let frame = targetInspectorFrame(for: parentWindow)
        if panel.frame != frame {
            panel.setFrame(frame, display: true)
        }
    }

    // MARK: - Content Update
    func update(info: PhotoCaptureInfo?) {
        guard let info = info else {
            fileNameLabel.stringValue = "未加载照片"
            fileMetaLabel.stringValue = ""
            cameraLabel.isHidden = true
            lensLabel.isHidden = true
            pillsStack.isHidden = true
            emptyHintLabel.isHidden = false
            emptyHintLabel.stringValue = "打开任意 RAW 或图片以查看 EXIF 信息"
            clearStack(rowsStack)
            return
        }

        fileNameLabel.stringValue = info.fileName
        fileMetaLabel.stringValue = info.fileMetaSummary
        fileMetaLabel.isHidden = info.fileMetaSummary.isEmpty

        if let cam = info.cameraModel, !cam.isEmpty {
            cameraLabel.stringValue = cam
            cameraLabel.isHidden = false
        } else {
            cameraLabel.isHidden = true
        }

        if let lens = info.lensModel, !lens.isEmpty {
            lensLabel.stringValue = lens
            lensLabel.textColor = NSColor(white: 0.84, alpha: 0.92)
            lensLabel.isHidden = false
        } else if info.isLikelyManualLens {
            lensLabel.stringValue = "手动镜头（无镜头电子触点信息）"
            lensLabel.textColor = NSColor(white: 0.66, alpha: 0.86)
            lensLabel.isHidden = false
        } else {
            lensLabel.isHidden = true
        }

        // Rebuild Exposure Hero Pills (only showing non-empty values!)
        clearStack(pillsStack)
        if info.exposurePills.isEmpty {
            pillsStack.isHidden = true
        } else {
            pillsStack.isHidden = false
            for pill in info.exposurePills {
                pillsStack.addArrangedSubview(makeExposurePillView(label: pill.label, value: pill.value))
            }
        }

        // Rebuild Key-Value Detail Rows
        clearStack(rowsStack)
        if info.rows.isEmpty {
            emptyHintLabel.isHidden = false
            emptyHintLabel.stringValue = "该文件未包含可解析的 EXIF 拍摄信息"
        } else {
            emptyHintLabel.isHidden = true
            for (index, row) in info.rows.enumerated() {
                if index > 0 {
                    rowsStack.addArrangedSubview(makeHairlineDivider())
                }
                rowsStack.addArrangedSubview(makeDetailRowView(label: row.label, value: row.value))
            }
        }
    }

    // MARK: - Build Native Liquid Glass Inspector UI
    private func buildUI() {
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 292, height: 620))

        // 1) Top Title Bar
        let titleIcon = NSImageView(image: NSImage(systemSymbolName: "camera.aperture", accessibilityDescription: nil)!)
        titleIcon.contentTintColor = NSColor(white: 0.92, alpha: 0.90)
        titleIcon.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            titleIcon.widthAnchor.constraint(equalToConstant: 14),
            titleIcon.heightAnchor.constraint(equalToConstant: 14)
        ])

        let headerTitle = NSTextField(labelWithString: "EXIF 拍摄信息")
        headerTitle.font = NSFont.systemFont(ofSize: 12.5, weight: .semibold)
        headerTitle.textColor = NSColor(white: 0.96, alpha: 0.96)

        let closeBtn = NSButton(
            image: NSImage(systemSymbolName: "xmark", accessibilityDescription: "关闭 EXIF 面板")!,
            target: self,
            action: #selector(closeClicked(_:))
        )
        closeBtn.isBordered = false
        closeBtn.contentTintColor = NSColor(white: 0.80, alpha: 0.85)
        closeBtn.toolTip = "关闭 (I / ⌘I)"
        closeBtn.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            closeBtn.widthAnchor.constraint(equalToConstant: 22),
            closeBtn.heightAnchor.constraint(equalToConstant: 22)
        ])

        let headerRow = NSStackView(views: [titleIcon, headerTitle, NSView(), closeBtn])
        headerRow.orientation = .horizontal
        headerRow.alignment = .centerY
        headerRow.spacing = 6
        headerRow.translatesAutoresizingMaskIntoConstraints = false

        // 2) Hero Card (Filename + Meta + Body + Lens)
        let card = NSView()
        card.wantsLayer = true
        card.layer?.backgroundColor = NSColor(calibratedWhite: 0.0, alpha: 0.24).cgColor
        card.layer?.cornerRadius = 12
        card.layer?.borderWidth = 0.5
        card.layer?.borderColor = NSColor(white: 1.0, alpha: 0.10).cgColor
        card.translatesAutoresizingMaskIntoConstraints = false
        self.heroCard = card

        fileNameLabel = NSTextField(labelWithString: "")
        fileNameLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 13.5, weight: .semibold)
        fileNameLabel.textColor = NSColor(white: 1.0, alpha: 0.98)
        fileNameLabel.lineBreakMode = .byTruncatingMiddle

        fileMetaLabel = NSTextField(labelWithString: "")
        fileMetaLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 11, weight: .medium)
        fileMetaLabel.textColor = NSColor(white: 0.72, alpha: 0.90)

        cameraLabel = NSTextField(labelWithString: "")
        cameraLabel.font = NSFont.systemFont(ofSize: 12, weight: .semibold)
        cameraLabel.textColor = NSColor(calibratedRed: 0.62, green: 0.86, blue: 1.0, alpha: 0.96)
        cameraLabel.lineBreakMode = .byTruncatingTail

        lensLabel = NSTextField(labelWithString: "")
        lensLabel.font = NSFont.systemFont(ofSize: 11.5, weight: .regular)
        lensLabel.textColor = NSColor(white: 0.84, alpha: 0.92)
        lensLabel.lineBreakMode = .byTruncatingTail

        let heroStack = NSStackView(views: [fileNameLabel, fileMetaLabel, cameraLabel, lensLabel])
        heroStack.orientation = .vertical
        heroStack.alignment = .leading
        heroStack.spacing = 4
        heroStack.setCustomSpacing(7, after: fileMetaLabel)
        heroStack.translatesAutoresizingMaskIntoConstraints = false
        card.addSubview(heroStack)

        NSLayoutConstraint.activate([
            heroStack.topAnchor.constraint(equalTo: card.topAnchor, constant: 10),
            heroStack.bottomAnchor.constraint(equalTo: card.bottomAnchor, constant: -10),
            heroStack.leadingAnchor.constraint(equalTo: card.leadingAnchor, constant: 12),
            heroStack.trailingAnchor.constraint(equalTo: card.trailingAnchor, constant: -12)
        ])

        // 3) Exposure Triangle Hero Pills
        pillsStack = NSStackView()
        pillsStack.orientation = .horizontal
        pillsStack.distribution = .fillEqually
        pillsStack.spacing = 6
        pillsStack.translatesAutoresizingMaskIntoConstraints = false

        // 4) Scrollable Key-Value Details
        rowsStack = NSStackView()
        rowsStack.orientation = .vertical
        rowsStack.alignment = .leading
        rowsStack.spacing = 0
        rowsStack.translatesAutoresizingMaskIntoConstraints = false

        let docView = FlippedDocumentView()
        docView.translatesAutoresizingMaskIntoConstraints = false
        docView.addSubview(rowsStack)

        let scroll = NSScrollView()
        scroll.drawsBackground = false
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        scroll.borderType = .noBorder
        scroll.wantsLayer = true
        scroll.layer?.cornerRadius = 12
        scroll.layer?.backgroundColor = NSColor(calibratedWhite: 0.0, alpha: 0.22).cgColor
        scroll.layer?.borderWidth = 0.5
        scroll.layer?.borderColor = NSColor(white: 1.0, alpha: 0.08).cgColor
        scroll.documentView = docView
        scroll.translatesAutoresizingMaskIntoConstraints = false

        NSLayoutConstraint.activate([
            docView.widthAnchor.constraint(equalTo: scroll.contentView.widthAnchor),
            rowsStack.topAnchor.constraint(equalTo: docView.topAnchor, constant: 6),
            rowsStack.bottomAnchor.constraint(equalTo: docView.bottomAnchor, constant: -6),
            rowsStack.leadingAnchor.constraint(equalTo: docView.leadingAnchor, constant: 8),
            rowsStack.trailingAnchor.constraint(equalTo: docView.trailingAnchor, constant: -8)
        ])

        emptyHintLabel = NSTextField(labelWithString: "")
        emptyHintLabel.font = NSFont.systemFont(ofSize: 12, weight: .regular)
        emptyHintLabel.textColor = NSColor(white: 0.68, alpha: 0.85)
        emptyHintLabel.alignment = .center
        emptyHintLabel.isHidden = true
        emptyHintLabel.translatesAutoresizingMaskIntoConstraints = false

        let mainStack = NSStackView(views: [headerRow, card, pillsStack, scroll])
        mainStack.orientation = .vertical
        mainStack.alignment = .leading
        mainStack.spacing = 10
        mainStack.translatesAutoresizingMaskIntoConstraints = false

        content.addSubview(mainStack)
        content.addSubview(emptyHintLabel)

        NSLayoutConstraint.activate([
            mainStack.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            mainStack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -12),
            mainStack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            mainStack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),

            headerRow.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            card.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            pillsStack.widthAnchor.constraint(equalTo: mainStack.widthAnchor),
            scroll.widthAnchor.constraint(equalTo: mainStack.widthAnchor),

            emptyHintLabel.centerXAnchor.constraint(equalTo: content.centerXAnchor),
            emptyHintLabel.centerYAnchor.constraint(equalTo: content.centerYAnchor, constant: 40),
            emptyHintLabel.widthAnchor.constraint(equalTo: mainStack.widthAnchor, constant: -16)
        ])

        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: content.bounds)
            glass.style = .clear
            glass.cornerRadius = 18
            glass.tintColor = NSColor(calibratedWhite: 0.05, alpha: 0.44)
            glass.contentView = content
            panel.contentView = glass
        } else {
            let vfx = NSVisualEffectView(frame: content.bounds)
            vfx.material = .hudWindow
            vfx.blendingMode = .behindWindow
            vfx.state = .active
            vfx.wantsLayer = true
            vfx.layer?.cornerRadius = 18
            vfx.layer?.masksToBounds = true
            content.autoresizingMask = [.width, .height]
            vfx.addSubview(content)
            panel.contentView = vfx
        }
    }

    private func makeExposurePillView(label: String, value: String) -> NSView {
        let box = NSView()
        box.wantsLayer = true
        box.layer?.backgroundColor = NSColor(calibratedWhite: 0.0, alpha: 0.24).cgColor
        box.layer?.cornerRadius = 10
        box.layer?.borderWidth = 0.5
        box.layer?.borderColor = NSColor(white: 1.0, alpha: 0.10).cgColor
        box.translatesAutoresizingMaskIntoConstraints = false

        let valLbl = NSTextField(labelWithString: value)
        valLbl.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .semibold)
        valLbl.textColor = NSColor(white: 0.98, alpha: 1.0)
        valLbl.alignment = .center
        valLbl.lineBreakMode = .byTruncatingTail

        let capLbl = NSTextField(labelWithString: label)
        capLbl.font = NSFont.systemFont(ofSize: 9.5, weight: .medium)
        capLbl.textColor = NSColor(white: 0.68, alpha: 0.88)
        capLbl.alignment = .center

        let st = NSStackView(views: [valLbl, capLbl])
        st.orientation = .vertical
        st.alignment = .centerX
        st.spacing = 2
        st.translatesAutoresizingMaskIntoConstraints = false
        box.addSubview(st)

        NSLayoutConstraint.activate([
            st.topAnchor.constraint(equalTo: box.topAnchor, constant: 7),
            st.bottomAnchor.constraint(equalTo: box.bottomAnchor, constant: -6),
            st.leadingAnchor.constraint(equalTo: box.leadingAnchor, constant: 4),
            st.trailingAnchor.constraint(equalTo: box.trailingAnchor, constant: -4)
        ])
        return box
    }

    private func makeDetailRowView(label: String, value: String) -> NSView {
        let row = NSView()
        row.translatesAutoresizingMaskIntoConstraints = false

        let keyLbl = NSTextField(labelWithString: label)
        keyLbl.font = NSFont.systemFont(ofSize: 11.5, weight: .medium)
        keyLbl.textColor = NSColor(white: 0.72, alpha: 0.88)
        keyLbl.setContentCompressionResistancePriority(.required, for: .horizontal)
        keyLbl.setContentHuggingPriority(.required, for: .horizontal)

        let valLbl = NSTextField(labelWithString: value)
        valLbl.font = NSFont.monospacedDigitSystemFont(ofSize: 11.5, weight: .medium)
        valLbl.textColor = NSColor(white: 0.96, alpha: 0.98)
        valLbl.alignment = .right
        valLbl.lineBreakMode = .byTruncatingTail
        valLbl.isSelectable = false
        valLbl.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)

        let st = NSStackView(views: [keyLbl, valLbl])
        st.orientation = .horizontal
        st.alignment = .centerY
        st.spacing = 10
        st.translatesAutoresizingMaskIntoConstraints = false
        row.addSubview(st)

        NSLayoutConstraint.activate([
            row.widthAnchor.constraint(equalToConstant: 252),
            st.topAnchor.constraint(equalTo: row.topAnchor, constant: 5.5),
            st.bottomAnchor.constraint(equalTo: row.bottomAnchor, constant: -5.5),
            st.leadingAnchor.constraint(equalTo: row.leadingAnchor, constant: 4),
            st.trailingAnchor.constraint(equalTo: row.trailingAnchor, constant: -4)
        ])
        return row
    }

    private func makeHairlineDivider() -> NSView {
        let div = NSView()
        div.wantsLayer = true
        div.layer?.backgroundColor = NSColor(white: 1.0, alpha: 0.08).cgColor
        div.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            div.heightAnchor.constraint(equalToConstant: 0.5),
            div.widthAnchor.constraint(equalToConstant: 252)
        ])
        return div
    }

    private func clearStack(_ stack: NSStackView) {
        for v in stack.arrangedSubviews {
            stack.removeArrangedSubview(v)
            v.removeFromSuperview()
        }
    }

    @objc private func closeClicked(_ sender: Any?) {
        onRequestClose?()
    }
}

private final class FlippedDocumentView: NSView {
    override var isFlipped: Bool { true }
}
