import AppKit
import Foundation
import UniformTypeIdentifiers

struct LauncherTab: Identifiable, Codable, Equatable {
    var id: UUID
    var title: String
    var colorHex: String
    var hotKeyNumber: Int?
    var items: [LauncherItem]

    init(id: UUID = UUID(), title: String, colorHex: String, hotKeyNumber: Int? = nil, items: [LauncherItem] = []) {
        self.id = id
        self.title = title
        self.colorHex = colorHex
        self.hotKeyNumber = hotKeyNumber
        self.items = items
    }

    private enum CodingKeys: String, CodingKey {
        case id, title, colorHex, colorName, hotKeyNumber, items
    }

    // Tolerant decoding: accept the new `colorHex`, or migrate the old `colorName`.
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        id = try container.decode(UUID.self, forKey: .id)
        title = try container.decode(String.self, forKey: .title)
        hotKeyNumber = try container.decodeIfPresent(Int.self, forKey: .hotKeyNumber)
        items = try container.decodeIfPresent([LauncherItem].self, forKey: .items) ?? []

        if let hex = try container.decodeIfPresent(String.self, forKey: .colorHex) {
            colorHex = hex
        } else if let name = try container.decodeIfPresent(String.self, forKey: .colorName) {
            colorHex = Self.legacyHex(forName: name)
        } else {
            colorHex = "#2254A4"
        }
    }

    func encode(to encoder: Encoder) throws {
        var container = encoder.container(keyedBy: CodingKeys.self)
        try container.encode(id, forKey: .id)
        try container.encode(title, forKey: .title)
        try container.encode(colorHex, forKey: .colorHex)
        try container.encodeIfPresent(hotKeyNumber, forKey: .hotKeyNumber)
        try container.encode(items, forKey: .items)
    }

    private static func legacyHex(forName name: String) -> String {
        switch name {
        case "teal": return "#30B0C7"
        case "green": return "#34C759"
        case "orange": return "#FF9500"
        case "pink": return "#FF2D55"
        case "indigo": return "#5856D6"
        default: return "#2254A4"
        }
    }
}

struct LauncherItem: Identifiable, Codable, Equatable {
    enum Kind: String, Codable {
        case application
        case file
        case folder
        case url
    }

    var id: UUID
    var title: String
    var kind: Kind
    var url: URL
    var bookmarkData: Data?
    /// A user-supplied name that overrides the live filesystem name.
    var customName: String?

    init(id: UUID = UUID(), title: String, kind: Kind, url: URL, bookmarkData: Data? = nil, customName: String? = nil) {
        self.id = id
        self.title = title
        self.kind = kind
        self.url = url
        self.bookmarkData = bookmarkData
        self.customName = customName
    }
}

extension LauncherItem {
    /// Resolves the security-scoped bookmark to its current on-disk location. `.withoutMounting`
    /// avoids triggering volume mounts or hydration of on-demand cloud files (OneDrive, iCloud).
    func resolveBookmark() -> URL {
        guard let bookmarkData else { return url }

        var isStale = false
        if let resolved = try? URL(
            resolvingBookmarkData: bookmarkData,
            options: [.withoutUI, .withoutMounting],
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        ) {
            return resolved
        }

        return url
    }

    /// Freshly reads the localized filesystem name (nil for URLs or if unreadable).
    func readLiveName() -> String? {
        guard kind != .url else { return nil }
        return try? resolveBookmark().resourceValues(forKeys: [.localizedNameKey]).localizedName
    }

    // These read through a shared cache so repeated SwiftUI renders don't re-resolve bookmarks
    // or stat the file system — important for on-demand cloud files that would otherwise cause
    // a File Provider round-trip on every redraw. The cache is cleared each time the launcher
    // is shown (see FloatingLauncherController.present()), so renamed/removed items refresh.
    var resolvedURL: URL { LauncherMetadataCache.shared.resolvedURL(for: self) }
    var icon: NSImage { LauncherMetadataCache.shared.icon(for: self) }
    var liveName: String? { LauncherMetadataCache.shared.liveName(for: self) }
    var exists: Bool { LauncherMetadataCache.shared.exists(for: self) }
    /// Set when the item lives on a network share.
    var networkLocation: NetworkLocation? { LauncherMetadataCache.shared.networkLocation(for: self) }
    /// True for a network item whose share isn't mounted right now.
    var isOffline: Bool { networkLocation != nil && LauncherMetadataCache.shared.mountPoint(for: self) == nil }

    /// What to show under the icon: a manual rename wins, otherwise the current filesystem
    /// name, otherwise the name captured when the item was added.
    var displayName: String { customName ?? liveName ?? title }
}

/// Caches per-item filesystem metadata (resolved location, existence, icon, name) so the grid
/// can re-render freely without repeatedly resolving bookmarks or stat-ing files — which is
/// especially costly for on-demand cloud storage. Cleared when the launcher is shown, so a
/// single showing does at most one lookup per item while renamed/removed items still refresh.
final class LauncherMetadataCache {
    static let shared = LauncherMetadataCache()

    private var resolvedURLs: [UUID: URL] = [:]
    private var existence: [UUID: Bool] = [:]
    private var liveNames: [UUID: String?] = [:]
    private var icons: [UUID: NSImage] = [:]
    // Network items are never looked up on disk from the main thread: a server that has
    // stopped responding would freeze the app.
    private var networkLocations: [UUID: NetworkLocation?] = [:] // fixed per item, never cleared
    private var mountPoints: [UUID: String?] = [:]
    private var networkIcons: [UUID: NSImage] = [:] // kept so an unmounted item keeps its icon
    private var iconLoads: Set<UUID> = []

    static let networkItemsChanged = Notification.Name("LauncherNetworkItemsChanged")

    init() {
        let center = NSWorkspace.shared.notificationCenter
        for name in [NSWorkspace.didMountNotification, NSWorkspace.didUnmountNotification] {
            center.addObserver(forName: name, object: nil, queue: .main) { [weak self] _ in
                self?.invalidate()
                NotificationCenter.default.post(name: Self.networkItemsChanged, object: nil)
            }
        }
    }

    func invalidate() {
        resolvedURLs.removeAll()
        existence.removeAll()
        liveNames.removeAll()
        icons.removeAll()
        mountPoints.removeAll()
    }

    func networkLocation(for item: LauncherItem) -> NetworkLocation? {
        if let cached = networkLocations[item.id] { return cached }
        let location = NetworkLocation(item: item)
        networkLocations.updateValue(location, forKey: item.id)
        return location
    }

    func mountPoint(for item: LauncherItem) -> String? {
        if let cached = mountPoints[item.id] { return cached }
        let mountPoint = networkLocation(for: item)?.mountPoint()
        mountPoints.updateValue(mountPoint, forKey: item.id)
        return mountPoint
    }

    /// The item's real icon once it has been read in the background, else a generic one.
    private func networkIcon(for item: LauncherItem, at location: NetworkLocation) -> NSImage {
        if let icon = networkIcons[item.id] { return icon }
        if let mountPoint = mountPoint(for: item), iconLoads.insert(item.id).inserted {
            let path = location.itemURL(mountedAt: mountPoint).path
            DispatchQueue.global(qos: .utility).async { [weak self] in
                let icon = FileManager.default.fileExists(atPath: path) ? NSWorkspace.shared.icon(forFile: path) : nil
                DispatchQueue.main.async {
                    guard let self else { return }
                    self.iconLoads.remove(item.id)
                    guard let icon else { return }
                    self.networkIcons[item.id] = icon
                    NotificationCenter.default.post(name: Self.networkItemsChanged, object: nil)
                }
            }
        }
        switch item.kind {
        case .folder: return NSWorkspace.shared.icon(for: .folder)
        case .application: return NSWorkspace.shared.icon(for: .applicationBundle)
        default: return NSWorkspace.shared.icon(for: UTType(filenameExtension: item.url.pathExtension) ?? .data)
        }
    }

    func resolvedURL(for item: LauncherItem) -> URL {
        if let cached = resolvedURLs[item.id] { return cached }
        let url: URL
        if let location = networkLocation(for: item) {
            url = mountPoint(for: item).map(location.itemURL(mountedAt:)) ?? item.url
        } else {
            url = item.resolveBookmark()
        }
        resolvedURLs[item.id] = url
        return url
    }

    func exists(for item: LauncherItem) -> Bool {
        if networkLocation(for: item) != nil { return true } // shown even when unmounted
        if let cached = existence[item.id] { return cached }
        let value = item.kind == .url ? true : FileManager.default.fileExists(atPath: resolvedURL(for: item).path)
        existence[item.id] = value
        return value
    }

    func icon(for item: LauncherItem) -> NSImage {
        if let location = networkLocation(for: item) { return networkIcon(for: item, at: location) }
        if let cached = icons[item.id] { return cached }
        let image = item.kind == .url
            ? NSWorkspace.shared.icon(for: .url)
            : NSWorkspace.shared.icon(forFile: resolvedURL(for: item).path)
        icons[item.id] = image
        return image
    }

    func liveName(for item: LauncherItem) -> String? {
        if networkLocation(for: item) != nil { return nil }
        if let cached = liveNames[item.id] { return cached }
        let name = item.readLiveName()
        liveNames[item.id] = name
        return name
    }
}

extension LauncherTab {
    var color: NSColor {
        NSColor(hex: colorHex) ?? .controlAccentColor
    }
}

extension NSColor {
    /// Parses `#RGB`, `#RRGGBB`, or `#RRGGBBAA` (with or without the leading `#`).
    convenience init?(hex: String) {
        var string = hex.trimmingCharacters(in: .whitespacesAndNewlines)
        if string.hasPrefix("#") { string.removeFirst() }

        if string.count == 3 {
            string = string.map { "\($0)\($0)" }.joined()
        }

        guard let value = UInt64(string, radix: 16) else { return nil }

        let r, g, b, a: CGFloat
        switch string.count {
        case 6:
            r = CGFloat((value & 0xFF0000) >> 16) / 255
            g = CGFloat((value & 0x00FF00) >> 8) / 255
            b = CGFloat(value & 0x0000FF) / 255
            a = 1
        case 8:
            r = CGFloat((value & 0xFF000000) >> 24) / 255
            g = CGFloat((value & 0x00FF0000) >> 16) / 255
            b = CGFloat((value & 0x0000FF00) >> 8) / 255
            a = CGFloat(value & 0x000000FF) / 255
        default:
            return nil
        }

        self.init(srgbRed: r, green: g, blue: b, alpha: a)
    }

    /// `#RRGGBB` in sRGB, used when persisting tab colors.
    var hexString: String {
        guard let rgb = usingColorSpace(.sRGB) else { return "#2254A4" }
        let r = Int(round(rgb.redComponent * 255))
        let g = Int(round(rgb.greenComponent * 255))
        let b = Int(round(rgb.blueComponent * 255))
        return String(format: "#%02X%02X%02X", r, g, b)
    }
}
