import AppKit

enum BrowserViewMode: String {
    case list
    case grid
}

// MARK: - Grid Thumbnail Item (NSCollectionViewItem)
private final class PhotoGridItem: NSCollectionViewItem {
    static let identifier = NSUserInterfaceItemIdentifier("PhotoGridItem")

    private var cardView: NSView!
    private var thumbView: NSImageView!
    private var nameLabel: NSTextField!
    var representedURL: URL?

    override func loadView() {
        let root = NSView(frame: NSRect(x: 0, y: 0, width: 100, height: 92))
        root.wantsLayer = true
        root.layer?.cornerRadius = 8
        root.layer?.masksToBounds = true
        root.layer?.borderWidth = 1.5
        root.layer?.borderColor = NSColor.clear.cgColor
        root.layer?.backgroundColor = NSColor(white: 1.0, alpha: 0.04).cgColor

        let iv = NSImageView()
        iv.imageScaling = .scaleProportionallyUpOrDown
        iv.wantsLayer = true
        iv.layer?.cornerRadius = 6
        iv.layer?.masksToBounds = true
        iv.layer?.backgroundColor = NSColor(white: 0.05, alpha: 0.65).cgColor
        iv.translatesAutoresizingMaskIntoConstraints = false

        let lbl = NSTextField(labelWithString: "")
        lbl.font = NSFont.monospacedDigitSystemFont(ofSize: 10, weight: .medium)
        lbl.textColor = NSColor(white: 0.90, alpha: 0.92)
        lbl.alignment = .center
        lbl.lineBreakMode = .byTruncatingMiddle
        lbl.translatesAutoresizingMaskIntoConstraints = false

        root.addSubview(iv)
        root.addSubview(lbl)

        NSLayoutConstraint.activate([
            iv.topAnchor.constraint(equalTo: root.topAnchor, constant: 4),
            iv.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 4),
            iv.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -4),
            iv.bottomAnchor.constraint(equalTo: lbl.topAnchor, constant: -3),

            lbl.leadingAnchor.constraint(equalTo: root.leadingAnchor, constant: 4),
            lbl.trailingAnchor.constraint(equalTo: root.trailingAnchor, constant: -4),
            lbl.bottomAnchor.constraint(equalTo: root.bottomAnchor, constant: -4),
            lbl.heightAnchor.constraint(equalToConstant: 14)
        ])

        self.cardView = root
        self.thumbView = iv
        self.nameLabel = lbl
        self.view = root
    }

    func configure(url: URL, thumbnail: NSImage?, isSelectedItem: Bool) {
        representedURL = url
        nameLabel.stringValue = url.lastPathComponent
        thumbView.image = thumbnail
        applySelectionHighlight(isSelectedItem)
    }

    func updateThumbnailIfMatching(url: URL, image: NSImage?) {
        guard representedURL == url else { return }
        thumbView.image = image
    }

    func applySelectionHighlight(_ selected: Bool) {
        cardView.layer?.borderColor = selected
            ? NSColor(calibratedRed: 0.36, green: 0.78, blue: 1.0, alpha: 0.95).cgColor
            : NSColor.clear.cgColor
        cardView.layer?.backgroundColor = selected
            ? NSColor(calibratedRed: 0.20, green: 0.56, blue: 0.98, alpha: 0.22).cgColor
            : NSColor(white: 1.0, alpha: 0.04).cgColor
    }
}

// MARK: - Key-Forwarding NSPanel so ←/→/H/E/Tab always work even after clicking inside the browser drawer
private final class KeyForwardingBrowserPanel: NSPanel {
    var onForwardedKeyDown: ((NSEvent) -> Bool)?

    override func sendEvent(_ event: NSEvent) {
        if event.type == .keyDown, let handler = onForwardedKeyDown, handler(event) {
            return
        }
        super.sendEvent(event)
    }
}

// MARK: - Detached Liquid Glass SD Card & Folder Browser Drawer
@MainActor
final class BrowserDrawerController: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSCollectionViewDataSource, NSCollectionViewDelegate {
    private static let viewModeDefaultsKey = "RawHDRViewer.LockedBrowserViewMode"
    private static let sortNewestDefaultsKey = "RawHDRViewer.FolderSortNewestFirst"

    private let panel: KeyForwardingBrowserPanel
    private let thumbLoader = EmbeddedThumbnailLoader()

    // UI Controls
    private var sourcePopup: NSPopUpButton!
    private var ejectButton: NSButton!
    private var sortOrderButton: NSButton!
    private var viewModeSegment: NSSegmentedControl!
    private var folderStatusLabel: NSTextField!

    private var folderTableView: NSTableView!
    private var folderScrollView: NSScrollView!

    private var photoListTableView: NSTableView!
    private var photoListScrollView: NSScrollView!

    private var photoGridView: NSCollectionView!
    private var photoGridScrollView: NSScrollView!

    // Data Model
    private var sources: [MediaSource] = []
    private var activeSourceIndex: Int = -1
    private var folders: [PhotoFolderItem] = []
    private var activeFolderURL: URL?
    private var photos: [URL] = []
    private var activePhotoIndex: Int = -1

    private(set) var viewMode: BrowserViewMode {
        didSet {
            UserDefaults.standard.set(viewMode.rawValue, forKey: Self.viewModeDefaultsKey)
            applyLockedViewModeUI()
        }
    }

    private(set) var sortNewestFirst: Bool {
        didSet {
            UserDefaults.standard.set(sortNewestFirst, forKey: Self.sortNewestDefaultsKey)
            updateSortButtonAppearance()
        }
    }

    private var isDrawerOpen: Bool = false
    private var visibilityGeneration: UInt64 = 0

    var isVisible: Bool {
        isDrawerOpen
    }

    // Callbacks to AppDelegate
    var onSelectSource: ((MediaSource) -> Void)?
    var onRequestEjectVolume: ((URL) -> Void)?
    var onRequestSortToggle: ((Bool) -> Void)?
    var onSelectFolder: ((PhotoFolderItem) -> Void)?
    var onSelectPhotoIndex: ((Int) -> Void)?
    var onForwardedKeyEvent: ((NSEvent) -> Bool)?
    var onResolveRemoteMeta: ((URL) -> String?)?
    var onCachedRemoteThumbnail: ((URL) -> NSImage?)?
    var onLoadRemoteThumbnail: ((URL, @escaping @MainActor @Sendable (NSImage?) -> Void) -> Void)?

    private static let folderTableID = NSUserInterfaceItemIdentifier("FolderTable")
    private static let photoListTableID = NSUserInterfaceItemIdentifier("PhotoListTable")
    private static let folderCellID = NSUserInterfaceItemIdentifier("FolderCell")
    private static let photoRowCellID = NSUserInterfaceItemIdentifier("PhotoRowCell")

    override init() {
        let savedModeRaw = UserDefaults.standard.string(forKey: Self.viewModeDefaultsKey) ?? BrowserViewMode.grid.rawValue
        self.viewMode = BrowserViewMode(rawValue: savedModeRaw) ?? .grid
        if UserDefaults.standard.object(forKey: Self.sortNewestDefaultsKey) != nil {
            self.sortNewestFirst = UserDefaults.standard.bool(forKey: Self.sortNewestDefaultsKey)
        } else {
            self.sortNewestFirst = true // Default newest shoot date first for SD cards!
        }

        let p = KeyForwardingBrowserPanel(
            contentRect: NSRect(x: 0, y: 0, width: 348, height: 640),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        p.appearance = NSAppearance(named: .darkAqua)
        p.isOpaque = false
        p.backgroundColor = .clear
        // Disable legacy NSWindow border shadow so no dark 1px outline wraps the Liquid Glass edge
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
        applyLockedViewModeUI()
        updateSortButtonAppearance()
    }

    // MARK: - Window Attach / Reposition (Apple-grade Liquid Glass Slide & Fade)
    private func targetDrawerFrame(for parentWindow: NSWindow) -> NSRect {
        let winFrame = parentWindow.frame
        let isFullScreen = parentWindow.styleMask.contains(.fullScreen)
        let drawerWidth: CGFloat = (viewMode == .grid) ? 356.0 : 316.0
        let topOffset: CGFloat = isFullScreen ? 52.0 : 82.0
        let sideInset: CGFloat = 12.0
        let bottomInset: CGFloat = 12.0
        let h = max(260.0, winFrame.height - topOffset - bottomInset)
        let w = min(drawerWidth, max(260.0, winFrame.width * 0.42))

        return NSRect(
            x: round(winFrame.minX + sideInset),
            y: round(winFrame.minY + bottomInset),
            width: round(w),
            height: round(h)
        )
    }

    func show(attachedTo parentWindow: NSWindow, animated: Bool = true) {
        visibilityGeneration &+= 1
        let wasOpen = isDrawerOpen && panel.parent != nil && panel.isVisible
        isDrawerOpen = true

        let target = targetDrawerFrame(for: parentWindow)
        if panel.parent == nil {
            parentWindow.addChildWindow(panel, ordered: .above)
        }

        guard animated && !wasOpen else {
            panel.alphaValue = 1.0
            if panel.frame != target {
                panel.setFrame(target, display: true)
                updateGridItemSize()
            }
            panel.orderFront(nil)
            return
        }

        var startFrame = target
        startFrame.origin.x -= 26.0
        panel.alphaValue = 0.0
        panel.setFrame(startFrame, display: true)
        updateGridItemSize()
        panel.orderFront(nil)

        NSAnimationContext.runAnimationGroup { ctx in
            ctx.duration = 0.36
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
        endFrame.origin.x -= 22.0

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

    func reposition(relativeTo parentWindow: NSWindow, animated: Bool = false) {
        guard isDrawerOpen, panel.parent != nil else { return }
        let frame = targetDrawerFrame(for: parentWindow)
        guard panel.frame != frame else { return }

        if animated {
            NSAnimationContext.runAnimationGroup({ ctx in
                ctx.duration = 0.24
                ctx.timingFunction = CAMediaTimingFunction(controlPoints: 0.22, 1.0, 0.36, 1.0)
                ctx.allowsImplicitAnimation = true
                panel.animator().setFrame(frame, display: true)
            }, completionHandler: { [weak self] in
                Task { @MainActor in
                    self?.updateGridItemSize()
                }
            })
        } else {
            panel.setFrame(frame, display: true)
            updateGridItemSize()
        }
    }

    // MARK: - Data Updates
    func updateSources(_ newSources: [MediaSource], activeID: String?) {
        self.sources = newSources
        sourcePopup.removeAllItems()

        if newSources.isEmpty {
            sourcePopup.addItem(withTitle: "未检测到 SD 卡或移动硬盘")
            sourcePopup.isEnabled = false
            ejectButton.isHidden = true
            activeSourceIndex = -1
            return
        }

        sourcePopup.isEnabled = true
        for src in newSources {
            sourcePopup.addItem(withTitle: "\(src.badgePrefix)\(src.displayName)")
        }

        if let id = activeID, let idx = newSources.firstIndex(where: { $0.id == id }) {
            activeSourceIndex = idx
            sourcePopup.selectItem(at: idx)
            ejectButton.isHidden = !newSources[idx].isRemovableVolume
        } else {
            activeSourceIndex = 0
            sourcePopup.selectItem(at: 0)
            ejectButton.isHidden = !newSources[0].isRemovableVolume
        }
    }

    func setScanningState() {
        folderStatusLabel.stringValue = "正在扫描 RAW 目录…"
    }

    func updateFolders(_ newFolders: [PhotoFolderItem], activeURL: URL?) {
        self.folders = newFolders
        self.activeFolderURL = activeURL
        folderTableView.reloadData()

        let totalPhotos = newFolders.reduce(0) { $0 + $1.photoCount }
        folderStatusLabel.stringValue = newFolders.isEmpty
            ? "未找到含 RAW 的子目录"
            : "\(newFolders.count) 个目录 · 共 \(totalPhotos) 张"

        if let active = activeURL, let row = newFolders.firstIndex(where: { $0.url == active }) {
            folderTableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
            folderTableView.scrollRowToVisible(row)
        }
    }

    func updatePhotos(_ newPhotos: [URL], activeIndex: Int, folderChanged: Bool) {
        let sameList = !folderChanged && (newPhotos.count == photos.count) && (newPhotos.first == photos.first)
        self.photos = newPhotos
        self.activePhotoIndex = activeIndex

        if !sameList {
            thumbLoader.clearCache()
            photoListTableView.reloadData()
            photoGridView.reloadData()
        } else {
            updateSelectionHighlightOnly()
        }

        syncScrollToActivePhoto()
    }

    func updateActivePhotoIndex(_ newIndex: Int) {
        guard newIndex >= 0 && newIndex < photos.count else { return }
        self.activePhotoIndex = newIndex
        updateSelectionHighlightOnly()
        syncScrollToActivePhoto()
    }

    func currentFolders() -> [PhotoFolderItem] {
        folders
    }

    // MARK: - Build Native Liquid Glass Drawer UI
    private func buildUI() {
        let content = NSView(frame: NSRect(x: 0, y: 0, width: 356, height: 640))

        // 1) Top Source Picker Bar (SD Card / Active Root + Eject)
        sourcePopup = NSPopUpButton(frame: .zero, pullsDown: false)
        sourcePopup.controlSize = .small
        sourcePopup.font = NSFont.systemFont(ofSize: 11.5, weight: .semibold)
        sourcePopup.target = self
        sourcePopup.action = #selector(sourcePopupChanged(_:))
        sourcePopup.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        sourcePopup.translatesAutoresizingMaskIntoConstraints = false

        ejectButton = NSButton(image: NSImage(systemSymbolName: "eject.fill", accessibilityDescription: "安全推出外接介质")!, target: self, action: #selector(ejectClicked(_:)))
        ejectButton.bezelStyle = .rounded
        ejectButton.controlSize = .small
        ejectButton.toolTip = "安全推出当前 SD 卡或移动硬盘"
        ejectButton.isHidden = true

        let topBar = NSStackView(views: [sourcePopup, ejectButton])
        topBar.orientation = .horizontal
        topBar.alignment = .centerY
        topBar.spacing = 6
        topBar.translatesAutoresizingMaskIntoConstraints = false

        // 2) Folder Section Header + Sort Toggle
        let folderHeaderTitle = NSTextField(labelWithString: "拍摄目录")
        folderHeaderTitle.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        folderHeaderTitle.textColor = NSColor(white: 0.90, alpha: 0.92)

        folderStatusLabel = NSTextField(labelWithString: "")
        folderStatusLabel.font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
        folderStatusLabel.textColor = NSColor(white: 0.78, alpha: 0.86)

        sortOrderButton = NSButton(title: "最新优先", target: self, action: #selector(sortOrderClicked(_:)))
        sortOrderButton.bezelStyle = .inline
        sortOrderButton.font = NSFont.systemFont(ofSize: 10.5, weight: .medium)
        sortOrderButton.toolTip = "切换日期目录正序 / 倒序排列"

        let folderHeaderRow = NSStackView(views: [folderHeaderTitle, folderStatusLabel, NSView(), sortOrderButton])
        folderHeaderRow.orientation = .horizontal
        folderHeaderRow.alignment = .centerY
        folderHeaderRow.spacing = 6
        folderHeaderRow.translatesAutoresizingMaskIntoConstraints = false

        // 3) Compact Folder List (Upper Pane — Sony 11661226 -> 2026-12-26 + count)
        folderTableView = NSTableView()
        folderTableView.identifier = Self.folderTableID
        folderTableView.headerView = nil
        folderTableView.rowHeight = 30
        folderTableView.backgroundColor = .clear
        folderTableView.selectionHighlightStyle = .regular
        folderTableView.intercellSpacing = NSSize(width: 0, height: 2)
        folderTableView.dataSource = self
        folderTableView.delegate = self
        let fCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("fcol"))
        fCol.resizingMask = .autoresizingMask
        folderTableView.addTableColumn(fCol)

        folderScrollView = NSScrollView()
        folderScrollView.documentView = folderTableView
        folderScrollView.hasVerticalScroller = true
        folderScrollView.autohidesScrollers = true
        folderScrollView.drawsBackground = false
        folderScrollView.wantsLayer = true
        folderScrollView.layer?.cornerRadius = 14
        folderScrollView.layer?.cornerCurve = .continuous
        folderScrollView.layer?.backgroundColor = NSColor(white: 0.0, alpha: 0.14).cgColor
        folderScrollView.translatesAutoresizingMaskIntoConstraints = false

        // 4) Photo Section Header + User-Locked View Mode Toggle
        let photoHeaderTitle = NSTextField(labelWithString: "照片")
        photoHeaderTitle.font = NSFont.systemFont(ofSize: 11, weight: .semibold)
        photoHeaderTitle.textColor = NSColor(white: 0.90, alpha: 0.92)

        viewModeSegment = NSSegmentedControl(
            images: [
                NSImage(systemSymbolName: "list.bullet", accessibilityDescription: "列表视图")!,
                NSImage(systemSymbolName: "square.grid.3x3", accessibilityDescription: "网格缩略图")!
            ],
            trackingMode: .selectOne,
            target: self,
            action: #selector(viewModeChanged(_:))
        )
        viewModeSegment.controlSize = .small
        viewModeSegment.setToolTip("锁定列表视图", forSegment: 0)
        viewModeSegment.setToolTip("锁定网格缩略图视图", forSegment: 1)

        let photoHeaderRow = NSStackView(views: [photoHeaderTitle, NSView(), viewModeSegment])
        photoHeaderRow.orientation = .horizontal
        photoHeaderRow.alignment = .centerY
        photoHeaderRow.translatesAutoresizingMaskIntoConstraints = false

        // 5A) Photo List View (Fixed List Mode)
        photoListTableView = NSTableView()
        photoListTableView.identifier = Self.photoListTableID
        photoListTableView.headerView = nil
        photoListTableView.rowHeight = 46
        photoListTableView.backgroundColor = .clear
        photoListTableView.selectionHighlightStyle = .regular
        photoListTableView.intercellSpacing = NSSize(width: 0, height: 2)
        photoListTableView.dataSource = self
        photoListTableView.delegate = self
        let pCol = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("pcol"))
        pCol.resizingMask = .autoresizingMask
        photoListTableView.addTableColumn(pCol)

        photoListScrollView = NSScrollView()
        photoListScrollView.documentView = photoListTableView
        photoListScrollView.hasVerticalScroller = true
        photoListScrollView.autohidesScrollers = true
        photoListScrollView.drawsBackground = false
        photoListScrollView.wantsLayer = true
        photoListScrollView.layer?.cornerRadius = 14
        photoListScrollView.layer?.cornerCurve = .continuous
        photoListScrollView.layer?.backgroundColor = NSColor(white: 0.0, alpha: 0.14).cgColor
        photoListScrollView.translatesAutoresizingMaskIntoConstraints = false

        // 5B) Photo Grid View (Fixed Thumbnail Grid Mode)
        let flow = NSCollectionViewFlowLayout()
        flow.itemSize = NSSize(width: 102, height: 92)
        flow.minimumInteritemSpacing = 6
        flow.minimumLineSpacing = 6
        flow.sectionInset = NSEdgeInsets(top: 6, left: 6, bottom: 6, right: 6)

        photoGridView = NSCollectionView()
        photoGridView.collectionViewLayout = flow
        photoGridView.backgroundColors = [.clear]
        photoGridView.isSelectable = true
        photoGridView.allowsMultipleSelection = false
        photoGridView.register(PhotoGridItem.self, forItemWithIdentifier: PhotoGridItem.identifier)
        photoGridView.dataSource = self
        photoGridView.delegate = self

        photoGridScrollView = NSScrollView()
        photoGridScrollView.documentView = photoGridView
        photoGridScrollView.hasVerticalScroller = true
        photoGridScrollView.autohidesScrollers = true
        photoGridScrollView.drawsBackground = false
        photoGridScrollView.wantsLayer = true
        photoGridScrollView.layer?.cornerRadius = 14
        photoGridScrollView.layer?.cornerCurve = .continuous
        photoGridScrollView.layer?.backgroundColor = NSColor(white: 0.0, alpha: 0.14).cgColor
        photoGridScrollView.translatesAutoresizingMaskIntoConstraints = false

        let photoContainer = NSView()
        photoContainer.translatesAutoresizingMaskIntoConstraints = false
        photoContainer.addSubview(photoListScrollView)
        photoContainer.addSubview(photoGridScrollView)

        content.addSubview(topBar)
        content.addSubview(folderHeaderRow)
        content.addSubview(folderScrollView)
        content.addSubview(photoHeaderRow)
        content.addSubview(photoContainer)

        NSLayoutConstraint.activate([
            topBar.topAnchor.constraint(equalTo: content.topAnchor, constant: 12),
            topBar.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 12),
            topBar.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -12),

            folderHeaderRow.topAnchor.constraint(equalTo: topBar.bottomAnchor, constant: 10),
            folderHeaderRow.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            folderHeaderRow.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),

            folderScrollView.topAnchor.constraint(equalTo: folderHeaderRow.bottomAnchor, constant: 5),
            folderScrollView.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 10),
            folderScrollView.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -10),
            folderScrollView.heightAnchor.constraint(equalToConstant: 196),

            photoHeaderRow.topAnchor.constraint(equalTo: folderScrollView.bottomAnchor, constant: 10),
            photoHeaderRow.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 14),
            photoHeaderRow.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -14),

            photoContainer.topAnchor.constraint(equalTo: photoHeaderRow.bottomAnchor, constant: 5),
            photoContainer.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 10),
            photoContainer.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -10),
            photoContainer.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -10),

            photoListScrollView.topAnchor.constraint(equalTo: photoContainer.topAnchor),
            photoListScrollView.leadingAnchor.constraint(equalTo: photoContainer.leadingAnchor),
            photoListScrollView.trailingAnchor.constraint(equalTo: photoContainer.trailingAnchor),
            photoListScrollView.bottomAnchor.constraint(equalTo: photoContainer.bottomAnchor),

            photoGridScrollView.topAnchor.constraint(equalTo: photoContainer.topAnchor),
            photoGridScrollView.leadingAnchor.constraint(equalTo: photoContainer.leadingAnchor),
            photoGridScrollView.trailingAnchor.constraint(equalTo: photoContainer.trailingAnchor),
            photoGridScrollView.bottomAnchor.constraint(equalTo: photoContainer.bottomAnchor)
        ])

        // Native macOS 26/27 Liquid Glass Drawer Surface (Apple G2 continuous squircle, zero black outer rim)
        if #available(macOS 26.0, *) {
            let glass = NSGlassEffectView(frame: content.bounds)
            glass.style = .regular
            glass.cornerRadius = 24
            glass.wantsLayer = true
            glass.layer?.cornerCurve = .continuous
            glass.tintColor = NSColor(calibratedWhite: 0.05, alpha: 0.36)
            glass.contentView = content
            panel.contentView = glass
        } else {
            let vfx = NSVisualEffectView(frame: content.bounds)
            vfx.material = .hudWindow
            vfx.blendingMode = .behindWindow
            vfx.state = .active
            vfx.wantsLayer = true
            vfx.layer?.cornerRadius = 24
            vfx.layer?.cornerCurve = .continuous
            vfx.layer?.masksToBounds = true
            content.autoresizingMask = [.width, .height]
            vfx.addSubview(content)
            panel.contentView = vfx
        }
    }

    private func applyLockedViewModeUI() {
        viewModeSegment.selectedSegment = (viewMode == .list) ? 0 : 1
        photoListScrollView.isHidden = (viewMode != .list)
        photoGridScrollView.isHidden = (viewMode != .grid)
        if let parent = panel.parent {
            reposition(relativeTo: parent, animated: panel.isVisible)
        }
        updateGridItemSize()
        syncScrollToActivePhoto()
    }

    private func updateGridItemSize() {
        guard let flow = photoGridView.collectionViewLayout as? NSCollectionViewFlowLayout else { return }
        let availW = max(240.0, photoGridScrollView.bounds.width - 12.0 - 12.0)
        let cols: CGFloat = 3.0
        let spacing: CGFloat = 6.0
        let itemW = floor((availW - spacing * (cols - 1)) / cols)
        let itemH = round(itemW * 0.88)
        let newSize = NSSize(width: max(76, itemW), height: max(72, itemH))
        if flow.itemSize != newSize {
            flow.itemSize = newSize
            flow.invalidateLayout()
        }
    }

    private func updateSortButtonAppearance() {
        sortOrderButton.title = sortNewestFirst ? "最新优先 ↓" : "最早优先 ↑"
    }

    private func updateSelectionHighlightOnly() {
        if activePhotoIndex >= 0 && activePhotoIndex < photos.count {
            photoListTableView.selectRowIndexes(IndexSet(integer: activePhotoIndex), byExtendingSelection: false)
            photoGridView.deselectAll(nil)
            photoGridView.selectItems(at: [IndexPath(item: activePhotoIndex, section: 0)], scrollPosition: [])
            for item in photoGridView.visibleItems() {
                if let gridItem = item as? PhotoGridItem, let ip = photoGridView.indexPath(for: item) {
                    gridItem.applySelectionHighlight(ip.item == activePhotoIndex)
                }
            }
        }
    }

    private func syncScrollToActivePhoto() {
        guard activePhotoIndex >= 0 && activePhotoIndex < photos.count else { return }
        photoListTableView.selectRowIndexes(IndexSet(integer: activePhotoIndex), byExtendingSelection: false)
        photoListTableView.scrollRowToVisible(activePhotoIndex)

        let ip = IndexPath(item: activePhotoIndex, section: 0)
        photoGridView.selectItems(at: [ip], scrollPosition: [.nearestHorizontalEdge, .centeredVertically])
    }

    // MARK: - Control Actions
    @objc private func sourcePopupChanged(_ sender: NSPopUpButton) {
        let idx = sender.indexOfSelectedItem
        guard idx >= 0 && idx < sources.count else { return }
        activeSourceIndex = idx
        ejectButton.isHidden = !sources[idx].isRemovableVolume
        onSelectSource?(sources[idx])
    }

    @objc private func ejectClicked(_ sender: Any?) {
        guard activeSourceIndex >= 0 && activeSourceIndex < sources.count,
              let vol = sources[activeSourceIndex].ejectVolumeURL else { return }
        onRequestEjectVolume?(vol)
    }

    @objc private func sortOrderClicked(_ sender: Any?) {
        sortNewestFirst.toggle()
        onRequestSortToggle?(sortNewestFirst)
    }

    @objc private func viewModeChanged(_ sender: NSSegmentedControl) {
        viewMode = (sender.selectedSegment == 0) ? .list : .grid
    }

    // MARK: - NSTableViewDataSource & Delegate (Folders + Photo List)
    func numberOfRows(in tableView: NSTableView) -> Int {
        if tableView.identifier == Self.folderTableID {
            return folders.count
        }
        return photos.count
    }

    func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
        if tableView.identifier == Self.folderTableID {
            let item = folders[row]
            let cell = (tableView.makeView(withIdentifier: Self.folderCellID, owner: self) as? NSTableCellView) ?? makeFolderRowCell()
            if let title = cell.viewWithTag(1) as? NSTextField,
               let count = cell.viewWithTag(3) as? NSTextField {
                title.stringValue = item.displayTitle
                count.stringValue = "\(item.photoCount) 张"
            }
            cell.toolTip = item.subtitle.map { "\(item.displayTitle)\n\($0)" } ?? item.displayTitle
            return cell
        } else {
            let url = photos[row]
            let cell = (tableView.makeView(withIdentifier: Self.photoRowCellID, owner: self) as? NSTableCellView) ?? makePhotoListRowCell()
            if let iv = cell.viewWithTag(1) as? NSImageView,
               let nameLbl = cell.viewWithTag(2) as? NSTextField,
               let metaLbl = cell.viewWithTag(3) as? NSTextField {
                nameLbl.stringValue = url.lastPathComponent
                if url.scheme == "rawhdr-bridge" {
                    metaLbl.stringValue = onResolveRemoteMeta?(url) ?? url.pathExtension.uppercased()
                    iv.image = onCachedRemoteThumbnail?(url)
                    cell.objectValue = url
                    if iv.image == nil {
                        onLoadRemoteThumbnail?(url) { [weak cell, weak iv] img in
                            if let currentURL = cell?.objectValue as? URL, currentURL == url {
                                iv?.image = img
                            }
                        }
                    }
                } else {
                    let sizeBytes = (try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize) ?? 0
                    let sizeMB = Double(sizeBytes) / (1024.0 * 1024.0)
                    metaLbl.stringValue = sizeMB >= 0.1
                        ? String(format: "%@ · %.1f MB", url.pathExtension.uppercased(), sizeMB)
                        : url.pathExtension.uppercased()
                    iv.image = thumbLoader.cachedThumbnail(for: url)
                    cell.objectValue = url
                    if iv.image == nil {
                        thumbLoader.loadThumbnail(for: url, maxPixelSize: 160) { [weak cell, weak iv] loadedURL, img in
                            if let currentURL = cell?.objectValue as? URL, currentURL == loadedURL {
                                iv?.image = img
                            }
                        }
                    }
                }
            }
            return cell
        }
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard let tv = notification.object as? NSTableView else { return }
        let row = tv.selectedRow
        guard row >= 0 else { return }

        if tv.identifier == Self.folderTableID {
            guard row < folders.count else { return }
            let chosen = folders[row]
            if chosen.url != activeFolderURL {
                activeFolderURL = chosen.url
                onSelectFolder?(chosen)
            }
        } else if tv.identifier == Self.photoListTableID {
            guard row < photos.count, row != activePhotoIndex else { return }
            activePhotoIndex = row
            onSelectPhotoIndex?(row)
        }
    }

    private func makeFolderRowCell() -> NSTableCellView {
        let cell = NSTableCellView()
        cell.identifier = Self.folderCellID

        let icon = NSImageView(image: NSImage(systemSymbolName: "folder.fill", accessibilityDescription: nil)!)
        icon.contentTintColor = NSColor(calibratedRed: 0.42, green: 0.78, blue: 1.0, alpha: 0.92)
        icon.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            icon.widthAnchor.constraint(equalToConstant: 15),
            icon.heightAnchor.constraint(equalToConstant: 14)
        ])

        let title = NSTextField(labelWithString: "")
        title.tag = 1
        title.font = NSFont.monospacedDigitSystemFont(ofSize: 12.5, weight: .semibold)
        title.textColor = NSColor(white: 0.96, alpha: 1.0)
        title.lineBreakMode = .byTruncatingTail
        title.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
        title.setContentHuggingPriority(.defaultLow, for: .horizontal)

        let count = NSTextField(labelWithString: "")
        count.tag = 3
        count.font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .medium)
        count.textColor = NSColor(white: 0.76, alpha: 0.92)
        count.alignment = .right
        count.setContentCompressionResistancePriority(.required, for: .horizontal)
        count.setContentHuggingPriority(.required, for: .horizontal)

        let rowStack = NSStackView(views: [icon, title, count])
        rowStack.orientation = .horizontal
        rowStack.alignment = .centerY
        rowStack.spacing = 8
        rowStack.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(rowStack)

        NSLayoutConstraint.activate([
            rowStack.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 8),
            rowStack.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -8),
            rowStack.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
        ])
        return cell
    }

    private func makePhotoListRowCell() -> NSTableCellView {
        let cell = NSTableCellView()
        cell.identifier = Self.photoRowCellID

        let iv = NSImageView()
        iv.tag = 1
        iv.imageScaling = .scaleProportionallyUpOrDown
        iv.wantsLayer = true
        iv.layer?.cornerRadius = 5
        iv.layer?.masksToBounds = true
        iv.layer?.backgroundColor = NSColor(white: 0.06, alpha: 0.7).cgColor
        iv.translatesAutoresizingMaskIntoConstraints = false
        NSLayoutConstraint.activate([
            iv.widthAnchor.constraint(equalToConstant: 48),
            iv.heightAnchor.constraint(equalToConstant: 34)
        ])

        let name = NSTextField(labelWithString: "")
        name.tag = 2
        name.font = NSFont.monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        name.textColor = NSColor(white: 0.95, alpha: 1.0)
        name.lineBreakMode = .byTruncatingMiddle

        let meta = NSTextField(labelWithString: "")
        meta.tag = 3
        meta.font = NSFont.monospacedDigitSystemFont(ofSize: 10.5, weight: .regular)
        meta.textColor = NSColor(white: 0.60, alpha: 1.0)

        let vStack = NSStackView(views: [name, meta])
        vStack.orientation = .vertical
        vStack.alignment = .leading
        vStack.spacing = 1

        let hStack = NSStackView(views: [iv, vStack])
        hStack.orientation = .horizontal
        hStack.alignment = .centerY
        hStack.spacing = 8
        hStack.translatesAutoresizingMaskIntoConstraints = false
        cell.addSubview(hStack)

        NSLayoutConstraint.activate([
            hStack.leadingAnchor.constraint(equalTo: cell.leadingAnchor, constant: 6),
            hStack.trailingAnchor.constraint(equalTo: cell.trailingAnchor, constant: -8),
            hStack.centerYAnchor.constraint(equalTo: cell.centerYAnchor)
        ])
        return cell
    }

    // MARK: - NSCollectionViewDataSource & Delegate (Thumbnail Grid)
    func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int {
        photos.count
    }

    func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
        let item = collectionView.makeItem(withIdentifier: PhotoGridItem.identifier, for: indexPath) as! PhotoGridItem
        let url = photos[indexPath.item]
        if url.scheme == "rawhdr-bridge" {
            let cached = onCachedRemoteThumbnail?(url)
            item.configure(url: url, thumbnail: cached, isSelectedItem: indexPath.item == activePhotoIndex)
            if cached == nil {
                onLoadRemoteThumbnail?(url) { [weak item] img in
                    item?.updateThumbnailIfMatching(url: url, image: img)
                }
            }
        } else {
            let cached = thumbLoader.cachedThumbnail(for: url)
            item.configure(url: url, thumbnail: cached, isSelectedItem: indexPath.item == activePhotoIndex)
            if cached == nil {
                thumbLoader.loadThumbnail(for: url, maxPixelSize: 280) { [weak item] loadedURL, img in
                    item?.updateThumbnailIfMatching(url: loadedURL, image: img)
                }
            }
        }
        return item
    }

    func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) {
        guard let ip = indexPaths.first, ip.item >= 0 && ip.item < photos.count else { return }
        if ip.item != activePhotoIndex {
            activePhotoIndex = ip.item
            updateSelectionHighlightOnly()
            onSelectPhotoIndex?(ip.item)
        }
    }
}
