import AppKit
import Combine
import Darwin
import CoreServices

struct AppItem: Identifiable, Equatable {
    let url: URL
    let name: String

    var id: String { url.path }
    var icon: NSImage { AppIconCache.shared.icon(for: url) }
}

/// Reused by every grid redraw; the cache is cleared when the installed inventory changes.
final class AppIconCache {
    static let shared = AppIconCache()
    private var cache: [String: NSImage] = [:]

    func icon(for url: URL) -> NSImage {
        let key = url.path
        if let cached = cache[key] { return cached }
        let image = NSWorkspace.shared.icon(forFile: key)
        cache[key] = image
        return image
    }

    func invalidate() { cache.removeAll() }
}

/// Watches application directories, including category subdirectories and missing-directory parents.
/// File-system events are debounced; no polling or application launches are required.
final class AppStore: ObservableObject {
    @Published private(set) var apps: [AppItem] = []
    private var fallback: [String: DispatchSourceFileSystemObject] = [:]
    private var stream: FSEventStreamRef?
    // FSEvents reports physical paths (e.g. /private/var), whereas
    // Foundation may shorten the same path to /var even after resolving links.
    private static func physicalPath(_ url: URL) -> String {
        guard let path = realpath(url.path, nil) else { return url.standardizedFileURL.path }
        defer { free(path) }
        return String(cString: path)
    }
    private var eventRoots: [String] = []
    private var watchedRoots: [String] = []
    private var retry: DispatchWorkItem?
    private final class Owner {
        weak var store: AppStore?
        init(_ store: AppStore) { self.store = store }
    }
    private var pendingReload: DispatchWorkItem?
    private var workspaceObserver: NSObjectProtocol?
    private let searchPaths: [URL]

    init(searchPaths: [URL] = AppLibrary.searchPaths) {
        self.searchPaths = searchPaths
        workspaceObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didMountNotification, object: nil, queue: .main
        ) { [weak self] _ in self?.scheduleReload() }
    }

    func reload() {
        precondition(Thread.isMainThread)
        let inventory = AppLibrary.scan(paths: searchPaths)
        AppIconCache.shared.invalidate()
        apps = inventory.apps
        watch(inventory.directories)
    }

    private func scheduleReload() {
        pendingReload?.cancel()
        let work = DispatchWorkItem { [weak self] in self?.reload() }
        pendingReload = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.7, execute: work)
    }

    // A descriptor per subdirectory can exhaust the GUI process limit before
    // AppKit has opened its fonts. FSEvents covers descendants in one stream.
    static func roots(for paths: [URL]) -> [String] {
        Array(Set(paths.map { url in
            let root = url.resolvingSymlinksInPath().standardizedFileURL
            return FileManager.default.fileExists(atPath: root.path)
                ? root.path : root.deletingLastPathComponent().path
        })).sorted()
    }

    private func stopWatching() {
        retry?.cancel()
        retry = nil
        if let stream {
            FSEventStreamStop(stream)
            FSEventStreamInvalidate(stream)
            FSEventStreamRelease(stream)
            self.stream = nil
        }
    }

    private func watch(_ directories: [URL]) {
        // Small trees need no event daemon and can be watched synchronously.
        if directories.count <= 16 {
            stopWatching()
            watchDirectly(directories)
            return
        }
        eventRoots = searchPaths.map { url in
            if FileManager.default.fileExists(atPath: url.path) { return Self.physicalPath(url) }
            return Self.physicalPath(url.deletingLastPathComponent()) + "/" + url.lastPathComponent
        }
        let roots = Self.roots(for: searchPaths)
        guard stream == nil || roots != watchedRoots else { return }
        stopWatching()
        watchedRoots = roots
        guard !roots.isEmpty else { return }
        let owner = Owner(self)
        var context = FSEventStreamContext(version: 0,
            info: Unmanaged.passUnretained(owner).toOpaque(),
            retain: { ptr in
                _ = Unmanaged<Owner>.fromOpaque(ptr!).retain()
                return ptr
            }, release: { ptr in Unmanaged<Owner>.fromOpaque(ptr!).release() },
            copyDescription: nil)
        let created = withExtendedLifetime(owner) {
            FSEventStreamCreate(nil, { _, info, count, paths, flags, _ in
                guard let info, let store = Unmanaged<Owner>.fromOpaque(info).takeUnretainedValue().store else { return }
                let items = paths.assumingMemoryBound(to: UnsafePointer<CChar>.self)
                let rescan = FSEventStreamEventFlags(kFSEventStreamEventFlagMustScanSubDirs | kFSEventStreamEventFlagRootChanged)
                for i in 0..<count {
                    let path = String(cString: items[i])
                    if flags[i] & rescan != 0 || store.eventRoots.contains(where: { root in
                        return path == root || path.hasPrefix(root + "/") || root.hasPrefix(path + "/")
                    }) {
                        store.scheduleReload()
                        return
                    }
                }
            }, &context, roots as CFArray, FSEventStreamEventId(kFSEventStreamEventIdSinceNow),
            0.4, FSEventStreamCreateFlags(kFSEventStreamCreateFlagWatchRoot | kFSEventStreamCreateFlagFileEvents))
        }
        if let created {
            FSEventStreamSetDispatchQueue(created, .main)
            if FSEventStreamStart(created) {
                fallback.values.forEach { $0.cancel() }
                fallback.removeAll()
                stream = created
                return
            }
            FSEventStreamInvalidate(created)
            FSEventStreamRelease(created)
        }
        // Keep shallow installation events working if FSEvents is denied.
        watchDirectly(directories)
        // Retry with a fresh scan if the system event service is unavailable.
        let work = DispatchWorkItem { [weak self] in self?.reload() }
        retry = work
        DispatchQueue.main.asyncAfter(deadline: .now() + 60, execute: work)
    }

    private func watchDirectly(_ directories: [URL]) {
        let ordered: [String] = directories.map { $0.path }.sorted { (lhs: String, rhs: String) in
            lhs.count == rhs.count ? lhs < rhs : lhs.count < rhs.count
        }
        let selected = Set(ordered.prefix(16))
        for path in Set(fallback.keys).subtracting(selected) {
            fallback.removeValue(forKey: path)?.cancel()
        }
        for path in selected where fallback[path] == nil {
            let fd = open(path, O_EVTONLY | O_CLOEXEC)
            guard fd >= 0 else { continue }
            let source = DispatchSource.makeFileSystemObjectSource(fileDescriptor: fd,
                eventMask: [.write, .rename, .delete, .revoke], queue: .main)
            source.setEventHandler { [weak self] in self?.scheduleReload() }
            source.setCancelHandler { close(fd) }
            fallback[path] = source
            source.resume()
        }
    }

    deinit {
        pendingReload?.cancel()
        stopWatching()
        fallback.values.forEach { $0.cancel() }
        if let workspaceObserver { NSWorkspace.shared.notificationCenter.removeObserver(workspaceObserver) }
    }
}

enum AppLibrary {
    static var searchPaths: [URL] {
        let home = FileManager.default.homeDirectoryForCurrentUser
        return [URL(fileURLWithPath: "/Applications"), URL(fileURLWithPath: "/System/Applications"),
                home.appendingPathComponent("Applications")]
    }

    static func apps() -> [AppItem] { scan().apps }

    static func scan(paths: [URL] = searchPaths) -> (apps: [AppItem], directories: [URL]) {
        let fm = FileManager.default
        var seen = Set<String>()
        var visited = Set<String>()
        var directories: [URL] = []
        var result: [AppItem] = []

        func visit(_ directory: URL, depth: Int) {
            let canonical = directory.resolvingSymlinksInPath().standardizedFileURL
            guard depth <= 12, visited.insert(canonical.path).inserted else { return }
            guard let children = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else {
                // A newly created ~/Applications should trigger another scan as well.
                let parent = directory.deletingLastPathComponent()
                if fm.fileExists(atPath: parent.path) { directories.append(parent) }
                return
            }
            directories.append(directory)
            for url in children where !url.lastPathComponent.hasPrefix(".") {
                let values = try? url.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey])
                if url.pathExtension.lowercased() == "app", values?.isDirectory == true {
                    let resolved = url.resolvingSymlinksInPath().standardizedFileURL
                    guard seen.insert(resolved.path).inserted else { continue }
                    let bundle = Bundle(url: url)
                    let name = (bundle?.object(forInfoDictionaryKey: "CFBundleDisplayName") as? String)
                        ?? url.deletingPathExtension().lastPathComponent
                    result.append(AppItem(url: resolved, name: name))
                } else if values?.isDirectory == true, values?.isSymbolicLink != true {
                    visit(url, depth: depth + 1)
                }
            }
        }
        paths.forEach { visit($0, depth: 0) }
        let sorted = result.sorted {
            let comparison = $0.name.localizedCaseInsensitiveCompare($1.name)
            return comparison == .orderedSame ? $0.id < $1.id : comparison == .orderedAscending
        }
        // Directory URLs from contentsOfDirectory carry a trailing slash; root/missing-parent
        // URLs may not. Deduplicate by canonical filesystem path rather than URL spelling.
        let watchPaths = Set(directories.map { $0.resolvingSymlinksInPath().standardizedFileURL.path })
        return (sorted, watchPaths.sorted().map { URL(fileURLWithPath: $0, isDirectory: true) })
    }
}
