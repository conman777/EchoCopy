import SwiftUI
import AppKit
import Foundation
import Combine
import ApplicationServices
import Carbon.HIToolbox
import ImageIO
import OSLog
import UniformTypeIdentifiers
import Darwin
import CryptoKit

// MARK: - Data Models

enum ContentType: String, Codable, Sendable {
    case text
    case image
    case file
    case url
}

struct ClipboardItem: Codable, Identifiable, Sendable {
    let id: UUID
    /// Plain text, URL, or file path. Images are stored in a separate
    /// encrypted payload file and leave this empty; legacy or fallback image
    /// items may still carry inline base64 here.
    let content: String
    let contentType: ContentType
    let timestamp: Date
    let isPinned: Bool
    let filename: String?  // For file/image references
    let rtfContent: String?  // Rich Text Format (base64 encoded)
    /// SHA-256 of an externally stored image payload. Keeps image bytes out
    /// of the in-memory history and out of every history index save.
    let payloadDigest: String?
    let payloadByteCount: Int?

    init(
        id: UUID = UUID(),
        content: String,
        contentType: ContentType = .text,
        timestamp: Date = Date(),
        isPinned: Bool = false,
        filename: String? = nil,
        rtfContent: String? = nil,
        payloadDigest: String? = nil,
        payloadByteCount: Int? = nil
    ) {
        self.id = id
        self.content = content
        self.contentType = contentType
        self.timestamp = timestamp
        self.isPinned = isPinned
        self.filename = filename
        self.rtfContent = rtfContent
        self.payloadDigest = payloadDigest
        self.payloadByteCount = payloadByteCount
    }

    var hasExternalPayload: Bool { payloadDigest != nil }

    static func payloadDigest(of data: Data) -> String {
        SHA256.hash(data: data).map { String(format: "%02x", $0) }.joined()
    }

    /// Image bytes, read from the encrypted payload file when stored
    /// externally. The digest check rejects a payload file that belongs to a
    /// different item.
    func imageData(using store: EncryptedHistoryStore?) -> Data? {
        guard contentType == .image else { return nil }
        guard hasExternalPayload else { return Data(base64Encoded: content) }
        guard let data = try? store?.loadItemPayload(for: id),
              Self.payloadDigest(of: data) == payloadDigest else {
            return nil
        }
        return data
    }

    func withPinned(_ isPinned: Bool) -> ClipboardItem {
        ClipboardItem(
            id: id,
            content: content,
            contentType: contentType,
            timestamp: timestamp,
            isPinned: isPinned,
            filename: filename,
            rtfContent: rtfContent,
            payloadDigest: payloadDigest,
            payloadByteCount: payloadByteCount
        )
    }

    var searchableText: String {
        switch contentType {
        case .text, .url:
            return content
        case .image:
            return filename ?? ""
        case .file:
            return filename ?? content
        }
    }

    var menuPreview: String {
        switch contentType {
        case .text:
            let trimmed = boundedPreview(
                characterLimit: 46,
                stopsAtFirstNewline: true
            )
            return trimmed.isEmpty ? "Text" : trimmed
        case .image:
            return filename ?? "Image"
        case .url:
            if let url = URL(string: content), let host = url.host, !host.isEmpty {
                return host
            }
            return content
        case .file:
            return filename ?? "File"
        }
    }

    /// Keeps SwiftUI labels from materializing an entire megabyte-sized
    /// clipboard string when a row only displays a single short line.
    var listPreview: String {
        switch contentType {
        case .text:
            let preview = boundedPreview(
                characterLimit: 240,
                stopsAtFirstNewline: false
            )
            return preview.isEmpty ? "Text" : preview
        case .image:
            return filename ?? "Image"
        case .url:
            return boundedPreview(characterLimit: 240, stopsAtFirstNewline: true)
        case .file:
            return filename ?? boundedPreview(
                characterLimit: 240,
                stopsAtFirstNewline: true
            )
        }
    }

    var isPotentialPassword: Bool {
        SensitiveContentDetector.isPotentialPassword(self)
    }

    private func boundedPreview(
        characterLimit: Int,
        stopsAtFirstNewline: Bool
    ) -> String {
        guard characterLimit > 0 else { return "" }

        var preview = String()
        preview.reserveCapacity(min(characterLimit, 256))
        var appendedCharacters = 0

        for character in content {
            if character.isNewline {
                if stopsAtFirstNewline {
                    break
                }
                if preview.last != " " {
                    preview.append(" ")
                    appendedCharacters += 1
                }
            } else {
                preview.append(character)
                appendedCharacters += 1
            }

            if appendedCharacters >= characterLimit {
                break
            }
        }

        return preview.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}

@MainActor
class ClipboardHistory: ObservableObject {
    @Published var items: [ClipboardItem] = []
    @Published var excludedApps: Set<String> = []
    @Published private(set) var persistenceError: String?
    @Published private(set) var canRetryHistoryUnlock = false
    var isPersistenceBlocked: Bool { persistenceBlocked }
    private let maxItems = 500
    private let excludedAppsKey = "excludedApps"
    private let defaultExclusionsVersionKey = "defaultExclusionsVersion"
    private let defaultExclusionsVersion = 1
    private let keychainRepairMessage = "EchoCopy needs a one-time Keychain repair. Choose Repair Secure History."
    nonisolated let historyStore: EncryptedHistoryStore
    private let persistenceCoordinator: HistoryPersistenceCoordinator
    private var persistenceGeneration = 0
    private var persistenceBlocked = false
    private var hasLoadedHistory = false
    private let defaultExcludedApps: Set<String> = [
        "com.1password.1password",           // 1Password
        "com.agilebits.onepassword7",        // 1Password 7
        "com.lastpass.LastPass",             // LastPass
        "com.bitwarden.desktop",             // Bitwarden
        "com.dashlane.Dashlane",             // Dashlane
        "com.keeper.KeeperPasswordManager",  // Keeper
        "com.nordpass.NordPass",             // NordPass
        "com.apple.keychainaccess",          // Keychain Access
        "com.apple.Passwords",               // Passwords (macOS 14+)
        "com.apple.passwords"                // Passwords (alternate identifier)
    ]

    init(historyStore: EncryptedHistoryStore = .live()) {
        self.historyStore = historyStore
        self.persistenceCoordinator = HistoryPersistenceCoordinator(historyStore: historyStore)
        loadHistory()
        loadExcludedApps()
    }

    func addItem(_ content: String, contentType: ContentType = .text, filename: String? = nil, rtfContent: String? = nil) {
        guard ClipboardPolicy.acceptsStoredItem(
            content: content,
            contentType: contentType,
            rtfContent: rtfContent,
            filename: filename
        ) else {
            return
        }

        insertItem(
            ClipboardItem(
                content: content,
                contentType: contentType,
                filename: filename,
                rtfContent: rtfContent
            )
        )
    }

    /// Inserts an item built by `makeImageItem` on a background queue.
    func addPreparedItem(_ item: ClipboardItem) {
        guard ClipboardPolicy.acceptsStoredItem(item) else { return }
        insertItem(item)
    }

    /// Writes the image to its own encrypted payload file and returns an item
    /// that references it, so the bytes never sit in the in-memory history.
    /// Falls back to an inline item if the payload cannot be stored (for
    /// example while the Keychain is locked); that history cannot be saved
    /// either, so nothing inline reaches disk.
    nonisolated func makeImageItem(_ data: Data, filename: String?) -> ClipboardItem? {
        guard ClipboardPolicy.acceptsImagePasteboardData(byteCount: data.count) else {
            return nil
        }

        let id = UUID()
        do {
            try historyStore.saveItemPayload(data, for: id)
            return ClipboardItem(
                id: id,
                content: "",
                contentType: .image,
                filename: filename,
                payloadDigest: ClipboardItem.payloadDigest(of: data),
                payloadByteCount: data.count
            )
        } catch {
            return ClipboardItem(
                id: id,
                content: data.base64EncodedString(),
                contentType: .image,
                filename: filename
            )
        }
    }

    /// Reads an image item's bytes from wherever they are stored.
    nonisolated func imageData(for item: ClipboardItem) -> Data? {
        item.imageData(using: historyStore)
    }

    /// Inserts a payload that was already validated on the clipboard processing
    /// queue. This avoids decoding large base64 image/RTF values again on MainActor.
    func addPreparedItem(
        _ content: String,
        contentType: ContentType,
        filename: String? = nil,
        rtfContent: String? = nil
    ) {
        insertItem(
            ClipboardItem(
                content: content,
                contentType: contentType,
                filename: filename,
                rtfContent: rtfContent
            )
        )
    }

    private func insertItem(_ newItem: ClipboardItem) {

        // Compare against the most recent *unpinned* item (pinned items are kept at the top).
        if let lastItem = items.first(where: { !$0.isPinned }),
           lastItem.content == newItem.content,
           lastItem.contentType == newItem.contentType,
           lastItem.filename == newItem.filename,
           lastItem.rtfContent == newItem.rtfContent,
           lastItem.payloadDigest == newItem.payloadDigest {
            return
        }

        // Keep pinned items at the top; insert new history items just below pinned.
        let insertionIndex = items.firstIndex(where: { !$0.isPinned }) ?? items.count
        items.insert(newItem, at: insertionIndex)

        if items.count > maxItems {
            // Prefer dropping the oldest unpinned items first (keep pinned if possible).
            while items.count > maxItems {
                if let lastUnpinnedIndex = items.lastIndex(where: { !$0.isPinned }) {
                    items.remove(at: lastUnpinnedIndex)
                } else {
                    items.removeLast()
                }
            }
        }

        scheduleHistorySave()
    }

    func removeItem(id: UUID) {
        guard let index = items.firstIndex(where: { $0.id == id }) else { return }
        items.remove(at: index)
        scheduleHistorySave()
    }

    func togglePin(for item: ClipboardItem) {
        guard let index = items.firstIndex(where: { $0.id == item.id }) else { return }

        let current = items.remove(at: index)
        let updated = current.withPinned(!current.isPinned)

        if updated.isPinned {
            // Newly pinned items go to the very top.
            items.insert(updated, at: 0)
        } else {
            // Return unpinned items to the unpinned section, keeping chronological ordering by timestamp.
            let insertionIndex = insertionIndexForUnpinnedItem(with: updated.timestamp)
            items.insert(updated, at: insertionIndex)
        }

        scheduleHistorySave()
    }

    func clearHistory() {
        items.removeAll()
        scheduleHistorySave()
    }

    func clearUnpinnedHistory() {
        items.removeAll(where: { !$0.isPinned })
        scheduleHistorySave()
    }

    private func insertionIndexForUnpinnedItem(with timestamp: Date) -> Int {
        let startIndex = items.firstIndex(where: { !$0.isPinned }) ?? items.count
        guard startIndex < items.count else { return items.count }

        for i in startIndex..<items.count {
            if items[i].timestamp < timestamp {
                return i
            }
        }
        return items.count
    }

    private func scheduleHistorySave() {
        guard !persistenceBlocked else { return }

        persistenceGeneration &+= 1
        let generation = persistenceGeneration

        persistenceCoordinator.scheduleSave(items, generation: generation) { [weak self] completedGeneration, result in
            Task { @MainActor [weak self] in
                self?.handlePersistenceResult(
                    generation: completedGeneration,
                    result: result
                )
            }
        }
    }

    private func handlePersistenceResult(
        generation: Int,
        result: Result<[ClipboardItem], Error>
    ) {
        guard generation == persistenceGeneration else { return }

        switch result {
        case .success(let persistedItems):
            if persistedItems.map(\.id) != items.map(\.id) {
                items = persistedItems
            }
            persistenceBlocked = false
            canRetryHistoryUnlock = false
            persistenceError = nil
        case .failure(let error):
            let requiresUnlock = (error as? EncryptedHistoryStoreError)?.requiresKeychainUnlock ?? false
            if requiresUnlock {
                historyStore.recordKeychainRepairRequired()
            }
            persistenceBlocked = requiresUnlock
            canRetryHistoryUnlock = requiresUnlock
            persistenceError = requiresUnlock
                ? keychainRepairMessage
                : "Clipboard history could not be saved securely."
        }
    }

    func flushPersistence() {
        guard !persistenceBlocked else { return }

        persistenceGeneration &+= 1
        let generation = persistenceGeneration
        let result = persistenceCoordinator.flushSave(items)
        handlePersistenceResult(generation: generation, result: result)
    }

    private func loadHistory() {
        if historyStore.requiresUserInitiatedKeychainRepair {
            // Preserve the unreadable encrypted payload for optional manual
            // recovery, then start clean. Normal startup must never touch a
            // legacy Keychain item or block new clipboard history.
            historyStore.archiveLegacyHistoryAndStartFresh()
        }

        loadHistory(
            allowKeychainInteraction: false,
            preserveItemsOnFailure: false
        )
    }

    /// Retries the protected history read only after the user explicitly asks
    /// EchoCopy to unlock its Keychain item. This keeps startup silent while
    /// ensuring any authentication prompt names EchoCopy, not a helper tool.
    func retryHistoryUnlock() {
        guard canRetryHistoryUnlock else { return }

        loadHistory(
            allowKeychainInteraction: true,
            preserveItemsOnFailure: true
        )
    }

    private func loadHistory(
        allowKeychainInteraction: Bool,
        preserveItemsOnFailure: Bool
    ) {
        do {
            guard let decoded = try historyStore.load(
                maximumPlaintextBytes: ClipboardPolicy.maxReadableHistoryBytes,
                allowKeychainInteraction: allowKeychainInteraction
            ) else {
                persistenceBlocked = false
                canRetryHistoryUnlock = false
                persistenceError = nil
                hasLoadedHistory = true
                if !items.isEmpty { scheduleHistorySave() }
                return
            }

            let (sanitizedItems, didMovePayloads) = movingInlineImagesToPayloadFiles(
                decoded.filter(ClipboardPolicy.acceptsStoredItem)
            )
            let sessionItems = items
            if preserveItemsOnFailure {
                if !hasLoadedHistory {
                    // Keep session edits when an item also exists on disk.
                    let sessionIDs = Set(sessionItems.map(\.id))
                    let merged = sessionItems + sanitizedItems.filter { !sessionIDs.contains($0.id) }
                    items = merged.filter(\.isPinned)
                        + merged.filter { !$0.isPinned }.sorted { $0.timestamp > $1.timestamp }
                }
                // After a save failure, memory already contains the full history,
                // including deletions. Do not restore the older disk snapshot.
            } else {
                items = sanitizedItems
            }
            enforceItemCountLimit()
            hasLoadedHistory = true
            persistenceBlocked = false
            canRetryHistoryUnlock = false
            persistenceError = nil
            if items.map(\.id) != decoded.map(\.id) || !sessionItems.isEmpty || didMovePayloads {
                scheduleHistorySave()
                if didMovePayloads {
                    // The one-time migration decoded the whole legacy history.
                    // Return those pages instead of keeping the high-water mark.
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 2) {
                        malloc_zone_pressure_relief(nil, 0)
                    }
                }
            } else {
                historyStore.removeUnreferencedItemPayloads(
                    keeping: Set(items.lazy.filter(\.hasExternalPayload).map(\.id))
                )
            }
        } catch {
            if !preserveItemsOnFailure {
                items = []
            }
            let requiresUnlock = (error as? EncryptedHistoryStoreError)?.requiresKeychainUnlock ?? false
            if requiresUnlock {
                historyStore.recordKeychainRepairRequired()
            }
            persistenceBlocked = true
            canRetryHistoryUnlock = requiresUnlock
            persistenceError = requiresUnlock
                ? keychainRepairMessage
                : "Secure clipboard history could not be opened. EchoCopy will not overwrite it."
        }
    }

    /// Earlier versions stored every image inline as base64, so the whole
    /// history (often hundreds of megabytes) lived in memory and was
    /// re-encrypted on every change. Move those images out once.
    private func movingInlineImagesToPayloadFiles(
        _ items: [ClipboardItem]
    ) -> (items: [ClipboardItem], didMove: Bool) {
        var didMove = false
        let migrated = items.map { item -> ClipboardItem in
            guard item.contentType == .image,
                  !item.hasExternalPayload,
                  let data = Data(base64Encoded: item.content),
                  (try? historyStore.saveItemPayload(data, for: item.id)) != nil else {
                return item
            }
            didMove = true
            return ClipboardItem(
                id: item.id,
                content: "",
                contentType: .image,
                timestamp: item.timestamp,
                isPinned: item.isPinned,
                filename: item.filename,
                rtfContent: item.rtfContent,
                payloadDigest: ClipboardItem.payloadDigest(of: data),
                payloadByteCount: data.count
            )
        }
        return (migrated, didMove)
    }

    private func enforceItemCountLimit() {
        while items.count > maxItems {
            let indexToRemove = items.lastIndex(where: { !$0.isPinned }) ?? items.count - 1
            items.remove(at: indexToRemove)
        }
    }

    private func loadExcludedApps() {
        let hasMigratedDefaults = UserDefaults.standard.integer(forKey: defaultExclusionsVersionKey) >= defaultExclusionsVersion

        if let saved = UserDefaults.standard.array(forKey: excludedAppsKey) as? [String] {
            let savedApps = Set(saved)
            excludedApps = hasMigratedDefaults ? savedApps : savedApps.union(defaultExcludedApps)
            if excludedApps != savedApps || !hasMigratedDefaults {
                saveExcludedApps()
            }
        } else {
            excludedApps = defaultExcludedApps
            saveExcludedApps()
        }

        if !hasMigratedDefaults {
            UserDefaults.standard.set(defaultExclusionsVersion, forKey: defaultExclusionsVersionKey)
        }
    }

    private func saveExcludedApps() {
        UserDefaults.standard.set(Array(excludedApps), forKey: excludedAppsKey)
    }

    func addExcludedApp(_ bundleID: String) {
        let trimmed = bundleID.trimmingCharacters(in: .whitespacesAndNewlines)

        // Validate bundle ID format and prevent adding this app
        guard !trimmed.isEmpty,
              trimmed.contains("."),
              trimmed != Bundle.main.bundleIdentifier else {
            return
        }
        excludedApps.insert(trimmed)
        saveExcludedApps()
    }

    func removeExcludedApp(_ bundleID: String) {
        excludedApps.remove(bundleID)
        saveExcludedApps()
    }

    func isAppExcluded(_ bundleID: String?) -> Bool {
        guard let bundleID = bundleID else { return false }
        return excludedApps.contains(bundleID)
    }
}

// MARK: - Clipboard Monitoring

@MainActor
class ClipboardMonitor {
    private var timer: Timer?
    private var applicationActivationObserver: NSObjectProtocol?
    private var lastChangeCount: Int = 0
    private var lastObservedFrontmostBundleID: String?
    private let history: ClipboardHistory
    private let writeTracker: PasteboardWriteTracker
    private let screenshotCoordinator: ScreenshotCaptureCoordinator
    private let processingQueue = DispatchQueue(
        label: "com.yourcompany.echocopy.clipboard-processing",
        qos: .utility
    )
    private let checkInterval: TimeInterval = 0.5
    private let timerTolerance: TimeInterval = 0.2

    init(
        history: ClipboardHistory,
        writeTracker: PasteboardWriteTracker = .shared,
        screenshotCoordinator: ScreenshotCaptureCoordinator = .shared
    ) {
        self.history = history
        self.writeTracker = writeTracker
        self.screenshotCoordinator = screenshotCoordinator
        self.lastChangeCount = NSPasteboard.general.changeCount
        self.lastObservedFrontmostBundleID = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
    }

    func start() {
        guard timer == nil else { return }

        let timer = Timer(timeInterval: checkInterval, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.checkClipboard()
            }
        }
        timer.tolerance = timerTolerance
        RunLoop.main.add(timer, forMode: .default)
        self.timer = timer

        applicationActivationObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didActivateApplicationNotification,
            object: nil,
            queue: .main
        ) { [weak self] notification in
            guard let application = notification.userInfo?[NSWorkspace.applicationUserInfoKey]
                    as? NSRunningApplication else {
                return
            }
            MainActor.assumeIsolated {
                self?.checkClipboard(observedApplication: application)
            }
        }
    }

    func stop() {
        timer?.invalidate()
        timer = nil

        if let applicationActivationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(
                applicationActivationObserver
            )
            self.applicationActivationObserver = nil
        }
    }

    private func checkClipboard(observedApplication: NSRunningApplication? = nil) {
        let currentChangeCount = NSPasteboard.general.changeCount

        // App activation notifications maintain source-app context without an
        // NSWorkspace query on every idle timer tick. They also let a copy be
        // processed immediately when the user switches apps.
        guard currentChangeCount != lastChangeCount else {
            if let observedApplication {
                lastObservedFrontmostBundleID = observedApplication.bundleIdentifier
            }
            return
        }

        let currentBundleID = observedApplication?.bundleIdentifier
            ?? NSWorkspace.shared.frontmostApplication?.bundleIdentifier
        let previouslyObservedBundleID = lastObservedFrontmostBundleID
        lastObservedFrontmostBundleID = currentBundleID
        lastChangeCount = currentChangeCount

        // EchoCopy deliberately changed the pasteboard. Do not feed that write
        // back into history and trigger another encryption/save cycle.
        guard !writeTracker.consumeIfInternal(changeCount: currentChangeCount) else {
            return
        }

        let pasteboard = NSPasteboard.general
        let pasteboardTypeIdentifiers = pasteboard.types?.map(\.rawValue) ?? []
        guard !ClipboardPolicy.containsSuppressedPasteboardType(pasteboardTypeIdentifiers) else {
            screenshotCoordinator.cancelIfPasteboardChanged(to: currentChangeCount)
            return
        }

        // NSPasteboard does not provide a trustworthy source application. The
        // previous/current apps bracket the copy event. Allow transitions only
        // when both apps are known and neither is excluded; this catches a fast
        // copy-then-switch back to EchoCopy without leaking content across a
        // password manager. A user-initiated screenshot remains a special case.
        let sourceIsExcluded = currentBundleID.map(history.isAppExcluded) ?? false
        let ordinarySourceCanBeStored = ClipboardPolicy.canStoreClipboardChange(
            previousBundleID: previouslyObservedBundleID,
            currentBundleID: currentBundleID,
            excludedBundleIDs: history.excludedApps
        )
        let isAwaitingScreenshot = screenshotCoordinator.isAwaitingScreenshot(
            pasteboardChangeCount: currentChangeCount
        )

        // Check for image FIRST (images often come with URLs, so check images before URLs).
        // Reject oversized source data before asking AppKit to decode it.
        let imageTypes: [(type: NSPasteboard.PasteboardType, filename: String)] = [
            (.png, "image.png"),
            (NSPasteboard.PasteboardType("public.jpeg"), "image.jpg"),
            (.tiff, "image.tiff")
        ]

        var selectedImage: (data: Data, filename: String)?
        for candidate in imageTypes {
            guard let data = pasteboard.data(forType: candidate.type) else { continue }

            let isWithinLimit = isAwaitingScreenshot
                ? data.count <= ClipboardPolicy.maxScreenshotSourceBytes
                : ClipboardPolicy.acceptsImagePasteboardData(byteCount: data.count)
            if isWithinLimit {
                selectedImage = (data, candidate.filename)
                break
            }
        }

        if let selectedImage,
           ordinarySourceCanBeStored || isAwaitingScreenshot {
            let screenshotSaveRequest = isAwaitingScreenshot
                ? screenshotCoordinator.consumeScreenshot(
                    pasteboardChangeCount: currentChangeCount
                )
                : nil

            prepareImageForHistory(
                selectedImage.data,
                filename: selectedImage.filename,
                screenshotSaveRequest: screenshotSaveRequest,
                shouldAddToHistory: ordinarySourceCanBeStored
                    || (isAwaitingScreenshot && !sourceIsExcluded)
            )
            return
        }

        if isAwaitingScreenshot {
            // The first post-shortcut pasteboard change was not a usable image;
            // do not mistake a later, unrelated copied image for the screenshot.
            screenshotCoordinator.cancelIfPasteboardChanged(to: currentChangeCount)
        }

        guard ordinarySourceCanBeStored else { return }

        // Check for URL
        if let urls = pasteboard.readObjects(forClasses: [NSURL.self]) as? [NSURL],
           let url = urls.first {
            let fileURL = url as URL
            history.addItem(
                fileURL.absoluteString,
                contentType: fileURL.isFileURL ? .file : .url,
                filename: fileURL.isFileURL ? fileURL.lastPathComponent : nil
            )
            return
        }

        // Check for text with RTF support.
        if let stringContent = pasteboard.string(forType: .string),
           !stringContent.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            if let rtfData = pasteboard.data(forType: .rtf) {
                guard ClipboardPolicy.acceptsRTFPasteboardData(byteCount: rtfData.count) else {
                    return
                }
                prepareTextForHistory(stringContent, rtfData: rtfData)
            } else {
                history.addItem(stringContent, contentType: .text)
            }
        }
    }

    private func prepareImageForHistory(
        _ imageData: Data,
        filename: String,
        screenshotSaveRequest: ScreenshotSaveRequest? = nil,
        shouldAddToHistory: Bool = true
    ) {
        processingQueue.async { [weak self] in
            guard let self,
                  CGImageSourceCreateWithData(imageData as CFData, nil) != nil else {
                return
            }

            let savedScreenshot = screenshotSaveRequest.flatMap {
                ScreenshotFileSaver.save(
                    imageData: imageData,
                    request: $0,
                    onWillSaveFile: { [weak self] url in
                        self?.screenshotCoordinator.recordSavedFile(url)
                    }
                )
            }
            let preparedImageData = savedScreenshot?.imageData ?? imageData
            let savedFileURL = savedScreenshot?.fileURL
            if screenshotSaveRequest != nil {
                DispatchQueue.main.async {
                    ScreenshotFloatingThumbnailController.shared.show(
                        imageData: preparedImageData,
                        fileURL: savedFileURL
                    )
                }
            }
            guard shouldAddToHistory else { return }

            let preparedFilename = savedFileURL?.lastPathComponent ?? filename
            guard let item = self.history.makeImageItem(
                preparedImageData,
                filename: preparedFilename
            ) else {
                return
            }

            DispatchQueue.main.async { [weak self] in
                self?.history.addPreparedItem(item)
            }
        }
    }

    private func prepareTextForHistory(_ text: String, rtfData: Data) {
        processingQueue.async { [weak self] in
            let rtfBase64 = rtfData.base64EncodedString()
            guard ClipboardPolicy.acceptsStoredItem(
                content: text,
                contentType: .text,
                rtfContent: rtfBase64
            ) else {
                return
            }

            DispatchQueue.main.async { [weak self] in
                self?.history.addPreparedItem(
                    text,
                    contentType: .text,
                    rtfContent: rtfBase64
                )
            }
        }
    }

    deinit {
        timer?.invalidate()
        if let applicationActivationObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(
                applicationActivationObserver
            )
        }
    }
}

// MARK: - Menu Bar Manager

struct MenuBarHistoryView: View {
    @ObservedObject var history: ClipboardHistory
    let onPaste: (ClipboardItem) -> Void
    let onOpenWindow: () -> Void
    let onPrepareForSettings: () -> Void
    let onQuit: () -> Void

    static let width: CGFloat = 360
    static let rowHeight: CGFloat = 24
    static let separatorHeight: CGFloat = 1
    static let footerHeight: CGFloat = 34

    private var orderedItems: [ClipboardItem] {
        MenuBarHistoryPresentation.orderedItems(history.items)
    }

    static func contentHeight(for itemCount: Int) -> CGFloat {
        let rowCount = max(
            1,
            MenuBarHistoryPresentation.visibleRowCount(for: itemCount)
        )
        return CGFloat(rowCount) * rowHeight + separatorHeight + footerHeight
    }

    var body: some View {
        VStack(spacing: 0) {
            if orderedItems.isEmpty {
                Text("Clipboard history is empty")
                    .font(.system(size: 12, weight: .medium))
                    .foregroundColor(.secondary)
                    .frame(maxWidth: .infinity)
                    .frame(height: Self.rowHeight)
            } else {
                ScrollView(.vertical) {
                    LazyVStack(spacing: 0) {
                        ForEach(Array(orderedItems.enumerated()), id: \.element.id) { index, item in
                            MenuBarHistoryRow(
                                item: item,
                                index: index,
                                onPaste: { onPaste(item) },
                                onTogglePin: { history.togglePin(for: item) }
                            )
                        }
                    }
                }
                .frame(
                    height: CGFloat(
                        MenuBarHistoryPresentation.visibleRowCount(
                            for: orderedItems.count
                        )
                    ) * Self.rowHeight
                )
            }

            Divider()

            HStack(spacing: 12) {
                Button("Open EchoCopy", action: onOpenWindow)
                    .buttonStyle(.plain)
                    .fontWeight(.medium)

                Spacer(minLength: 8)

                Button("Clear") {
                    history.clearUnpinnedHistory()
                }
                .buttonStyle(.plain)
                .disabled(!history.items.contains { !$0.isPinned })
                .help("Clear history except pinned items")
                .accessibilityHint("Removes all history items except pinned items")

                SettingsButton(beforeOpen: onPrepareForSettings) {
                    Text("Settings")
                }
                .buttonStyle(.plain)

                Button("Quit", action: onQuit)
                    .buttonStyle(.plain)
            }
            .font(.system(size: 11))
            .padding(.horizontal, 12)
            .frame(height: Self.footerHeight)
        }
        .frame(
            width: Self.width,
            height: Self.contentHeight(for: orderedItems.count)
        )
    }
}

struct MenuBarHistoryRow: View {
    let item: ClipboardItem
    let index: Int
    let onPaste: () -> Void
    let onTogglePin: () -> Void
    @State private var isHovered = false
    @State private var isRevealed = false

    private var isPotentialPassword: Bool {
        item.isPotentialPassword
    }

    private var isBlurred: Bool {
        isPotentialPassword && !isRevealed
    }

    private var preview: String {
        let flattened = item.menuPreview
            .replacingOccurrences(of: "\n", with: " ")
            .replacingOccurrences(of: "\r", with: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let value = flattened.isEmpty ? "Item" : flattened
        return value.count > 45
            ? String(value.prefix(45)).trimmingCharacters(in: .whitespacesAndNewlines) + "…"
            : value
    }

    var body: some View {
        HStack(spacing: 0) {
            Button(action: onPaste) {
                HStack(spacing: 0) {
                    Text("\(index + 1). ")
                        .font(.system(size: 13).monospacedDigit())
                        .foregroundColor(.secondary)

                    Text(preview)
                        .font(.system(size: 13))
                        .foregroundColor(.primary)
                        .lineLimit(1)
                        .truncationMode(.tail)
                        .sensitiveConcealment(isBlurred)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(height: MenuBarHistoryView.rowHeight)
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel(isBlurred ? "\(index + 1). Hidden potential password" : "\(index + 1). \(preview)")
            .accessibilityHint("Pastes this item into the previous app")
            .accessibilityAction(named: item.isPinned ? "Unpin" : "Pin", onTogglePin)

            if isPotentialPassword {
                RowAccessoryButton(
                    systemImage: isRevealed ? "eye.slash" : "eye",
                    tint: .secondary,
                    help: isRevealed ? "Hide potential password" : "Reveal potential password",
                    action: { isRevealed.toggle() }
                )
                .opacity(isHovered || isRevealed ? 1 : 0.55)
                .accessibilityLabel(isRevealed ? "Hide potential password" : "Reveal potential password")
            }

            RowAccessoryButton(
                systemImage: item.isPinned ? "pin.fill" : "pin",
                tint: item.isPinned ? .orange : .secondary,
                help: item.isPinned ? "Unpin item" : "Pin item",
                action: onTogglePin
            )
            .opacity(isHovered || item.isPinned ? 1 : 0)
            .allowsHitTesting(isHovered || item.isPinned)
            // VoiceOver reaches pinning through the row's named action, so the
            // mostly-invisible icon would only add a duplicate stop per row.
            .accessibilityHidden(true)
        }
        .padding(.leading, 10)
        .padding(.trailing, 6)
        .frame(height: MenuBarHistoryView.rowHeight)
        .frame(maxWidth: .infinity)
        .background(
            RoundedRectangle(cornerRadius: 5, style: .continuous)
                .fill(isHovered ? Color.primary.opacity(0.08) : Color.clear)
                .padding(.horizontal, 5)
                .padding(.vertical, 1)
        )
        .contentShape(Rectangle())
        .onHover { isHovered = $0 }
        .contextMenu {
            if isPotentialPassword {
                Button(isRevealed ? "Hide" : "Reveal") {
                    isRevealed.toggle()
                }
            }
            Button(item.isPinned ? "Unpin" : "Pin", action: onTogglePin)
        }
    }
}

@MainActor
class MenuBarManager: NSObject, NSPopoverDelegate {
    private var statusItem: NSStatusItem?
    private let popover = NSPopover()
    private weak var history: ClipboardHistory?
    private weak var appDelegate: AppDelegate?
    private var historySubscription: AnyCancellable?
    private var outsideClickMonitor: Any?
    private var localClickMonitor: Any?

    init(history: ClipboardHistory, appDelegate: AppDelegate) {
        self.history = history
        self.appDelegate = appDelegate
        super.init()
        setupMenuBar()
        observeHistorySize()
    }

    private func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.variableLength)

        if let button = statusItem?.button {
            if let image = NSImage(systemSymbolName: "doc.on.clipboard", accessibilityDescription: "EchoCopy") {
                button.image = image
            } else {
                // Keep the item discoverable on systems without this SF Symbol.
                button.title = "EchoCopy"
            }
            button.toolTip = "EchoCopy"
            button.setAccessibilityLabel("EchoCopy")
            button.target = self
            button.action = #selector(togglePopover)
            button.sendAction(on: [.leftMouseUp])
        }
    }

    private func setupPopover(history: ClipboardHistory) {
        let content = MenuBarHistoryView(
            history: history,
            onPaste: { [weak self] item in
                self?.closePopover()
                self?.appDelegate?.pasteHistoryItem(item)
            },
            onOpenWindow: { [weak self] in
                self?.closePopover()
                self?.appDelegate?.showMainWindow()
            },
            onPrepareForSettings: { [weak self] in
                self?.closePopover()
            },
            onQuit: { [weak self] in
                self?.closePopover()
                NSApp.terminate(nil)
            }
        )

        popover.behavior = .transient
        popover.delegate = self
        popover.animates = true
        popover.contentViewController = NSHostingController(rootView: content)
        updatePopoverSize(for: history.items.count)
    }

    private func observeHistorySize() {
        historySubscription = history?.$items
            .receive(on: RunLoop.main)
            .sink { [weak self] items in
                self?.updatePopoverSize(for: items.count)
            }
    }

    private func updatePopoverSize(for itemCount: Int) {
        popover.contentSize = NSSize(
            width: MenuBarHistoryView.width,
            height: MenuBarHistoryView.contentHeight(for: itemCount)
        )
    }

    @objc private func togglePopover() {
        guard let button = statusItem?.button, let history else { return }

        if popover.isShown {
            closePopover()
            return
        }

        appDelegate?.prepareForHistoryInteraction()
        setupPopover(history: history)
        popover.show(relativeTo: button.bounds, of: button, preferredEdge: .minY)
    }

    func closePopover() {
        popover.performClose(nil)
    }

    func popoverDidShow(_ notification: Notification) {
        stopMonitoringClicks()
        let clicks: NSEvent.EventTypeMask = [.leftMouseDown, .rightMouseDown, .otherMouseDown]
        // Accessory apps can show a popover without becoming active, so
        // transient behavior alone does not reliably dismiss outside clicks.
        outsideClickMonitor = NSEvent.addGlobalMonitorForEvents(matching: clicks) { [weak self] _ in
            MainActor.assumeIsolated {
                self?.closePopover()
            }
        }
        localClickMonitor = NSEvent.addLocalMonitorForEvents(matching: clicks) { [weak self] event in
            MainActor.assumeIsolated {
                guard let self else { return event }
                if event.window !== self.popover.contentViewController?.view.window,
                   event.window !== self.statusItem?.button?.window {
                    self.closePopover()
                }
                return event
            }
        }
    }

    func popoverDidClose(_ notification: Notification) {
        stopMonitoringClicks()
        // Release previews and accessibility content as soon as history closes.
        popover.contentViewController = nil
    }

    private func stopMonitoringClicks() {
        if let outsideClickMonitor {
            NSEvent.removeMonitor(outsideClickMonitor)
            self.outsideClickMonitor = nil
        }
        if let localClickMonitor {
            NSEvent.removeMonitor(localClickMonitor)
            self.localClickMonitor = nil
        }
    }

    deinit {
        if let outsideClickMonitor { NSEvent.removeMonitor(outsideClickMonitor) }
        if let localClickMonitor { NSEvent.removeMonitor(localClickMonitor) }
    }
}

// MARK: - Global Keyboard Shortcut Handler

class GlobalShortcutHandler {
    private static let logger = Logger(
        subsystem: "com.yourcompany.echocopy",
        category: "GlobalShortcutHandler"
    )

    private var eventTap: CFMachPort?
    private var eventTapSource: CFRunLoopSource?
    private var defaultsObserver: NSObjectProtocol?
    private var swallowedScreenshotKeyCodes = Set<CGKeyCode>()
    private var eventTapRetryWorkItem: DispatchWorkItem?
    private var eventTapRetryAttempt = 0
    private var lastLoggedAccessibilityTrust: Bool?
    private let screenshotCoordinator: ScreenshotCaptureCoordinator
    weak var appDelegate: AppDelegate?

    init(
        appDelegate: AppDelegate,
        screenshotCoordinator: ScreenshotCaptureCoordinator = .shared
    ) {
        self.appDelegate = appDelegate
        self.screenshotCoordinator = screenshotCoordinator
        setupGlobalShortcuts()
    }

    private func setupGlobalShortcuts() {
        defaultsObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.refreshConfiguration()
        }
        refreshConfiguration()
    }

    func refreshConfiguration() {
        eventTapRetryWorkItem?.cancel()
        eventTapRetryWorkItem = nil
        eventTapRetryAttempt = 0
        applyConfiguration()
    }

    private func applyConfiguration() {
        // Isolated UI smoke tests do not need global shortcuts and must not
        // trigger a system Accessibility permission prompt.
        if ProcessInfo.processInfo.environment["ECHOCOPY_DISABLE_GLOBAL_SHORTCUTS"] == "1" {
            uninstallEventTap()
            return
        }

        let trusted = AXIsProcessTrusted()
        let delegate = appDelegate
        Task { @MainActor [weak delegate] in
            delegate?.updateAccessibilityStatus(trusted)
        }
        if lastLoggedAccessibilityTrust != trusted {
            lastLoggedAccessibilityTrust = trusted
            Self.logger.notice(
                "Accessibility trust reported by EchoCopy: \(trusted, privacy: .public)"
            )
        }

        guard ScreenshotShortcutRuntimePolicy.shouldInstallEventTap(
            automaticCaptureEnabled: screenshotCoordinator.isAutomaticClipboardCaptureEnabled,
            accessibilityTrusted: trusted
        ) else {
            uninstallEventTap()
            return
        }

        installEventTap()
    }

    private func installEventTap() {
        guard eventTap == nil else { return }

        let mask = CGEventMask(
            (1 << CGEventType.keyDown.rawValue) |
            (1 << CGEventType.keyUp.rawValue)
        )

        let callback: CGEventTapCallBack = { proxy, type, event, refcon in
            guard let refcon else {
                return Unmanaged.passUnretained(event)
            }

            let handler = Unmanaged<GlobalShortcutHandler>
                .fromOpaque(refcon)
                .takeUnretainedValue()

            return handler.handleEventTap(proxy: proxy, type: type, event: event)
        }

        let userInfo = UnsafeMutableRawPointer(Unmanaged.passUnretained(self).toOpaque())
        let tapLocations: [(location: CGEventTapLocation, name: String)] = [
            (.cghidEventTap, "HID"),
            (.cgSessionEventTap, "session")
        ]
        var installedTap: CFMachPort?
        var installedTapName: String?

        for candidate in tapLocations {
            if let tap = CGEvent.tapCreate(
                tap: candidate.location,
                place: .headInsertEventTap,
                options: .defaultTap,
                eventsOfInterest: mask,
                callback: callback,
                userInfo: userInfo
            ) {
                installedTap = tap
                installedTapName = candidate.name
                break
            }
        }

        guard let tap = installedTap else {
            Self.logger.error("Active keyboard event tap could not be installed")
            scheduleEventTapRetry()
            return
        }

        Self.logger.notice(
            "Active keyboard event tap installed at \(installedTapName ?? "unknown", privacy: .public)"
        )

        eventTapRetryWorkItem?.cancel()
        eventTapRetryWorkItem = nil
        eventTapRetryAttempt = 0
        eventTap = tap
        let source = CFMachPortCreateRunLoopSource(kCFAllocatorDefault, tap, 0)
        eventTapSource = source
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)
        CGEvent.tapEnable(tap: tap, enable: true)
    }

    private func scheduleEventTapRetry() {
        let retryDelays: [TimeInterval] = [1, 4, 15]
        guard eventTapRetryWorkItem == nil,
              eventTapRetryAttempt < retryDelays.count else {
            return
        }

        let delay = retryDelays[eventTapRetryAttempt]
        eventTapRetryAttempt += 1
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.eventTapRetryWorkItem = nil
            self.applyConfiguration()
        }
        eventTapRetryWorkItem = workItem
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: workItem)
    }

    private func uninstallEventTap() {
        eventTapRetryWorkItem?.cancel()
        eventTapRetryWorkItem = nil

        if let source = eventTapSource {
            CFRunLoopRemoveSource(CFRunLoopGetMain(), source, .commonModes)
            eventTapSource = nil
        }

        if let tap = eventTap {
            CFMachPortInvalidate(tap)
            eventTap = nil
        }

        swallowedScreenshotKeyCodes.removeAll(keepingCapacity: false)
    }

    private func handleEventTap(proxy: CGEventTapProxy, type: CGEventType, event: CGEvent) -> Unmanaged<CGEvent>? {
        // If the system disables the tap, re-enable it.
        if type == .tapDisabledByTimeout || type == .tapDisabledByUserInput {
            if let eventTap {
                CGEvent.tapEnable(tap: eventTap, enable: true)
            }
            return Unmanaged.passUnretained(event)
        }

        guard type == .keyDown || type == .keyUp else {
            return Unmanaged.passUnretained(event)
        }

        let flags = event.flags
        let keyCode = CGKeyCode(event.getIntegerValueField(.keyboardEventKeycode))

        if ScreenshotShortcutRemapper.isSyntheticScreenshotEvent(event) {
            return Unmanaged.passUnretained(event)
        }

        if type == .keyUp {
            if swallowedScreenshotKeyCodes.remove(keyCode) != nil {
                return nil
            }
            return Unmanaged.passUnretained(event)
        }

        if keyCode == CGKeyCode(kVK_Escape) {
            screenshotCoordinator.cancelPendingCapture()
        }

        let isAutoRepeat = event.getIntegerValueField(.keyboardEventAutorepeat) != 0
        if !isAutoRepeat,
           ScreenshotShortcutPolicy.isStandardScreenshotShortcut(
               keyCode: keyCode,
               flags: flags
           ) {
            guard ScreenshotClipboardShortcutConfiguration.isEnabled(
                for: keyCode
            ) else {
                Self.logger.error(
                    "Clipboard screenshot shortcut is unavailable for key code \(keyCode, privacy: .public); preserving the original event"
                )
                return Unmanaged.passUnretained(event)
            }

            guard screenshotCoordinator.beginAutomaticClipboardCapture(
                startingPasteboardChangeCount: NSPasteboard.general.changeCount
            ) else {
                return Unmanaged.passUnretained(event)
            }

            guard let replacement =
                    ScreenshotShortcutRemapper.makeClipboardShortcutReplacement(
                        keyCode: keyCode,
                        flags: flags
                    ) else {
                screenshotCoordinator.cancelPendingCapture()
                return Unmanaged.passUnretained(event)
            }

            swallowedScreenshotKeyCodes.insert(keyCode)
            for replacementEvent in replacement.events {
                replacementEvent.post(tap: .cghidEventTap)
            }
            return nil
        }

        return Unmanaged.passUnretained(event)
    }

    deinit {
        eventTapRetryWorkItem?.cancel()
        if let defaultsObserver {
            NotificationCenter.default.removeObserver(defaultsObserver)
        }
        uninstallEventTap()
    }
}

// MARK: - Custom Window Class

class MenuBarWindow: NSWindow {
    override func miniaturize(_ sender: Any?) {
        // Release the history UI instead of retaining a hidden window.
        close()
    }

    override func performMiniaturize(_ sender: Any?) {
        close()
    }

    override func performKeyEquivalent(with event: NSEvent) -> Bool {
        let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
        if modifiers == .command && event.charactersIgnoringModifiers == "m" {
            close()
            return true
        }
        return super.performKeyEquivalent(with: event)
    }
}

// MARK: - Window Delegate

class MenuBarWindowDelegate: NSObject, NSWindowDelegate {
    var onWindowClosed: ((NSWindow) -> Void)?

    func windowDidResignKey(_ notification: Notification) {
        if let window = notification.object as? NSWindow {
            window.close()
        }
    }

    func windowWillClose(_ notification: Notification) {
        if let window = notification.object as? NSWindow {
            onWindowClosed?(window)
        }
    }
}

// MARK: - App Delegate

@MainActor
class AppDelegate: NSObject, NSApplicationDelegate, ObservableObject {
    @Published private(set) var accessibilityTrusted = true
    var mainWindow: NSWindow?
    var menuBarManager: MenuBarManager?
    var shortcutHandler: GlobalShortcutHandler?
    @Published var recordingMonitor: ScreenCaptureFileMonitor?
    @Published var screenshotFileMonitor: ScreenCaptureFileMonitor?
    var windowDelegate: MenuBarWindowDelegate?
    weak var history: ClipboardHistory?
    private weak var lastExternalApplication: NSRunningApplication?
    private var hasAppliedPreferredSize = false
    private var memoryReliefWorkItem: DispatchWorkItem?

    func updateAccessibilityStatus(_ trusted: Bool) {
        if accessibilityTrusted != trusted {
            accessibilityTrusted = trusted
        }
    }

    @discardableResult
    func openAccessibilitySettings() -> Bool {
        guard let url = URL(
            string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility"
        ) else {
            return false
        }
        return NSWorkspace.shared.open(url)
    }

    func revealCurrentAppInFinder() {
        NSWorkspace.shared.activateFileViewerSelecting([Bundle.main.bundleURL])
    }

    func applicationWillFinishLaunching(_ notification: Notification) {
        // Hide dock icon as early as possible
        NSApp.setActivationPolicy(.accessory)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        guard let history = history else {
            print("Warning: ClipboardHistory not initialized")
            return
        }

        rememberCurrentExternalApplication()

        menuBarManager = MenuBarManager(history: history, appDelegate: self)
        // Remap Shift-Command-3/4 to their clipboard variants so screenshots
        // are available to paste immediately without waiting for the floating
        // thumbnail to save to disk. Keep the folder monitor as a fallback for
        // Shift-Command-5 or when Accessibility permission is not enabled.
        shortcutHandler = GlobalShortcutHandler(appDelegate: self)
        if ProcessInfo.processInfo.environment["ECHOCOPY_DISABLE_GLOBAL_SHORTCUTS"] != "1" {
            let monitor = ScreenCaptureFileMonitor { [weak history] url in
                let item = ClipboardItem(content: url.absoluteString, contentType: .file,
                                         filename: url.lastPathComponent)
                if PasteboardWriter.write(item) {
                    history?.addItem(item.content, contentType: .file, filename: item.filename)
                    return true
                }
                return false
            }
            recordingMonitor = monitor
            monitor.start()
            let screenshots = ScreenCaptureFileMonitor(
                screenshots: true,
                shouldIgnore: { ScreenshotCaptureCoordinator.shared.consumeSavedFile($0) }
            ) { [weak history] url in
                    let data = await Task.detached(priority: .utility) {
                        guard let size = try? url.resourceValues(forKeys: [.fileSizeKey]).fileSize,
                              size <= ClipboardPolicy.maxImageBytes else { return Data?.none }
                        guard let data = try? Data(contentsOf: url),
                              let source = CGImageSourceCreateWithData(data as CFData, nil),
                              CGImageSourceGetStatus(source) == .statusComplete,
                              CGImageSourceCreateImageAtIndex(source, 0, nil) != nil else { return nil }
                        return data
                    }.value
                    guard UserDefaults.standard.bool(forKey: ScreenshotCaptureCoordinator.automaticClipboardPreferenceKey),
                          let data, data.count <= ClipboardPolicy.maxImageBytes else { return false }
                    guard PasteboardWriter.writeImageData(data) else { return false }
                    if let history {
                        let filename = url.lastPathComponent
                        let item = await Task.detached(priority: .utility) {
                            history.makeImageItem(data, filename: filename)
                        }.value
                        if let item { history.addPreparedItem(item) }
                    }
                    return true
            }
            screenshotFileMonitor = screenshots
            screenshots.start()
        }
    }

    func applicationWillTerminate(_ notification: Notification) {
        memoryReliefWorkItem?.cancel()
        recordingMonitor?.stop()
        screenshotFileMonitor?.stop()
        // Persist the latest coalesced snapshot before an orderly quit.
        history?.flushPersistence()
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        // Accessibility changes are applied when the user returns from System
        // Settings, with no perpetual permission polling while EchoCopy idles.
        shortcutHandler?.refreshConfiguration()
    }

    func applicationShouldHandleReopen(
        _ sender: NSApplication,
        hasVisibleWindows flag: Bool
    ) -> Bool {
        if !flag {
            showMainWindow()
        }
        return true
    }

    func applyWindowBehavior(to window: NSWindow) {
        configureWindow(window)
    }

    private func configureWindow(_ window: NSWindow) {
        if windowDelegate == nil {
            let delegate = MenuBarWindowDelegate()
            delegate.onWindowClosed = { [weak self] closedWindow in
                guard let self else { return }
                if self.mainWindow === closedWindow {
                    self.mainWindow = nil
                }
                self.releaseClosedWindowResources()
            }
            windowDelegate = delegate
        }

        window.delegate = windowDelegate
        window.hidesOnDeactivate = true
        window.level = .floating

        var collectionBehavior = window.collectionBehavior
        collectionBehavior.insert(.canJoinAllSpaces)
        collectionBehavior.insert(.fullScreenAuxiliary)
        collectionBehavior.insert(.transient)
        window.collectionBehavior = collectionBehavior

        window.standardWindowButton(.miniaturizeButton)?.isHidden = true
        window.standardWindowButton(.zoomButton)?.isHidden = true

        // Remove Dock minimization entirely
        window.styleMask.remove(.miniaturizable)
        // AppDelegate owns the window through `mainWindow`. Under Swift ARC,
        // AppKit's legacy self-release-on-close behavior would add a second
        // release after `windowWillClose` clears that strong reference.
        window.isReleasedWhenClosed = false

        self.mainWindow = window

        window.minSize = NSSize(width: 320, height: 400)
        window.maxSize = NSSize(width: 520, height: 860)

        if !hasAppliedPreferredSize {
            let preferredContentSize = NSSize(width: 400, height: 560)
            window.setContentSize(preferredContentSize)
            hasAppliedPreferredSize = true
        }
    }

    private func releaseClosedWindowResources() {
        ClipboardThumbnailCache.shared.removeAll()

        memoryReliefWorkItem?.cancel()
        let workItem = DispatchWorkItem {
            // Large image/history buffers are temporary. Once SwiftUI releases
            // the closed window's view state, return its unused pages
            // to macOS instead of retaining the allocator's high-water mark.
            malloc_zone_pressure_relief(nil, 0)
        }
        memoryReliefWorkItem = workItem
        DispatchQueue.global(qos: .utility).asyncAfter(
            deadline: .now() + 0.5,
            execute: workItem
        )
    }

    @objc func showMainWindow() {
        rememberCurrentExternalApplication()

        if let window = mainWindow {
            configureWindow(window)
            window.makeKeyAndOrderFront(nil)
            NSApp.activate(ignoringOtherApps: true)
            return
        }

        guard let history else { return }

        let rootView = ContentView()
            .environmentObject(history)
            .environmentObject(self)
        let hostingController = NSHostingController(rootView: rootView)
        let window = MenuBarWindow(
            contentRect: NSRect(x: 0, y: 0, width: 400, height: 560),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        window.contentViewController = hostingController
        window.title = "EchoCopy"
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.center()
        configureWindow(window)
        window.makeKeyAndOrderFront(nil)
        NSApp.activate(ignoringOtherApps: true)
    }

    func pasteHistoryItem(_ item: ClipboardItem) {
        rememberCurrentExternalApplication()
        guard PasteboardWriter.write(item, payloadStore: history?.historyStore) else { return }
        mainWindow?.close()
        PasteExecutor.pastePreparedClipboard(into: lastExternalApplication)
    }

    func copyHistoryItem(_ item: ClipboardItem) {
        PasteboardWriter.write(item, payloadStore: history?.historyStore)
    }

    func prepareForHistoryInteraction() {
        rememberCurrentExternalApplication()
    }

    private func rememberCurrentExternalApplication() {
        guard let currentApplication = NSWorkspace.shared.frontmostApplication,
              currentApplication.bundleIdentifier != Bundle.main.bundleIdentifier else {
            return
        }
        lastExternalApplication = currentApplication
    }

    deinit {
        memoryReliefWorkItem?.cancel()
    }
}

// MARK: - UI Views

struct ContentView: View {
    @EnvironmentObject var history: ClipboardHistory
    @EnvironmentObject var appDelegate: AppDelegate
    @State private var searchText = ""

    var filteredItems: [ClipboardItem] {
        let query = searchText.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !query.isEmpty else { return history.items }
        return history.items.filter { $0.searchableText.localizedCaseInsensitiveContains(query) }
    }

    var pinnedItems: [ClipboardItem] {
        filteredItems.filter(\.isPinned)
    }

    var unpinnedItems: [ClipboardItem] {
        filteredItems.filter { !$0.isPinned }
    }

    var body: some View {
        ZStack {
            // Use Material background for a native feel
            VisualEffectView(material: .sidebar, blendingMode: .behindWindow)
                .ignoresSafeArea()

            VStack(spacing: 0) {
                // Compact Header
                VStack(spacing: 10) {
                    HStack(alignment: .center) {
                        Text("EchoCopy")
                            .font(.system(size: 18, weight: .bold, design: .rounded))
                        
                        Spacer()
                        
                        SettingsButton {
                            Image(systemName: "slider.horizontal.3")
                                .font(.system(size: 11, weight: .bold))
                                .foregroundColor(.secondary)
                                .frame(width: 24, height: 24)
                                .background(Color.primary.opacity(0.01))
                        }
                        .buttonStyle(.plain)
                        .help("Settings")
                    }
                    .padding(.horizontal, 12)
                    .padding(.top, 12)

                    // Compact Search bar
                    HStack(spacing: 8) {
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 10, weight: .bold))
                            .foregroundColor(.secondary.opacity(0.6))
                        
                        TextField("Search...", text: $searchText)
                            .textFieldStyle(.plain)
                            .font(.system(size: 12, weight: .medium, design: .rounded))
                        
                        if !searchText.isEmpty {
                            Button { searchText = "" } label: {
                                Image(systemName: "xmark.circle.fill")
                                    .foregroundColor(.secondary.opacity(0.4))
                                    .font(.system(size: 11))
                            }
                            .buttonStyle(.plain)
                        }
                    }
                    .padding(.vertical, 6)
                    .padding(.horizontal, 10)
                    .background(
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.primary.opacity(0.04))
                    )
                    .padding(.horizontal, 10)
                }
                .padding(.bottom, 10)

                if !appDelegate.accessibilityTrusted {
                    AccessibilityGuidanceBanner(appDelegate: appDelegate)
                        .padding(.horizontal, 10)
                        .padding(.bottom, 8)
                }

                if let persistenceError = history.persistenceError {
                    VStack(alignment: .leading, spacing: 8) {
                        HStack(alignment: .top, spacing: 8) {
                            Image(systemName: "lock.trianglebadge.exclamationmark")
                                .foregroundColor(.orange)

                            Text(persistenceError)
                                .font(.system(size: 11, weight: .medium))
                                .foregroundColor(.secondary)
                                .fixedSize(horizontal: false, vertical: true)

                            Spacer(minLength: 0)
                        }

                        if history.canRetryHistoryUnlock {
                            Button("Repair Secure History") {
                                history.retryHistoryUnlock()
                            }
                            .buttonStyle(.bordered)
                            .controlSize(.small)
                        }
                    }
                    .padding(10)
                    .background(Color.orange.opacity(0.1))
                    .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
                    .padding(.horizontal, 10)
                    .padding(.bottom, 8)
                }

                // Content
                if history.items.isEmpty {
                    VStack(spacing: 16) {
                        Spacer()
                        
                        ZStack {
                            Circle()
                                .fill(Color.blue.opacity(0.1))
                                .frame(width: 80, height: 80)
                            
                            Image(systemName: "doc.on.clipboard")
                                .font(.system(size: 32))
                                .foregroundColor(.blue)
                        }

                        VStack(spacing: 4) {
                            Text("Your history is empty")
                                .font(.system(size: 15, weight: .semibold))
                            
                            Text("Copied items will appear here.")
                                .font(.system(size: 13))
                                .foregroundColor(.secondary)
                        }

                        Spacer()
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else if filteredItems.isEmpty {
                    VStack(spacing: 12) {
                        Spacer()
                        Image(systemName: "magnifyingglass")
                            .font(.system(size: 32))
                            .foregroundColor(.secondary.opacity(0.5))

                        Text("No matches found")
                            .font(.system(size: 15, weight: .medium))
                            .foregroundColor(.secondary)

                        Button("Clear Search") {
                            searchText = ""
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                        Spacer()
                    }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)
                } else {
                    ScrollView {
                        LazyVStack(spacing: 4) {
                            if !pinnedItems.isEmpty {
                                SectionHeader(title: "Pinned")
                                    .padding(.horizontal, 12)
                                ForEach(pinnedItems) { item in
                                    ClipboardItemRow(
                                        item: item,
                                        history: history,
                                        onPaste: appDelegate.pasteHistoryItem
                                    )
                                }
                                .padding(.horizontal, 4)
                                
                                if !unpinnedItems.isEmpty {
                                    SectionHeader(title: "Recent")
                                        .padding(.horizontal, 12)
                                        .padding(.top, 8)
                                }
                            }

                            ForEach(unpinnedItems) { item in
                                ClipboardItemRow(
                                    item: item,
                                    history: history,
                                    onPaste: appDelegate.pasteHistoryItem
                                )
                            }
                            .padding(.horizontal, 4)
                        }
                        .padding(.vertical, 8)
                    }
                }

                // Footer
                HStack {
                    Menu {
                        Button(role: .destructive) {
                            history.clearHistory()
                        } label: {
                            Label("Clear All History", systemImage: "trash")
                        }
                        
                        Button {
                            history.clearUnpinnedHistory()
                        } label: {
                            Label("Clear Unpinned Only", systemImage: "pin.slash")
                        }
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 12))
                            .foregroundColor(.secondary)
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help("Clear options")

                    Spacer()

                    Text("\(history.items.count) items")
                        .font(.system(size: 11, weight: .medium))
                        .foregroundColor(.secondary)
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 10)
                .background(VisualEffectView(material: .titlebar, blendingMode: .withinWindow).opacity(0.5))
                .borderTop()
            }
        }
        .frame(minWidth: 320, minHeight: 400)
    }
}

struct AccessibilityGuidanceBanner: View {
    @ObservedObject var appDelegate: AppDelegate
    @State private var showSetupSteps = true

    private var currentAppPath: String {
        Bundle.main.bundleURL.path
    }

    @ViewBuilder
    private func setupStep(_ number: Int, _ title: String, _ detail: String) -> some View {
        HStack(alignment: .top, spacing: 7) {
            Image(systemName: "\(number).circle.fill")
                .foregroundColor(.orange)
                .font(.system(size: 13))

            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.system(size: 11, weight: .semibold))

                Text(detail)
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "hand.raised.fill")
                    .foregroundColor(.orange)

                VStack(alignment: .leading, spacing: 3) {
                    Text("Finish Accessibility setup")
                        .font(.system(size: 12, weight: .semibold))

                    Text(
                        "This is a one-time setup for the current signed EchoCopy app. The old denied row cannot authorize this copy."
                    )
                    .font(.system(size: 11))
                    .foregroundColor(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                }

                Spacer(minLength: 0)
            }

            Button(showSetupSteps ? "Hide setup steps" : "Show setup steps") {
                withAnimation(.easeInOut(duration: 0.15)) {
                    showSetupSteps.toggle()
                }
            }
            .buttonStyle(.link)
            .controlSize(.small)

            if showSetupSteps {
                VStack(alignment: .leading, spacing: 7) {
                    setupStep(
                        1,
                        "Open Privacy & Security → Accessibility",
                        "Use the button below to open the correct pane."
                    )
                    setupStep(
                        2,
                        "Clear any old denied EchoCopy row",
                        "If the old row is still present, select it and click −. If you already deleted it, continue to the next step."
                    )
                    setupStep(
                        3,
                        "Add this current app",
                        "Click +. If EchoCopy is not listed, press ⌘⇧G in the picker and use the path shown below."
                    )
                    Text(currentAppPath)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundColor(.secondary)
                        .textSelection(.enabled)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.leading, 20)
                    setupStep(
                        4,
                        "Turn EchoCopy on",
                        "Select the newly added row, enable its switch, then return here. EchoCopy will refresh automatically."
                    )

                    HStack(spacing: 8) {
                        Button("Open Accessibility Settings") {
                            _ = appDelegate.openAccessibilitySettings()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)

                        Button("Show EchoCopy in Finder") {
                            appDelegate.revealCurrentAppInFinder()
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
                .padding(.leading, 2)
            }
        }
        .padding(10)
        .background(Color.orange.opacity(0.1))
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
    }
}

// MARK: - Visual Effect View
struct VisualEffectView: NSViewRepresentable {
    let material: NSVisualEffectView.Material
    let blendingMode: NSVisualEffectView.BlendingMode

    func makeNSView(context: Context) -> NSVisualEffectView {
        let view = NSVisualEffectView()
        view.material = material
        view.blendingMode = blendingMode
        view.state = .active
        return view
    }

    func updateNSView(_ nsView: NSVisualEffectView, context: Context) {
        nsView.material = material
        nsView.blendingMode = blendingMode
    }
}

// MARK: - Helper Extensions

extension View {
    func borderTop() -> some View {
        self.overlay(alignment: .top) {
            Divider()
        }
    }
}

enum PasteboardWriter {
    @MainActor
    @discardableResult
    static func write(
        _ item: ClipboardItem,
        to pasteboard: NSPasteboard = .general,
        writeTracker: PasteboardWriteTracker = .shared,
        payloadStore: EncryptedHistoryStore? = nil
    ) -> Bool {
        let didWrite: Bool

        switch item.contentType {
        case .url where URL(string: item.content)?.isFileURL == true:
            // Older versions stored Finder file URLs as ordinary links.
            guard let url = URL(string: item.content) else { return false }
            pasteboard.clearContents()
            didWrite = pasteboard.writeObjects([url as NSURL])
        case .text, .url:
            pasteboard.clearContents()
            didWrite = pasteboard.setString(item.content, forType: .string)
            if let rtfBase64 = item.rtfContent,
               let rtfData = Data(base64Encoded: rtfBase64) {
                pasteboard.setData(rtfData, forType: .rtf)
            }
        case .image:
            guard let data = item.imageData(using: payloadStore) else {
                return false
            }
            return writeImageData(data, to: pasteboard, writeTracker: writeTracker)
        case .file:
            let url = URL(string: item.content).flatMap { $0.isFileURL ? $0 : nil }
                ?? URL(fileURLWithPath: item.content)
            pasteboard.clearContents()
            didWrite = pasteboard.writeObjects([url as NSURL])
        }

        if didWrite {
            writeTracker.recordInternalWrite(changeCount: pasteboard.changeCount)
        }

        return didWrite
    }

    @MainActor
    @discardableResult
    static func writeImageData(
        _ data: Data,
        to pasteboard: NSPasteboard = .general,
        writeTracker: PasteboardWriteTracker = .shared
    ) -> Bool {
        guard let pasteboardType = imagePasteboardType(for: data) else {
            return false
        }

        pasteboard.clearContents()
        let didWrite = pasteboard.setData(data, forType: pasteboardType)
        if didWrite {
            writeTracker.recordInternalWrite(changeCount: pasteboard.changeCount)
        }
        return didWrite
    }

    private static func imagePasteboardType(for data: Data) -> NSPasteboard.PasteboardType? {
        guard let imageSource = CGImageSourceCreateWithData(data as CFData, nil),
              let typeIdentifier = CGImageSourceGetType(imageSource) else {
            return nil
        }

        return NSPasteboard.PasteboardType(typeIdentifier as String)
    }
}

struct SectionHeader: View {
    let title: String

    var body: some View {
        Text(title.uppercased())
            .font(.system(size: 11, weight: .semibold))
            .foregroundColor(.secondary)
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.horizontal, 4)
            .padding(.top, 6)
            .padding(.bottom, 2)
    }
}

struct ClipboardImagePreview: View {
    let item: ClipboardItem
    let payloadStore: EncryptedHistoryStore?
    var height: CGFloat = 72

    @State private var thumbnail: CGImage?
    @State private var hasRequestedThumbnail = false

    var body: some View {
        ZStack {
            Color.primary.opacity(0.03)

            if let thumbnail {
                Image(decorative: thumbnail, scale: 1)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
            } else {
                Image(systemName: "photo")
                    .font(.system(size: 24, weight: .medium))
                    .foregroundColor(.secondary.opacity(0.45))
            }
        }
        .frame(maxWidth: .infinity)
        .frame(height: height)
        .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .stroke(Color.primary.opacity(0.1), lineWidth: 0.5)
        )
        .accessibilityLabel("Clipboard image preview")
        .onAppear {
            guard !hasRequestedThumbnail else { return }
            hasRequestedThumbnail = true

            let item = item
            let payloadStore = payloadStore
            ClipboardThumbnailCache.shared.load(
                itemID: item.id,
                imageData: { item.imageData(using: payloadStore) }
            ) { image in
                thumbnail = image
            }
        }
        .onDisappear {
            // Visible rows may retain their SwiftUI state after leaving a lazy
            // stack. Release that reference and let the bounded cache own it.
            thumbnail = nil
            hasRequestedThumbnail = false
        }
    }
}

struct ClipboardItemRow: View {
    @EnvironmentObject private var appDelegate: AppDelegate
    let item: ClipboardItem
    let history: ClipboardHistory
    let onPaste: (ClipboardItem) -> Void
    @State private var isHovered = false
    @State private var isRevealed = false

    private var isPotentialPassword: Bool {
        item.isPotentialPassword
    }

    private var isBlurred: Bool {
        isPotentialPassword && !isRevealed
    }

    var contentIcon: String {
        if isPotentialPassword {
            return "key.fill"
        }
        switch item.contentType {
        case .text: return "doc.text"
        case .image: return "photo"
        case .url: return "link"
        case .file: return "doc"
        }
    }

    var iconColor: Color {
        if isPotentialPassword {
            return .gray
        }
        switch item.contentType {
        case .text: return .blue
        case .image: return .purple
        case .url: return .orange
        case .file: return .green
        }
    }

    var contentPreview: String {
        item.listPreview
    }

    var contentTypeLabel: String {
        switch item.contentType {
        case .text: return "Text"
        case .image: return "Image"
        case .url: return "Link"
        case .file: return "File"
        }
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            if item.contentType == .image {
                HStack(spacing: 10) {
                    ClipboardImagePreview(
                        item: item,
                        payloadStore: history.historyStore,
                        height: 72
                    )
                    .frame(width: 112)

                    VStack(alignment: .leading, spacing: 3) {
                        Text(item.filename ?? "Screenshot")
                            .font(.system(size: 12, weight: .semibold, design: .rounded))
                            .foregroundColor(.primary)
                            .lineLimit(1)

                        Text("Image · \(item.timestamp.formatted(date: .omitted, time: .shortened))")
                            .font(.system(size: 10, weight: .medium))
                            .foregroundColor(.secondary)
                    }

                    Spacer(minLength: 4)

                    pinButton
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 6)
            } else {
                // Compact Text/URL/File Layout
                HStack(spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 6, style: .continuous)
                            .fill(iconColor.opacity(0.1))
                        
                        Image(systemName: contentIcon)
                            .foregroundColor(iconColor)
                            .font(.system(size: 11, weight: .bold))
                    }
                    .frame(width: 28, height: 28)

                    VStack(alignment: .leading, spacing: 2) {
                        Text(contentPreview)
                            .font(.system(size: 12, weight: .medium, design: .rounded))
                            .foregroundColor(.primary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                            .sensitiveConcealment(isBlurred)

                        HStack(spacing: 4) {
                            Text(item.timestamp.formatted(date: .omitted, time: .shortened))

                            if isPotentialPassword {
                                Text("·")
                                Text("Potential password")
                            }
                        }
                        .font(.system(size: 10, weight: .medium))
                        .foregroundColor(.secondary)
                        .lineLimit(1)
                    }

                    Spacer(minLength: 4)

                    if isPotentialPassword {
                        RowAccessoryButton(
                            systemImage: isRevealed ? "eye.slash" : "eye",
                            tint: .secondary,
                            help: isRevealed ? "Hide potential password" : "Reveal potential password",
                            background: isHovered || isRevealed ? Color.primary.opacity(0.06) : nil,
                            action: { isRevealed.toggle() }
                        )
                    }

                    pinButton
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
            }
        }
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(isHovered ? Color.primary.opacity(0.05) : Color.clear)
        )
        .padding(.horizontal, 4)
        .onHover { hovering in
            withAnimation(.easeInOut(duration: 0.1)) {
                isHovered = hovering
            }
        }
        .contentShape(Rectangle())
        .onTapGesture {
            pasteItem()
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel(isBlurred ? "Hidden potential password" : "\(contentTypeLabel): \(contentPreview)")
        .accessibilityHint("Pastes this item into the previous app")
        .accessibilityAddTraits(.isButton)
        .accessibilityAction {
            pasteItem()
        }
        .accessibilityAction(named: item.isPinned ? "Unpin" : "Pin") {
            history.togglePin(for: item)
        }
        .accessibilityActions {
            if isPotentialPassword {
                Button(isRevealed ? "Hide" : "Reveal") { isRevealed.toggle() }
            }
        }
        .contextMenu {
            if isPotentialPassword {
                Button {
                    isRevealed.toggle()
                } label: {
                    Label(isRevealed ? "Hide" : "Reveal", systemImage: isRevealed ? "eye.slash" : "eye")
                }
            }

            Button {
                pasteItem()
            } label: {
                Label("Paste into Previous App", systemImage: "doc.on.clipboard")
            }

            Button {
                appDelegate.copyHistoryItem(item)
            } label: {
                Label("Copy to Clipboard", systemImage: "doc.on.doc")
            }

            Button {
                history.togglePin(for: item)
            } label: {
                Label(item.isPinned ? "Unpin" : "Pin", systemImage: item.isPinned ? "pin.slash" : "pin")
            }

            Divider()

            Button(role: .destructive) {
                history.removeItem(id: item.id)
            } label: {
                Label("Delete", systemImage: "trash")
            }
        }
    }

    private var pinButton: some View {
        RowAccessoryButton(
            systemImage: item.isPinned ? "pin.fill" : "pin",
            tint: item.isPinned ? .orange : .secondary,
            help: item.isPinned ? "Unpin" : "Pin",
            background: item.isPinned ? Color.orange.opacity(0.12) : Color.primary.opacity(0.06),
            action: { history.togglePin(for: item) }
        )
        // Reserve the slot so hovering never re-truncates the preview text.
        .opacity(isHovered || item.isPinned ? 1 : 0)
        .allowsHitTesting(isHovered || item.isPinned)
    }

    private func pasteItem() {
        onPaste(item)
    }
}

/// Small borderless icon button shared by history rows so the reveal and pin
/// controls keep identical hit targets, glyph sizes and hover treatment.
struct RowAccessoryButton: View {
    let systemImage: String
    let tint: Color
    let help: String
    var background: Color? = nil
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(tint)
                .frame(width: 22, height: 22)
                .background(Circle().fill(background ?? Color.clear))
                .contentShape(Circle())
        }
        .buttonStyle(.plain)
        .help(help)
    }
}

extension View {
    /// Frosts sensitive text in place. The blur is clipped to the text's own
    /// frame so it never smears into neighbouring rows, labels or buttons.
    func sensitiveConcealment(_ isConcealed: Bool) -> some View {
        self
            .blur(radius: isConcealed ? 4 : 0, opaque: false)
            .clipShape(RoundedRectangle(cornerRadius: 4, style: .continuous))
            .background(
                RoundedRectangle(cornerRadius: 4, style: .continuous)
                    .fill(Color.primary.opacity(isConcealed ? 0.06 : 0))
            )
            .animation(.easeInOut(duration: 0.15), value: isConcealed)
    }
}

// MARK: - Settings View

struct SettingsView: View {
    @EnvironmentObject var history: ClipboardHistory
    @EnvironmentObject var appDelegate: AppDelegate
    @AppStorage(ScreenshotCaptureCoordinator.automaticClipboardPreferenceKey)
    private var automaticallyCopyScreenshots = false
    @AppStorage(ScreenshotFloatingThumbnailController.preferenceKey)
    private var showFloatingScreenshotPreview = true
    @AppStorage(ScreenCaptureFileMonitor.preferenceKey)
    private var automaticallyCopyRecordings = false
    @State private var selectedTab = 0

    private var excludedAppNames: [String] {
        Array(Set(history.excludedApps.map(appName(from:)))).sorted()
    }

    var body: some View {
        TabView(selection: $selectedTab) {
            generalTab
                .tabItem {
                    Label("General", systemImage: "gearshape")
                }
                .tag(0)

            exclusionsTab
                .tabItem {
                    Label("Exclusions", systemImage: "shield")
                }
                .tag(1)
        }
        .frame(width: 520, height: 560)
    }

    private var generalTab: some View {
        Form {
            if !appDelegate.accessibilityTrusted {
                Section {
                    AccessibilityGuidanceBanner(appDelegate: appDelegate)
                        .listRowInsets(EdgeInsets(top: 6, leading: 6, bottom: 6, trailing: 6))
                }
            }

            Section {
                Toggle(isOn: $automaticallyCopyScreenshots) {
                    SettingsLabel(
                        "Add standard screenshots to EchoCopy",
                        detail: "Shift-Command-3 and Shift-Command-4 captures are copied to your clipboard immediately for instant pasting, while still saving to your Screenshot location."
                    )
                }

                Toggle(isOn: $showFloatingScreenshotPreview) {
                    SettingsLabel(
                        "Show floating screenshot preview",
                        detail: "A small thumbnail appears in the bottom-right corner after each capture."
                    )
                }
                .disabled(!automaticallyCopyScreenshots)

                if let monitor = appDelegate.screenshotFileMonitor {
                    ScreenRecordingStatusView(monitor: monitor)
                }
            } header: {
                Text("Screenshots")
            } footer: {
                SettingsFooter("Uses Accessibility permission for instant copying. Saved screenshots from other capture tools are also picked up automatically.")
            }

            Section {
                Toggle(isOn: $automaticallyCopyRecordings) {
                    SettingsLabel(
                        "Copy completed screen recordings",
                        detail: "New recordings in your Screenshot save folder are copied as video file attachments after saving. Folder access may be required."
                    )
                }

                if let monitor = appDelegate.recordingMonitor {
                    ScreenRecordingStatusView(monitor: monitor)
                }
            } header: {
                Text("Screen Recordings")
            } footer: {
                SettingsFooter("Video files themselves are not encrypted by EchoCopy.")
            }

            Section {
                Label {
                    Text("Saved history, including images and rich text, is encrypted with AES-256-GCM. Its key is kept in macOS Keychain.")
                        .fixedSize(horizontal: false, vertical: true)
                } icon: {
                    Image(systemName: "lock.shield")
                        .foregroundColor(.accentColor)
                }
            } header: {
                Text("History Privacy")
            } footer: {
                SettingsFooter("The system clipboard and separately saved screenshot files are outside this encryption.")
            }
        }
        .formStyle(.grouped)
    }

    private var exclusionsTab: some View {
        Form {
            Section {
                if excludedAppNames.isEmpty {
                    HStack {
                        Spacer()
                        VStack(spacing: 6) {
                            Image(systemName: "shield")
                                .font(.system(size: 22))
                                .foregroundColor(.secondary.opacity(0.6))
                            Text("No excluded apps")
                                .foregroundColor(.secondary)
                        }
                        .padding(.vertical, 16)
                        Spacer()
                    }
                } else {
                    ForEach(excludedAppNames, id: \.self) { name in
                        HStack(spacing: 8) {
                            Image(systemName: "shield.fill")
                                .foregroundColor(.accentColor)
                                .font(.system(size: 12))
                                .frame(width: 16)

                            Text(name)
                                .lineLimit(1)
                                .truncationMode(.middle)

                            Spacer()

                            Button {
                                removeExcludedApps(named: name)
                            } label: {
                                Image(systemName: "minus.circle.fill")
                                    .foregroundColor(.red)
                            }
                            .buttonStyle(.plain)
                            .help("Remove from exclusion list")
                            .accessibilityLabel("Remove \(name)")
                        }
                    }
                }
            } header: {
                Text("Excluded Apps")
            } footer: {
                SettingsFooter("Clipboard content copied from these apps is never saved to history.")
            }

            Section {
                HStack(spacing: 8) {
                    Button("Choose Application…") {
                        chooseApplicationToExclude()
                    }

                    if let currentApp = NSWorkspace.shared.frontmostApplication,
                       let bundleID = currentApp.bundleIdentifier,
                       bundleID != Bundle.main.bundleIdentifier,
                       !history.excludedApps.contains(bundleID) {
                        Button("Exclude \(currentApp.localizedName ?? "Current App")") {
                            history.addExcludedApp(bundleID)
                        }
                    }
                }
            } header: {
                Text("Add App to Exclude")
            } footer: {
                SettingsFooter("Choose an installed app—no bundle ID lookup required.")
            }
        }
        .formStyle(.grouped)
    }

    private func removeExcludedApps(named name: String) {
        let matchingBundleIDs = history.excludedApps.filter {
            appName(from: $0) == name
        }
        for bundleID in matchingBundleIDs {
            history.removeExcludedApp(bundleID)
        }
    }

    private func chooseApplicationToExclude() {
        let panel = NSOpenPanel()
        panel.title = "Choose an app to exclude"
        panel.prompt = "Exclude App"
        panel.allowedContentTypes = [.application]
        panel.allowsMultipleSelection = false
        panel.canChooseDirectories = false
        panel.canChooseFiles = true

        guard panel.runModal() == .OK,
              let appURL = panel.url,
              let bundleID = Bundle(url: appURL)?.bundleIdentifier else {
            return
        }
        history.addExcludedApp(bundleID)
    }

    private func appName(from bundleID: String) -> String {
        // Try to get friendly name for known apps
        let knownApps: [String: String] = [
            "com.1password.1password": "1Password",
            "com.agilebits.onepassword7": "1Password 7",
            "com.lastpass.LastPass": "LastPass",
            "com.bitwarden.desktop": "Bitwarden",
            "com.dashlane.Dashlane": "Dashlane",
            "com.keeper.KeeperPasswordManager": "Keeper",
            "com.nordpass.NordPass": "NordPass",
            "com.apple.keychainaccess": "Keychain Access",
            "com.apple.Passwords": "Passwords",
            "com.apple.passwords": "Passwords"
        ]

        return knownApps[bundleID] ?? bundleID
    }
}

// MARK: - App

@main
struct EchoCopyApp: App {
    @StateObject private var history: ClipboardHistory
    private let clipboardMonitor: ClipboardMonitor
    @NSApplicationDelegateAdaptor(AppDelegate.self) private var appDelegate

    var body: some Scene {
        Settings {
            SettingsView()
                .environmentObject(history)
                .environmentObject(appDelegate)
        }
    }

    init() {
        let historyInstance = ClipboardHistory()
        _history = StateObject(wrappedValue: historyInstance)

        let monitor = ClipboardMonitor(history: historyInstance)
        clipboardMonitor = monitor

        // Set up app delegate references before starting monitor
        appDelegate.history = historyInstance

        // Start monitoring clipboard changes
        monitor.start()
    }
}

/// Toggle label with a primary title and a secondary explanation beneath it,
/// matching the layout of System Settings rows.
struct SettingsLabel: View {
    let title: String
    let detail: String

    init(_ title: String, detail: String) {
        self.title = title
        self.detail = detail
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(title)
            Text(detail)
                .font(.system(size: 11))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

struct SettingsFooter: View {
    let text: String

    init(_ text: String) {
        self.text = text
    }

    var body: some View {
        Text(text)
            .font(.system(size: 11))
            .foregroundColor(.secondary)
            .fixedSize(horizontal: false, vertical: true)
    }
}

struct ScreenRecordingStatusView: View {
    @ObservedObject var monitor: ScreenCaptureFileMonitor
    var body: some View {
        if !monitor.status.isEmpty {
            Text(monitor.status)
                .font(.system(size: 11))
                .foregroundColor(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}
