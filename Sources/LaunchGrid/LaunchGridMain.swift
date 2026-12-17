import AppKit

@main
struct LaunchGridMain {
    private static let reopen = Notification.Name("app.caciniep.launchgrid.reopen")

    @MainActor
    private static var runningCopy: NSRunningApplication? {
        guard let id = Bundle.main.bundleIdentifier else { return nil }
        return NSRunningApplication.runningApplications(withBundleIdentifier: id).first {
            $0.processIdentifier != getpid() && $0.isFinishedLaunching && !$0.isTerminated
        }
    }

    @MainActor
    static func main() {
        // Subscribe before acquiring the lock. A simultaneous launch can request
        // activation while the winner is still building its menu and registering keys.
        let center = DistributedNotificationCenter.default()
        let requests = ReopenRequests()
        let observer = center.addObserver(forName: reopen, object: nil, queue: .main) { _ in
            DispatchQueue.main.async { requests.request() }
        }
        defer { center.removeObserver(observer) }

        do {
            let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                      appropriateFor: nil, create: true)
            guard let lock = try SingleInstanceLock.acquire(in: support.appendingPathComponent("LaunchGrid")) else {
                // Hand focus back before Launch Services retires this process.
                runningCopy?.activate(options: [])
                center.postNotificationName(reopen, object: nil, userInfo: nil, deliverImmediately: true)
                return
            }
            defer { withExtendedLifetime(lock) {} }

            // Pre-0.4.4 releases don't hold a lock. Don't run beside an already
            // initialized copy or terminate it behind the user's back.
            if let existing = runningCopy {
                existing.activate(options: [])
                return
            }
            let app = NSApplication.shared
            let delegate = AppDelegate()
            app.delegate = delegate
            app.setActivationPolicy(.accessory)
            delegate.onReady = { [weak delegate] in
                requests.connect { [weak delegate] in delegate?.reopenSurface() }
            }
            withExtendedLifetime(delegate) { app.run() }
        } catch {
            let alert = NSAlert(error: error)
            alert.messageText = "无法锁定 LaunchGrid 数据目录"
            alert.informativeText = "请检查当前用户的 Application Support/LaunchGrid 目录权限。\n\(error.localizedDescription)"
            alert.runModal()
        }
    }
}

/// Only used on the main queue. Collapse concurrent requests before startup
/// completes and never interpret a second open as a toggle.
@MainActor
final class ReopenRequests {
    private var pending = false
    private var handler: (() -> Void)?

    func request() {
        guard let handler else { pending = true; return }
        handler()
    }

    func connect(_ handler: @escaping () -> Void) {
        self.handler = handler
        if pending {
            pending = false
            handler()
        }
    }
}
