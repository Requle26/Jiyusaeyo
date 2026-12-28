import AppKit
import CoreGraphics
import QuartzCore
import UniformTypeIdentifiers

private final class HoverView: NSView {
    var entered: (() -> Void)?
    private var tracking: NSTrackingArea?

    override func updateTrackingAreas() {
        super.updateTrackingAreas()
        if let tracking { removeTrackingArea(tracking) }
        let area = NSTrackingArea(
            rect: .zero, options: [.mouseEnteredAndExited, .activeAlways, .inVisibleRect],
            owner: self, userInfo: nil
        )
        addTrackingArea(area)
        tracking = area
    }

    override func mouseEntered(with event: NSEvent) { entered?() }
    override func mouseMoved(with event: NSEvent) { entered?() }
}

private final class PanelButton: NSButton {
    override func acceptsFirstMouse(for event: NSEvent?) -> Bool { true }
}

private final class EdgeNotchView: NSView {
    static let size = NSSize(width: 15, height: 140)
    private let silhouette = CAShapeLayer()

    override init(frame: NSRect) {
        super.init(frame: frame)
        wantsLayer = true
        silhouette.fillColor = NSColor.black.cgColor
        silhouette.path = outline(depth: 0)
        layer?.addSublayer(silhouette)
    }

    required init?(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    // Keep both tips tangent to the bezel as the center expands inward.
    private func outline(depth: CGFloat) -> CGPath {
        let path = CGMutablePath()
        func point(_ inset: CGFloat, _ height: CGFloat) -> CGPoint {
            CGPoint(x: Self.size.width - inset * depth, y: Self.size.height * height)
        }
        // Each row spans one sixth of the height. Matching first and second
        // derivatives keep the curve smooth through the crown and flat at both tips.
        let insets: [(CGFloat, CGFloat, CGFloat)] = [
            (0, 0, 0.12),
            (0.24, 0.48, 0.67),
            (0.86, 1, 1),
            (1, 0.86, 0.67),
            (0.48, 0.24, 0.12),
            (0, 0, 0)
        ]
        path.move(to: point(0, 0))
        for (index, controls) in insets.enumerated() {
            let start = CGFloat(index * 3)
            path.addCurve(to: point(controls.2, (start + 3) / 18),
                          control1: point(controls.0, (start + 1) / 18),
                          control2: point(controls.1, (start + 2) / 18))
        }
        path.closeSubpath()
        return path
    }

    func animate(expanding: Bool, duration: TimeInterval) {
        let animation = CABasicAnimation(keyPath: "path")
        animation.fromValue = silhouette.presentation()?.path ?? silhouette.path
        let target = outline(depth: expanding ? Self.size.width : 0)
        animation.toValue = target
        animation.duration = duration
        animation.timingFunction = expanding
            ? CAMediaTimingFunction(controlPoints: 0.22, 0.78, 0.28, 1)
            : CAMediaTimingFunction(name: .easeInEaseOut)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        silhouette.path = target
        silhouette.add(animation, forKey: "notch")
        CATransaction.commit()
    }

    func reset() {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        silhouette.removeAllAnimations()
        silhouette.path = outline(depth: 0)
        CATransaction.commit()
    }
}

private final class SizeSlider: NSStackView {
    private let slider = NSSlider(value: 50, minValue: 1, maxValue: 100, target: nil, action: nil)
    private let valueLabel = NSTextField(labelWithString: "")
    var changed: ((Int) -> Void)?

    init(percent: Int) {
        super.init(frame: .zero)
        orientation = .horizontal
        alignment = .centerY
        spacing = 10
        let title = "최대 표시 크기"
        addArrangedSubview(NSTextField(labelWithString: title))
        slider.setAccessibilityLabel(title)
        slider.setAccessibilityHelp("100%는 사진이 화면에 들어가는 최대 크기입니다.")
        slider.isContinuous = true
        slider.target = self
        slider.action = #selector(sliderChanged)
        slider.widthAnchor.constraint(greaterThanOrEqualToConstant: 145).isActive = true
        addArrangedSubview(slider)
        valueLabel.font = .monospacedDigitSystemFont(ofSize: 12, weight: .medium)
        valueLabel.alignment = .right
        valueLabel.widthAnchor.constraint(equalToConstant: 40).isActive = true
        addArrangedSubview(valueLabel)
        display(percent)
    }

    required init(coder: NSCoder) { fatalError("init(coder:) is unavailable") }

    var percent: Int { Int(slider.doubleValue.rounded()) }

    func display(_ percent: Int) {
        slider.integerValue = percent
        valueLabel.stringValue = "\(percent)%"
        slider.setAccessibilityValueDescription(valueLabel.stringValue)
    }

    @objc private func sliderChanged() {
        let value = percent
        display(value)
        changed?(value)
    }
}

private final class EdgePhoto: NSObject, NSApplicationDelegate, NSTableViewDataSource, NSTableViewDelegate {
    private var store: PhotoStore?
    private var statusItem: NSStatusItem?
    private let table = NSTableView()
    private var manager: NSWindow?
    private let edge = NSPanel(
        contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
        backing: .buffered, defer: true
    )
    private var drawer: NSPanel?
    private lazy var lockPanel = makeLockPanel()
    private let lockButton = PanelButton()
    private var lockHoverArea: NSRect?
    private var lockRequested = false
    private var isPinned = false
    private var edgeTab: NSPanel?
    private var edgeTabSurface: EdgeNotchView?
    private var edgeTabTransition = 0
    private var followTimer: Timer?
    private var targetBottom: CGFloat = 0
    private var followPosition: CGFloat = 0
    private var lastFollowTime: CFTimeInterval = 0
    private let photoView = NSImageView()
    private var removeButton: NSButton?
    private let selectionKey = "SelectedPhotoID"
    private var isClosing = false
    private var transition = 0
    private var localPointerMonitor: Any?
    private var globalPointerMonitor: Any?
    private let photoHideDistance: CGFloat = 100
    private var sizeSlider: SizeSlider?
    private let sizePercentKey = "MaximumPhotoPercent"
    private var sizePercent = 50
    private var previewWork: DispatchWorkItem?
    private var previewRevision = 0
    private let previewQueue = DispatchQueue(label: "EdgePhoto.preview", qos: .userInitiated)
    private var edgeScreen: NSScreen?
    private var picker: NSOpenPanel?

    func applicationDidFinishLaunching(_ notification: Notification) {
        do {
            store = try PhotoStore()
        } catch PhotoStoreError.alreadyOpen {
            NSApp.terminate(nil)
            return
        } catch {
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert(error: error)
            alert.messageText = "이미지 보관함을 열 수 없어요"
            alert.runModal()
            NSApp.terminate(nil)
            return
        }

        let item = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        item.button?.image = NSImage(systemSymbolName: "photo.on.rectangle", accessibilityDescription: "EdgePhoto")
        let menu = NSMenu()
        menu.addItem(withTitle: "이미지 관리…", action: #selector(openManager), keyEquivalent: "")
        menu.addItem(.separator())
        menu.addItem(withTitle: "EdgePhoto 종료", action: #selector(quit), keyEquivalent: "q")
        for entry in menu.items { entry.target = self }
        item.menu = menu
        statusItem = item

        let mainMenu = NSMenu()
        let windowItem = NSMenuItem()
        let windowMenu = NSMenu(title: "윈도우")
        windowMenu.addItem(withTitle: "닫기", action: #selector(NSWindow.performClose(_:)), keyEquivalent: "w")
        windowItem.submenu = windowMenu
        mainMenu.addItem(windowItem)
        NSApp.mainMenu = mainMenu

        let strip = HoverView()
        strip.entered = { [weak self] in self?.revealEdgeTab(at: NSEvent.mouseLocation.y) }
        configure(edge)
        edge.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 2)
        edge.backgroundColor = NSColor.black.withAlphaComponent(0.025)
        edge.acceptsMouseMovedEvents = true
        edge.contentView = strip
        placeEdge()
        sizePercent = loadSizePercent()
        restoreSelection()
        NotificationCenter.default.addObserver(
            self, selector: #selector(displaysChanged),
            name: NSApplication.didChangeScreenParametersNotification, object: nil
        )
        if store?.photos.isEmpty == true { openManager() }
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        openManager()
        return false
    }

    private func configure(_ panel: NSPanel) {
        panel.isReleasedWhenClosed = false
        panel.hidesOnDeactivate = false
        panel.isOpaque = false
        panel.hasShadow = false
        panel.animationBehavior = .none
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary, .ignoresCycle]
        panel.isExcludedFromWindowsMenu = true
    }

    @objc private func displaysChanged() {
        hideDrawer()
        placeEdge()
    }

    private func placeEdge() {
        edgeScreen = NSScreen.screens.first { screen in
            let key = NSDeviceDescriptionKey("NSScreenNumber")
            guard let number = screen.deviceDescription[key] as? NSNumber else { return false }
            return CGDisplayIsBuiltin(number.uint32Value) != 0
        } ?? NSScreen.main
        guard let screen = edgeScreen, selectedPhoto != nil else {
            edge.orderOut(nil)
            return
        }
        let visible = screen.visibleFrame
        let bounds = screen.frame
        edge.setFrame(
            NSRect(x: bounds.maxX - 1, y: visible.minY, width: 1, height: visible.height),
            display: true
        )
        edge.orderFrontRegardless()
    }

    private func makeDrawer() -> NSPanel {
        let panel = NSPanel(
            contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: true
        )
        configure(panel)
        panel.title = "EdgePhoto · 이미지 패널"
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 1)
        panel.backgroundColor = .clear

        panel.ignoresMouseEvents = true
        let view = NSView()
        panel.contentView = view

        photoView.frame = view.bounds
        photoView.autoresizingMask = [.width, .height]
        photoView.imageScaling = .scaleProportionallyUpOrDown
        photoView.wantsLayer = true
        photoView.layer?.masksToBounds = true
        photoView.setAccessibilityLabel("선택한 이미지")
        view.addSubview(photoView)
        return panel
    }

    // Only the lock intercepts clicks. The rest of the photo stays click-through.
    private func makeLockPanel() -> NSPanel {
        let panel = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 28, height: 28),
                            styleMask: [.borderless, .nonactivatingPanel], backing: .buffered, defer: true)
        configure(panel)
        panel.title = "EdgePhoto · 사진 고정"
        panel.backgroundColor = .clear
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 3)
        lockButton.target = self
        lockButton.action = #selector(togglePin)
        lockButton.isBordered = false
        lockButton.imagePosition = .imageOnly
        lockButton.wantsLayer = true
        lockButton.layer?.cornerRadius = 14
        panel.contentView = lockButton
        return panel
    }

    private func updatePinIcon() {
        let title = isPinned ? "사진 고정 해제" : "사진 고정"
        let symbol = isPinned ? "lock.fill" : "lock.open.fill"
        lockButton.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)?
            .withSymbolConfiguration(.init(pointSize: 13, weight: .medium))
        lockButton.contentTintColor = isPinned ? .black : .white
        lockButton.layer?.backgroundColor = (isPinned ? NSColor.white : NSColor.black)
            .withAlphaComponent(isPinned ? 0.92 : 0.64).cgColor
        lockButton.setAccessibilityLabel(title)
        lockButton.toolTip = title
    }

    @objc private func togglePin() {
        guard drawer?.isVisible == true, !isClosing else { return }
        isPinned.toggle()
        updatePinIcon()
    }

    private func updateLockVisibility(at pointer: NSPoint) {
        let shouldShow = lockHoverArea?.contains(pointer) == true
        guard shouldShow != lockRequested else { return }
        lockRequested = shouldShow
        lockPanel.ignoresMouseEvents = !shouldShow
        if shouldShow && !lockPanel.isVisible {
            lockPanel.alphaValue = 0
            lockPanel.orderFrontRegardless()
        }
        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.15
            context.timingFunction = CAMediaTimingFunction(name: .easeInEaseOut)
            lockPanel.animator().alphaValue = shouldShow ? 1 : 0
        } completionHandler: { [weak self] in
            guard let self, !shouldShow, !self.lockRequested else { return }
            self.lockPanel.orderOut(nil)
        }
    }

    private func makeEdgeTab() -> NSPanel {
        let panel = NSPanel(
            contentRect: .zero, styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered, defer: true
        )
        configure(panel)
        panel.title = "EdgePhoto · 사진 탭"
        panel.level = NSWindow.Level(rawValue: NSWindow.Level.floating.rawValue + 3)
        panel.backgroundColor = .clear

        let content = NSView()
        panel.contentView = content
        let surface = EdgeNotchView(frame: content.bounds)
        surface.autoresizingMask = [.width, .height]
        content.addSubview(surface)
        edgeTabSurface = surface

        let button = PanelButton(title: "", target: self, action: #selector(openDrawerFromTab))
        button.isBordered = false
        button.toolTip = "사진 열기"
        button.setAccessibilityLabel("사진 열기")
        button.frame = surface.bounds
        button.autoresizingMask = [.width, .height]
        surface.addSubview(button)
        return panel
    }

    private func revealEdgeTab(at cursorY: CGFloat) {
        guard edge.frame.contains(NSEvent.mouseLocation), let screen = edgeScreen,
              selectedPhoto != nil, drawer?.isVisible != true else { return }
        if edgeTab == nil { edgeTab = makeEdgeTab() }
        guard let edgeTab, let surface = edgeTabSurface, previewWork == nil else { return }
        let visible = screen.visibleFrame
        let height = EdgeNotchView.size.height
        let width = EdgeNotchView.size.width
        let bottom = min(max(cursorY - height / 2, visible.minY), visible.maxY - height)
        let frame = NSRect(x: screen.frame.maxX - width, y: bottom, width: width, height: height)
        let wasVisible = edgeTab.isVisible
        if !wasVisible {
            edgeTab.setFrame(frame, display: true)
            surface.reset()
            edgeTab.orderFrontRegardless()
        } else {
            followCursor(to: bottom, on: screen)
            if !edgeTab.ignoresMouseEvents { return }
        }
        edgeTabTransition += 1
        edgeTab.ignoresMouseEvents = false
        startPointerMonitoring()
        let duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0.10 : 0.23
        surface.animate(expanding: true, duration: duration)
    }

    private func followCursor(to bottom: CGFloat, on screen: NSScreen) {
        targetBottom = bottom
        guard followTimer == nil, let edgeTab, abs(edgeTab.frame.minY - bottom) >= 0.5 else { return }
        followPosition = edgeTab.frame.minY
        lastFollowTime = CACurrentMediaTime()
        let rate = min(120, max(60, screen.maximumFramesPerSecond))
        let timer = Timer(timeInterval: 1 / Double(rate), repeats: true) { [weak self] _ in
            self?.advanceNotch()
        }
        followTimer = timer
        RunLoop.main.add(timer, forMode: .common)
    }

    private func advanceNotch() {
        guard let edgeTab, edgeTab.isVisible, !edgeTab.ignoresMouseEvents else {
            stopFollowing()
            return
        }
        let now = CACurrentMediaTime()
        let fraction = 1 - exp(-(now - lastFollowTime) / 0.038)
        lastFollowTime = now
        followPosition += (targetBottom - followPosition) * fraction
        let settled = abs(targetBottom - followPosition) < 0.5
        let next = settled ? targetBottom : followPosition
        edgeTab.setFrameOrigin(NSPoint(x: edgeTab.frame.minX, y: next))
        if settled { stopFollowing() }
    }

    private func stopFollowing() {
        followTimer?.invalidate()
        followTimer = nil
    }

    private func retractEdgeTab() {
        stopFollowing()
        guard let edgeTab, edgeTab.isVisible, !edgeTab.ignoresMouseEvents,
              let surface = edgeTabSurface else { return }
        edgeTab.ignoresMouseEvents = true
        edgeTabTransition += 1
        let animation = edgeTabTransition
        let duration = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion ? 0.08 : 0.16
        surface.animate(expanding: false, duration: duration)
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak self] in
            guard let self, self.edgeTabTransition == animation else { return }
            self.edgeTab?.orderOut(nil)
        }
    }

    private func button(_ title: String, action: Selector) -> NSButton {
        let button = PanelButton(title: title, target: self, action: action)
        button.bezelStyle = .rounded
        return button
    }

    private var selectedPhoto: Photo? {
        let id = UserDefaults.standard.string(forKey: selectionKey)
        let photos = store?.photos ?? []
        return photos.first { $0.id.uuidString == id } ?? photos.first
    }

    private func restoreSelection() {
        guard let photo = selectedPhoto, let row = store?.photos.firstIndex(of: photo) else {
            UserDefaults.standard.removeObject(forKey: selectionKey)
            table.deselectAll(nil)
            removeButton?.isEnabled = false
            edge.orderOut(nil)
            return
        }
        UserDefaults.standard.set(photo.id.uuidString, forKey: selectionKey)
        if row < table.numberOfRows {
            table.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: false)
        }
        removeButton?.isEnabled = true
        if !edge.isVisible { placeEdge() }
    }

    private func loadSizePercent() -> Int {
        let defaults = UserDefaults.standard
        if let percent = defaults.object(forKey: sizePercentKey) as? Int {
            return min(100, max(1, percent))
        }

        guard let store, let photo = selectedPhoto, let visible = edgeScreen?.visibleFrame,
              let original = PhotoStore.imageSize(at: store.url(for: photo)) else { return 50 }
        let oldWidth = defaults.object(forKey: "MaximumPhotoWidth") as? Int ?? 560
        let oldHeight = defaults.object(forKey: "MaximumPhotoHeight") as? Int ?? 720
        let oldScale = min(min(CGFloat(oldWidth), visible.width) / original.width,
                           min(CGFloat(oldHeight), visible.height) / original.height)
        let screenScale = min(visible.width / original.width, visible.height / original.height)
        let percent = Int((100 * oldScale / screenScale).rounded())
        let migrated = min(100, max(1, percent))
        defaults.set(migrated, forKey: sizePercentKey)
        return migrated
    }

    @objc private func openDrawerFromTab() {
        stopFollowing()
        guard let edgeTab, edgeTab.isVisible, !edgeTab.ignoresMouseEvents, drawer?.isVisible != true else { return }
        guard previewWork == nil, let screen = edgeScreen, let store, let photo = selectedPhoto else { return }
        let visible = screen.visibleFrame
        let scale = screen.backingScaleFactor
        let fraction = CGFloat(sizePercent) / 100
        let pixels = CGSize(width: visible.width * scale * fraction,
                            height: visible.height * scale * fraction)
        let url = store.url(for: photo)
        let revision = previewRevision
        let centerY = edgeTab.frame.midY
        retractEdgeTab()
        let work = DispatchWorkItem { [weak self] in
            let preview = autoreleasepool { PhotoStore.preview(at: url, fitting: pixels) }
            DispatchQueue.main.async { [weak self] in
                guard let self, self.previewRevision == revision else { return }
                self.previewWork = nil
                guard let preview else {
                    self.stopPointerMonitoring()
                    return
                }
                self.present(preview.image, pixelSize: preview.size, near: centerY, on: screen)
            }
        }
        previewWork = work
        previewQueue.async(execute: work)
    }

    private func startPointerMonitoring() {
        guard localPointerMonitor == nil else { return }
        let events: NSEvent.EventTypeMask = [.mouseMoved, .leftMouseDragged, .rightMouseDragged, .otherMouseDragged]
        localPointerMonitor = NSEvent.addLocalMonitorForEvents(matching: events) { [weak self] event in
            self?.pointerMoved()
            return event
        }
        globalPointerMonitor = NSEvent.addGlobalMonitorForEvents(matching: events) { [weak self] _ in
            self?.pointerMoved()
        }
    }

    private func stopPointerMonitoring() {
        if let localPointerMonitor { NSEvent.removeMonitor(localPointerMonitor) }
        if let globalPointerMonitor { NSEvent.removeMonitor(globalPointerMonitor) }
        localPointerMonitor = nil
        globalPointerMonitor = nil
    }

    private func pointerMoved() {
        guard let screen = edgeScreen else { return }
        let pointer = NSEvent.mouseLocation
        updateLockVisibility(at: pointer)
        if isPinned { return }
        if previewWork == nil && drawer?.isVisible != true {
            if edge.frame.contains(pointer) {
                revealEdgeTab(at: pointer.y)
            } else {
                stopPointerMonitoring()
                retractEdgeTab()
            }
            return
        }
        if screen.frame.contains(pointer), screen.frame.maxX - pointer.x <= photoHideDistance { return }
        stopPointerMonitoring()
        if drawer?.isVisible == true, !isClosing {
            animatePhoto(showing: false)
        } else {
            cancelPreview()
        }
    }

    private func present(_ preview: CGImage, pixelSize: CGSize, near cursorY: CGFloat, on screen: NSScreen) {
        if drawer == nil { drawer = makeDrawer() }
        guard let drawer, let layer = photoView.layer else { return }
        let scale = screen.backingScaleFactor
        let size = CGSize(width: pixelSize.width / scale, height: pixelSize.height / scale)
        let visible = screen.visibleFrame
        let bottom = min(max(cursorY - size.height / 2, visible.minY), visible.maxY - size.height)
        drawer.setFrame(NSRect(x: screen.frame.maxX - size.width, y: bottom,
                              width: size.width, height: size.height), display: false)
        photoView.image = NSImage(cgImage: preview, size: size)
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.cornerRadius = min(16, size.width / 2, size.height / 2)
        CATransaction.commit()
        setOffset(size.width, on: layer)
        drawer.orderFrontRegardless()
        animatePhoto(showing: true)
    }

    private func setOffset(_ offset: CGFloat, on layer: CALayer) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        layer.transform = CATransform3DMakeTranslation(offset, 0, 0)
        CATransaction.commit()
    }

    private func slide(_ layer: CALayer, from initialOffset: CGFloat? = nil, to offset: CGFloat,
                       duration: TimeInterval, timing: CAMediaTimingFunction) {
        let start = initialOffset.map { CATransform3DMakeTranslation($0, 0, 0) }
            ?? (layer.presentation() ?? layer).transform
        setOffset(offset, on: layer)
        let animation = CABasicAnimation(keyPath: "transform")
        animation.duration = duration
        animation.fromValue = NSValue(caTransform3D: start)
        animation.toValue = NSValue(caTransform3D: layer.transform)
        animation.timingFunction = timing
        layer.add(animation, forKey: "edgeTransition")
    }

    private func animatePhoto(showing: Bool) {
        guard let drawer, let layer = photoView.layer else { return }
        transition += 1
        isClosing = !showing

        let reducedMotion = NSWorkspace.shared.accessibilityDisplayShouldReduceMotion
        let duration: TimeInterval = reducedMotion ? 0.12 : (showing ? 0.29 : 0.20)
        let timing = showing
            ? CAMediaTimingFunction(controlPoints: 0.18, 0.75, 0.25, 1)
            : CAMediaTimingFunction(name: .easeInEaseOut)
        slide(layer, from: showing ? drawer.frame.width : nil, to: showing ? 0 : drawer.frame.width,
              duration: duration, timing: timing)

        let animation = transition
        if showing {
            DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak self] in
                guard let self, self.transition == animation, let frame = self.drawer?.frame else { return }
                let panel = self.lockPanel
                let inset = min(10, max(1, min(frame.width, frame.height) - panel.frame.width))
                let preferredY = max(frame.minY, frame.maxY - panel.frame.height - inset)
                let limit = self.edgeScreen?.visibleFrame.maxY ?? frame.maxY
                let bottom = min(preferredY, limit - panel.frame.height)
                panel.setFrameOrigin(NSPoint(x: frame.maxX - panel.frame.width - inset, y: bottom))
                self.updatePinIcon()
                self.lockHoverArea = panel.frame.insetBy(dx: -10, dy: -10).intersection(frame.union(panel.frame))
                self.updateLockVisibility(at: NSEvent.mouseLocation)
            }
            return
        }
        lockHoverArea = nil
        updateLockVisibility(at: NSEvent.mouseLocation)
        DispatchQueue.main.asyncAfter(deadline: .now() + duration) { [weak self] in
            guard let self, self.transition == animation else { return }
            self.clearDrawer()
            let pointer = NSEvent.mouseLocation
            if self.edge.frame.contains(pointer) { self.revealEdgeTab(at: pointer.y) }
        }
    }

    private func cancelPreview() {
        previewRevision += 1
        previewWork?.cancel()
        previewWork = nil
    }

    private func hideDrawer() {
        stopFollowing()
        stopPointerMonitoring()
        edgeTabTransition += 1
        edgeTab?.orderOut(nil)
        edgeTabSurface?.reset()
        clearDrawer()
    }

    private func clearDrawer() {
        lockHoverArea = nil
        lockRequested = false
        if drawer != nil { lockPanel.orderOut(nil) }
        isPinned = false
        cancelPreview()
        transition += 1
        isClosing = false
        drawer?.orderOut(nil)
        photoView.layer?.removeAllAnimations()
        photoView.image = nil
    }

    @objc private func openManager() {
        hideDrawer()
        if manager == nil { manager = makeManager() }
        NSApp.activate(ignoringOtherApps: true)
        manager?.makeKeyAndOrderFront(nil)
    }

    private func makeManager() -> NSWindow {
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 480, height: 350),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered, defer: false
        )
        window.title = "EdgePhoto · 이미지 관리"
        window.minSize = NSSize(width: 400, height: 270)
        window.isReleasedWhenClosed = false
        window.center()
        window.setFrameAutosaveName("EdgePhotoManager")

        let help = NSTextField(wrappingLabelWithString: "사진을 선택한 뒤, 화면 오른쪽 끝에 나타나는 탭을 클릭하세요.")
        help.textColor = .secondaryLabelColor
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name"))
        column.title = "등록된 이미지"
        column.resizingMask = .autoresizingMask
        table.addTableColumn(column)
        table.columnAutoresizingStyle = .firstColumnOnlyAutoresizingStyle
        table.usesAlternatingRowBackgroundColors = true
        table.rowHeight = 24
        table.dataSource = self
        table.delegate = self
        table.setAccessibilityLabel("등록된 이미지")

        let scroll = NSScrollView()
        scroll.documentView = table
        scroll.hasVerticalScroller = true
        scroll.borderType = .bezelBorder
        let add = button("이미지 추가…", action: #selector(addPhotos))
        let remove = button("선택 이미지 제거", action: #selector(removePhoto))
        remove.isEnabled = false
        removeButton = remove

        let controls = NSStackView(views: [add, remove])
        controls.orientation = .horizontal
        controls.spacing = 8
        let slider = SizeSlider(percent: sizePercent)
        slider.changed = { [weak self] percent in self?.saveSize(percent) }
        sizeSlider = slider
        let content = NSView()
        let stack = NSStackView(views: [help, scroll, controls, slider])
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 12
        stack.translatesAutoresizingMaskIntoConstraints = false
        content.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: content.leadingAnchor, constant: 18),
            stack.trailingAnchor.constraint(equalTo: content.trailingAnchor, constant: -18),
            stack.topAnchor.constraint(equalTo: content.topAnchor, constant: 18),
            stack.bottomAnchor.constraint(equalTo: content.bottomAnchor, constant: -18),
            help.widthAnchor.constraint(equalTo: stack.widthAnchor),
            slider.widthAnchor.constraint(equalTo: stack.widthAnchor),
            scroll.widthAnchor.constraint(equalTo: stack.widthAnchor),
            scroll.heightAnchor.constraint(greaterThanOrEqualToConstant: 100)
        ])
        window.contentView = content
        restoreSelection()
        return window
    }

    func numberOfRows(in tableView: NSTableView) -> Int { store?.photos.count ?? 0 }

    func tableView(_ tableView: NSTableView, viewFor column: NSTableColumn?, row: Int) -> NSView? {
        guard let photo = store?.photos[row] else { return nil }
        let label = NSTextField(labelWithString: photo.name)
        label.lineBreakMode = .byTruncatingMiddle
        return label
    }

    func tableViewSelectionDidChange(_ notification: Notification) {
        guard let photos = store?.photos, photos.indices.contains(table.selectedRow) else {
            removeButton?.isEnabled = false
            return
        }
        let photo = photos[table.selectedRow]
        UserDefaults.standard.set(photo.id.uuidString, forKey: selectionKey)
        removeButton?.isEnabled = true
        hideDrawer()
    }

    private func saveSize(_ percent: Int) {
        guard sizePercent != percent else { return }
        sizePercent = percent
        UserDefaults.standard.set(percent, forKey: sizePercentKey)
        sizeSlider?.display(percent)
        hideDrawer()
    }

    @objc private func addPhotos() {
        guard let manager, let store, picker == nil else { return }
        let picker = NSOpenPanel()
        picker.title = "추가할 이미지 선택"
        picker.prompt = "추가"
        picker.allowedContentTypes = [.image]
        picker.allowsMultipleSelection = true
        let slider = SizeSlider(percent: sizePercent)
        slider.frame.size = slider.fittingSize
        picker.accessoryView = slider
        picker.isAccessoryViewDisclosed = true
        self.picker = picker
        picker.beginSheetModal(for: manager) { [weak self] result in
            guard let self else { return }
            self.picker = nil
            guard result == .OK else { return }
            self.saveSize(slider.percent)
            var failures: [String] = []
            for url in picker.urls {
                do { try store.add(url) }
                catch { failures.append(url.lastPathComponent) }
            }
            self.table.reloadData()
            self.restoreSelection()
            if !failures.isEmpty {
                self.showError("일부 이미지를 추가할 수 없어요", details: failures.joined(separator: "\n"))
            }
        }
    }

    @objc private func removePhoto() {
        guard let store, store.photos.indices.contains(table.selectedRow) else { return }
        do {
            try store.remove(store.photos[table.selectedRow])
            table.reloadData()
            hideDrawer()
            restoreSelection()
        } catch {
            showError("이미지를 제거할 수 없어요", details: error.localizedDescription)
        }
    }

    private func showError(_ title: String, details: String) {
        guard let manager else { return }
        let alert = NSAlert()
        alert.messageText = title
        alert.informativeText = details
        alert.beginSheetModal(for: manager)
    }

    @objc private func quit() { NSApp.terminate(nil) }
}

let app = NSApplication.shared
private let delegate = EdgePhoto()
app.delegate = delegate
app.setActivationPolicy(.accessory)
app.run()
