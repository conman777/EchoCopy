import AppKit
import SwiftUI

/// Displays a non-activating macOS-style floating screenshot preview in the
/// bottom-right corner right after a screenshot is copied to the clipboard.
/// Users can paste immediately (Cmd+V) while still getting drag-and-drop,
/// click-to-open in Preview, and auto-dismiss after ~5 seconds.
@MainActor
final class ScreenshotFloatingThumbnailController {
    static let shared = ScreenshotFloatingThumbnailController()
    static let preferenceKey = "ShowFloatingScreenshotPreview"

    static var isEnabled: Bool {
        guard UserDefaults.standard.object(forKey: preferenceKey) != nil else {
            return true
        }
        return UserDefaults.standard.bool(forKey: preferenceKey)
    }

    private var panel: FloatingThumbnailPanel?
    private var dismissWorkItem: DispatchWorkItem?
    private var isHovered = false
    private let autoDismissDelay: TimeInterval = 5.0

    /// Transparent margin around the thumbnail. It must cover the SwiftUI
    /// shadow's extent and the half of the close button that sits outside the
    /// image corner, otherwise both get clipped by the panel bounds.
    static let cardMargin: CGFloat = 16

    private init() {}

    func show(imageData: Data, fileURL: URL?) {
        guard Self.isEnabled, let image = NSImage(data: imageData) else { return }

        cancelAutoDismiss()
        dismissImmediately()

        let thumbnailSize = Self.thumbnailSize(for: image.size)
        let cardSize = NSSize(
            width: thumbnailSize.width + Self.cardMargin * 2,
            height: thumbnailSize.height + Self.cardMargin * 2
        )

        let screen = Self.targetScreen() ?? NSScreen.main ?? NSScreen.screens.first
        let visibleFrame = screen?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1280, height: 800)
        // Visual gap between the image and the screen edge; the transparent
        // margin already accounts for part of it.
        let inset = max(0, 20 - Self.cardMargin)
        let finalOrigin = NSPoint(
            x: visibleFrame.maxX - cardSize.width - inset,
            y: visibleFrame.minY + inset
        )
        let startOrigin = NSPoint(
            x: visibleFrame.maxX + 12,
            y: finalOrigin.y
        )

        let contentView = ScreenshotFloatingThumbnailView(
            image: image,
            thumbnailSize: thumbnailSize,
            fileURL: fileURL,
            onOpen: { [weak self] in
                if let fileURL {
                    NSWorkspace.shared.open(fileURL)
                }
                self?.dismissAnimated()
            },
            onRevealInFinder: { [weak self] in
                if let fileURL {
                    NSWorkspace.shared.activateFileViewerSelecting([fileURL])
                }
                self?.dismissAnimated()
            },
            onCopy: { [weak self] in
                PasteboardWriter.writeImageData(imageData)
                self?.dismissAnimated()
            },
            onTrash: { [weak self] in
                if let fileURL {
                    try? FileManager.default.trashItem(at: fileURL, resultingItemURL: nil)
                }
                self?.dismissAnimated()
            },
            onDismiss: { [weak self] in
                self?.dismissAnimated()
            },
            onHoverChanged: { [weak self] hovering in
                self?.handleHoverChanged(hovering)
            }
        )

        let hostingView = NSHostingView(rootView: contentView)
        hostingView.frame = NSRect(origin: .zero, size: cardSize)

        let panel = FloatingThumbnailPanel(
            contentRect: NSRect(origin: startOrigin, size: cardSize),
            styleMask: [.borderless, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.contentView = hostingView
        panel.alphaValue = 0
        panel.orderFrontRegardless()
        self.panel = panel
        self.isHovered = false

        NSAnimationContext.runAnimationGroup { context in
            context.duration = 0.22
            context.timingFunction = CAMediaTimingFunction(name: .easeOut)
            panel.animator().setFrameOrigin(finalOrigin)
            panel.animator().alphaValue = 1
        }

        scheduleAutoDismiss()
    }

    func dismissAnimated() {
        cancelAutoDismiss()
        guard let panel else { return }
        self.panel = nil

        let offscreenOrigin = NSPoint(
            x: panel.frame.origin.x + panel.frame.width + 24,
            y: panel.frame.origin.y
        )

        NSAnimationContext.runAnimationGroup({ context in
            context.duration = 0.2
            context.timingFunction = CAMediaTimingFunction(name: .easeIn)
            panel.animator().setFrameOrigin(offscreenOrigin)
            panel.animator().alphaValue = 0
        }, completionHandler: {
            Task { @MainActor in
                panel.orderOut(nil)
            }
        })
    }

    private func dismissImmediately() {
        panel?.orderOut(nil)
        panel = nil
    }

    private func handleHoverChanged(_ hovering: Bool) {
        isHovered = hovering
        if hovering {
            cancelAutoDismiss()
        } else {
            scheduleAutoDismiss(delay: 2.0)
        }
    }

    private func scheduleAutoDismiss(delay: TimeInterval? = nil) {
        cancelAutoDismiss()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self, !self.isHovered else { return }
            self.dismissAnimated()
        }
        dismissWorkItem = workItem
        DispatchQueue.main.asyncAfter(
            deadline: .now() + (delay ?? autoDismissDelay),
            execute: workItem
        )
    }

    private func cancelAutoDismiss() {
        dismissWorkItem?.cancel()
        dismissWorkItem = nil
    }

    private static func targetScreen() -> NSScreen? {
        let mouseLocation = NSEvent.mouseLocation
        return NSScreen.screens.first { NSMouseInRect(mouseLocation, $0.frame, false) }
    }

    private static func thumbnailSize(for imageSize: NSSize) -> NSSize {
        let maxWidth: CGFloat = 190
        let maxHeight: CGFloat = 130
        let minWidth: CGFloat = 96
        let minHeight: CGFloat = 72

        guard imageSize.width > 0, imageSize.height > 0 else {
            return NSSize(width: 160, height: 100)
        }

        let scale = min(maxWidth / imageSize.width, maxHeight / imageSize.height, 1.0)
        let scaledWidth = max(minWidth, min(maxWidth, imageSize.width * scale))
        let scaledHeight = max(minHeight, min(maxHeight, imageSize.height * scale))
        return NSSize(width: round(scaledWidth), height: round(scaledHeight))
    }
}

private final class FloatingThumbnailPanel: NSPanel {
    override init(
        contentRect: NSRect,
        styleMask style: NSWindow.StyleMask,
        backing backingStoreType: NSWindow.BackingStoreType,
        defer flag: Bool
    ) {
        super.init(
            contentRect: contentRect,
            styleMask: style,
            backing: backingStoreType,
            defer: flag
        )
        level = .floating
        isOpaque = false
        backgroundColor = .clear
        // The SwiftUI view draws its own shadow; a window shadow on a clear
        // borderless panel would stack a second, rectangular one.
        hasShadow = false
        hidesOnDeactivate = false
        isMovable = false
        collectionBehavior = [
            .canJoinAllSpaces,
            .fullScreenAuxiliary,
            .transient,
            .ignoresCycle
        ]
    }

    override var canBecomeKey: Bool { false }
    override var canBecomeMain: Bool { false }
}

private struct ScreenshotFloatingThumbnailView: View {
    let image: NSImage
    let thumbnailSize: NSSize
    let fileURL: URL?
    let onOpen: () -> Void
    let onRevealInFinder: () -> Void
    let onCopy: () -> Void
    let onTrash: () -> Void
    let onDismiss: () -> Void
    let onHoverChanged: (Bool) -> Void

    @State private var isHovering = false

    private let cornerRadius: CGFloat = 10

    var body: some View {
        ZStack(alignment: .topLeading) {
            thumbnail
                .padding(ScreenshotFloatingThumbnailController.cardMargin)

            if isHovering {
                closeButton
                    // Centre the button on the image's top-left corner; the
                    // card margin keeps it fully inside the panel.
                    .offset(
                        x: ScreenshotFloatingThumbnailController.cardMargin - 10,
                        y: ScreenshotFloatingThumbnailController.cardMargin - 10
                    )
                    .transition(.opacity.combined(with: .scale(scale: 0.85)))
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.15)) {
                isHovering = hovering
            }
            onHoverChanged(hovering)
        }
        .contextMenu {
            if fileURL != nil {
                Button("Open in Preview", action: onOpen)
                Button("Show in Finder", action: onRevealInFinder)
            }
            Button("Copy Image", action: onCopy)
            Divider()
            if fileURL != nil {
                Button("Move to Trash", role: .destructive, action: onTrash)
            }
            Button("Dismiss", action: onDismiss)
        }
    }

    private var thumbnail: some View {
        let shape = RoundedRectangle(cornerRadius: cornerRadius, style: .continuous)

        return Image(nsImage: image)
            .resizable()
            .interpolation(.high)
            .aspectRatio(contentMode: .fit)
            .frame(width: thumbnailSize.width, height: thumbnailSize.height)
            .background(.regularMaterial)
            .clipShape(shape)
            .overlay(alignment: .bottomTrailing) {
                Label("Copied", systemImage: "checkmark")
                    .labelStyle(.titleAndIcon)
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(.primary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(.thinMaterial, in: Capsule())
                    .padding(6)
            }
            .overlay(
                shape.strokeBorder(Color.primary.opacity(0.15), lineWidth: 0.5)
            )
            .shadow(
                color: Color.black.opacity(isHovering ? 0.32 : 0.24),
                radius: isHovering ? 9 : 7,
                x: 0,
                y: 3
            )
            .scaleEffect(isHovering ? 1.015 : 1)
            .contentShape(shape)
            .onTapGesture(perform: onOpen)
            .onDrag {
                if let fileURL {
                    return NSItemProvider(contentsOf: fileURL) ?? NSItemProvider(object: image)
                }
                return NSItemProvider(object: image)
            }
            .help(fileURL == nil ? "Drag to share" : "Click to open · Drag to share")
    }

    private var closeButton: some View {
        Button(action: onDismiss) {
            Image(systemName: "xmark")
                .font(.system(size: 8, weight: .bold))
                .foregroundStyle(.secondary)
                .frame(width: 20, height: 20)
                .background(.regularMaterial, in: Circle())
                .overlay(Circle().strokeBorder(Color.primary.opacity(0.15), lineWidth: 0.5))
                .shadow(color: Color.black.opacity(0.2), radius: 2, x: 0, y: 1)
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help("Dismiss")
        .accessibilityLabel("Dismiss screenshot preview")
    }
}
