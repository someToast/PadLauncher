import AppKit
import NetFS
import UniformTypeIdentifiers

/// Where a launcher item on a network share lives, read from its bookmark without any I/O.
struct NetworkLocation {
    /// The share's address, e.g. `smb://server/Share`.
    let shareURL: URL
    /// The item's path inside the share.
    let relativePath: String

    /// Nil unless the item was saved from a network volume.
    init?(item: LauncherItem) {
        guard item.kind != .url, let bookmark = item.bookmarkData,
              let values = URL.resourceValues(forKeys: [.volumeURLKey, .volumeIsLocalKey], fromBookmarkData: bookmark),
              values.volumeIsLocal == false,
              let shareURL = Self.shareURL(inBookmark: bookmark) else { return nil }
        self.shareURL = shareURL

        let path = item.url.path
        if let root = values.volume?.path, path == root || path.hasPrefix(root + "/") {
            relativePath = String(path.dropFirst(root.count + 1))
        } else {
            relativePath = path.split(separator: "/").dropFirst(2).joined(separator: "/")
        }
    }

    /// The bookmark stores the server address, but `volumeURLForRemounting` doesn't return it.
    /// Bookmark values are laid out as [UInt32 length][UInt32 type][bytes], little-endian.
    private static func shareURL(inBookmark data: Data) -> URL? {
        for scheme in ["smb://", "afp://", "nfs://", "http://", "https://", "ftp://", "cifs://"] {
            guard let range = data.range(of: Data(scheme.utf8)), range.lowerBound - data.startIndex >= 8 else { continue }
            let header = data[(range.lowerBound - 8)..<(range.lowerBound - 4)]
            let length = header.reversed().reduce(0) { $0 << 8 | Int($1) }
            guard length > scheme.count, length <= data.endIndex - range.lowerBound,
                  let string = String(data: data[range.lowerBound..<(range.lowerBound + length)], encoding: .utf8),
                  let url = URL(string: string) else { continue }
            return url
        }
        return nil
    }

    /// Where the share is mounted now. Reads the kernel's cached mount table, so it never
    /// contacts the server and can't block on one that isn't responding.
    func mountPoint() -> String? {
        var mounts: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&mounts, MNT_NOWAIT)
        guard count > 0, let mounts else { return nil }
        defer { free(mounts) }

        let wanted = Self.identity(host: shareURL.host(percentEncoded: false), path: shareURL.path)
        for index in 0..<Int(count) {
            let source = withUnsafeBytes(of: &mounts[index].f_mntfromname) { Self.string($0) }
            let candidate: String
            if source.hasPrefix("//") { // smbfs: //user@server/Share
                guard let url = URL(string: "smb:" + source) else { continue }
                candidate = Self.identity(host: url.host(percentEncoded: false), path: url.path)
            } else if let url = URL(string: source), url.host != nil { // afp, webdav
                candidate = Self.identity(host: url.host(percentEncoded: false), path: url.path)
            } else if let colon = source.firstIndex(of: ":") { // nfs: server:/export
                candidate = Self.identity(host: String(source[..<colon]), path: String(source[source.index(after: colon)...]))
            } else {
                continue
            }
            if candidate == wanted {
                return withUnsafeBytes(of: &mounts[index].f_mntonname) { Self.string($0) }
            }
        }
        return nil
    }

    func itemURL(mountedAt mountPoint: String) -> URL {
        let root = URL(fileURLWithPath: mountPoint, isDirectory: true)
        return relativePath.isEmpty ? root : root.appendingPathComponent(relativePath)
    }

    private static func identity(host: String?, path: String) -> String {
        let share = path.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return "\(host ?? "")/\(share)".precomposedStringWithCanonicalMapping.lowercased()
    }

    private static func string(_ bytes: UnsafeRawBufferPointer) -> String {
        String(decoding: bytes.prefix { $0 != 0 }, as: UTF8.self)
    }
}

/// Connects to a network item's share if needed, then hands back the item's location.
/// Everything that can wait on a server happens off the main thread.
@MainActor
enum NetworkItemOpener {
    private static var inProgress: Set<UUID> = []

    static func locate(_ item: LauncherItem, at location: NetworkLocation, then action: @escaping @MainActor (URL) -> Void) {
        guard inProgress.insert(item.id).inserted else { return } // already connecting
        let name = item.displayName

        let finish: @Sendable (Result<URL, Failure>) -> Void = { result in
            Task { @MainActor in
                inProgress.remove(item.id)
                switch result {
                case .success(let url): action(url)
                case .failure(.cancelled): break
                case .failure(let failure): showError(failure, name: name, server: location.shareURL.host(percentEncoded: false))
                }
            }
        }

        DispatchQueue.global(qos: .userInitiated).async {
            if let mountPoint = location.mountPoint() {
                finish(check(location.itemURL(mountedAt: mountPoint)))
                return
            }
            // Uses the keychain, and macOS shows its own sign-in window if it needs to.
            var mountPoints: Unmanaged<CFArray>?
            let status = NetFSMountURLSync(location.shareURL as CFURL, nil, nil, nil, nil, nil, &mountPoints)
            let mounted = (mountPoints?.takeRetainedValue() as? [String])?.first ?? location.mountPoint()
            if let mounted, status == 0 || status == EEXIST {
                finish(check(location.itemURL(mountedAt: mounted)))
            } else {
                PadLog.log("Network item: mount failed (\(status))")
                finish(.failure(status == ECANCELED || status == -128 ? .cancelled : .unreachable))
            }
        }
    }

    enum Failure: Error { case cancelled, unreachable, missing }

    nonisolated private static func check(_ url: URL) -> Result<URL, Failure> {
        FileManager.default.fileExists(atPath: url.path) ? .success(url) : .failure(.missing)
    }

    private static func showError(_ failure: Failure, name: String, server: String?) {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = "“\(name)” couldn’t be opened."
        // Bonjour hosts look like "My Mac._smb._tcp.local"; show just the name.
        let serverName = server?.components(separatedBy: "._").first ?? "the server"
        alert.informativeText = failure == .missing
            ? "Pad Launcher connected to “\(serverName)”, but the item is no longer there."
            : "Pad Launcher couldn’t connect to “\(serverName)”. Check that it’s turned on and on the same network."
        NSApp.activate(ignoringOtherApps: true)
        alert.runModal()
    }
}
