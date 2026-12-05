import AppKit
import Combine
import AVFoundation

private extension NSScreen {
    /// Stable across sleep/wake transitions, unlike NSScreen object identity.
    var displayID: CGDirectDisplayID {
        let key = NSDeviceDescriptionKey("NSScreenNumber")
        guard let number = deviceDescription[key] as? NSNumber else { return 0 }
        return CGDirectDisplayID(number.uint32Value)
    }
}

class WallpaperController: ObservableObject {
    @Published private(set) var isActive: Bool = false

    private struct WallpaperEntry {
        var screen: NSScreen
        let window: WallpaperWindow
        let playerView: VideoPlayerView
    }

    private var wallpaperWindows: [CGDirectDisplayID: WallpaperEntry] = [:]
    private var store: WallpaperStore
    private var screenObserver: Any?
    private var sleepObserver: Any?
    private var wakeObserver: Any?
    private var screensWakeObserver: Any?
    private var lastWakeRefresh = Date.distantPast

    init(store: WallpaperStore) {
        self.store = store
        setupNotifications()
    }

    deinit {
        removeNotifications()
    }

    private func setupNotifications() {
        screenObserver = NotificationCenter.default.addObserver(
            forName: NSApplication.didChangeScreenParametersNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleScreenChange()
        }

        let workspace = NSWorkspace.shared
        let notificationCenter = workspace.notificationCenter

        sleepObserver = notificationCenter.addObserver(
            forName: NSWorkspace.willSleepNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.pauseAll()
        }

        wakeObserver = notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleWake()
        }

        screensWakeObserver = notificationCenter.addObserver(
            forName: NSWorkspace.screensDidWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            self?.handleWake()
        }
    }

    private func removeNotifications() {
        if let observer = screenObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        let notificationCenter = NSWorkspace.shared.notificationCenter
        for observer in [sleepObserver, wakeObserver, screensWakeObserver] {
            if let observer = observer {
                notificationCenter.removeObserver(observer)
            }
        }
    }

    private func handleWake() {
        // didWake and screensDidWake both fire, and displays may wake one after
        // another. Ignore duplicates and reconcile again once they settle.
        let now = Date()
        guard now.timeIntervalSince(lastWakeRefresh) > 2 else { return }
        lastWakeRefresh = now

        handleScreenChange()

        for delay in [1.0, 3.0] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                self?.handleScreenChange()
            }
        }

        // macOS discards AVPlayerLayer's rendering surface during sleep. Playback
        // continues into the old surface, so nothing is drawn. Rebuild it.
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { [weak self] in
            self?.recreatePlayerSurfaces()
        }
    }

    private func handleScreenChange() {
        let screens = NSScreen.screens
        let currentIDs = Set(screens.map(\.displayID))

        for id in Set(wallpaperWindows.keys).subtracting(currentIDs) {
            if let entry = wallpaperWindows.removeValue(forKey: id) {
                entry.playerView.cleanup()
                entry.window.close()
            }
        }

        for screen in screens {
            let id = screen.displayID
            if var entry = wallpaperWindows[id] {
                entry.screen = screen
                entry.window.setFrame(screen.frame, display: true)
                wallpaperWindows[id] = entry
            } else {
                createWallpaperWindow(for: screen)
            }
        }

        resumeIfNeeded()
    }

    private func createWallpaperWindow(for screen: NSScreen) {
        let window = WallpaperWindow(screen: screen)
        let playerView = VideoPlayerView(frame: screen.frame)

        window.contentView = playerView
        window.orderFrontRegardless()

        if isActive,
           let activeItem = store.activeWallpaper,
           let url = store.resolveBookmark(activeItem.url) {
            playerView.loadVideo(url: url, isLooping: activeItem.isLooping, isMuted: activeItem.isMuted)
        }

        print("Wallpaper window created for screen: \(screen.localizedName), visible: \(window.isVisible)")

        wallpaperWindows[screen.displayID] = WallpaperEntry(
            screen: screen,
            window: window,
            playerView: playerView
        )
    }

    func setWallpaper(_ item: WallpaperItem) {
        isActive = true
        store.setActiveWallpaper(item)

        for screen in NSScreen.screens {
            if wallpaperWindows[screen.displayID] == nil {
                createWallpaperWindow(for: screen)
            }
        }

        guard let activeItem = store.activeWallpaper,
              let url = store.resolveBookmark(activeItem.url) else {
            print("Failed to resolve bookmark URL")
            return
        }

        for (_, entry) in wallpaperWindows {
            entry.playerView.loadVideo(url: url, isLooping: activeItem.isLooping, isMuted: activeItem.isMuted)
        }
    }

    func clearWallpaper() {
        isActive = false

        for (_, entry) in wallpaperWindows {
            entry.playerView.cleanup()
        }
    }

    func pauseAll() {
        for (_, entry) in wallpaperWindows {
            entry.playerView.pause()
        }
    }

    func resumeIfNeeded() {
        guard isActive else { return }

        for (_, entry) in wallpaperWindows {
            entry.window.orderFrontRegardless()
            entry.playerView.play()
        }
    }

    private func recreatePlayerSurfaces() {
        guard isActive else { return }

        for (_, entry) in wallpaperWindows {
            entry.playerView.recreateSurface()
        }
    }

    func reloadCurrentWallpaper() {
        guard let activeItem = store.activeWallpaper,
              let url = store.resolveBookmark(activeItem.url) else { return }

        for (_, entry) in wallpaperWindows {
            entry.playerView.loadVideo(url: url, isLooping: activeItem.isLooping, isMuted: activeItem.isMuted)
        }
    }
}
