import AppKit
import IOKit.pwr_mgt

@MainActor
struct DisplayBrightness {
    let read: () -> Float?
    let write: (Float) -> Bool

    // Resolve this private API once. A missing framework or symbol must not prevent launch.
    static let builtIn: DisplayBrightness? = {
        typealias Get = @convention(c) (CGDirectDisplayID, UnsafeMutablePointer<Float>) -> Int32
        typealias Set = @convention(c) (CGDirectDisplayID, Float) -> Int32
        let path = "/System/Library/PrivateFrameworks/DisplayServices.framework/DisplayServices"
        guard let handle = dlopen(path, RTLD_LAZY | RTLD_LOCAL) else { return nil }
        guard let getter = dlsym(handle, "DisplayServicesGetBrightness"),
              let setter = dlsym(handle, "DisplayServicesSetBrightness") else {
            dlclose(handle)
            return nil
        }
        let getBrightness = unsafeBitCast(getter, to: Get.self)
        let setBrightness = unsafeBitCast(setter, to: Set.self)
        return DisplayBrightness(read: {
            guard let id = builtInID() else { return nil }
            var value: Float = 0
            return getBrightness(id, &value) == 0 ? value : nil
        }, write: { value in
            guard let id = builtInID() else { return false }
            return setBrightness(id, value) == 0
        })
    }()

    // The internal panel can disappear and come back with a new ID during sleep.
    private static func builtInID() -> CGDirectDisplayID? {
        var displays = [CGDirectDisplayID](repeating: 0, count: 16)
        var count: UInt32 = 0
        guard CGGetOnlineDisplayList(UInt32(displays.count), &displays, &count) == .success else { return nil }
        return displays.prefix(Int(count)).first { CGDisplayIsBuiltin($0) != 0 }
    }
}

@MainActor
final class LidBrightness {
    private let preferences: AppPreferences
    private let display: DisplayBrightness
    private var events: LidEvents?
    private var retry: Task<Void, Never>?
    private var recovering: Bool

    init(preferences: AppPreferences, display: DisplayBrightness) {
        self.preferences = preferences
        self.display = display
        recovering = preferences.brightnessBeforeLidClose != nil
    }

    var enabled: Bool {
        get { preferences.dimOnLidClose }
        set {
            preferences.dimOnLidClose = newValue
            refresh()
        }
    }

    func start() -> Bool {
        events = LidEvents { [weak self] in self?.refresh() }
        guard events != nil else { return false }
        refresh()
        return true
    }

    func stop() {
        events = nil
        retry?.cancel()
        apply(closed: false)
    }

    private func refresh() {
        retry?.cancel()
        guard !apply(closed: events?.closed) else { return }
        // The lid notification can precede the panel coming back online.
        retry = Task { [weak self] in
            for delay in [200, 500, 1000, 2000] {
                do { try await Task.sleep(for: .milliseconds(delay)) } catch { return }
                guard let self, !Task.isCancelled, let events = self.events else { return }
                if self.apply(closed: events.closed) { return }
            }
        }
    }

    // Return false when the lid or display is temporarily unavailable.
    @discardableResult
    func apply(closed: Bool?) -> Bool {
        if enabled && closed == nil { return false }
        if recovering {
            // After an interrupted session the user may already have adjusted the display.
            guard let current = display.read(), (0...1).contains(current) else { return false }
            if current > 0 { preferences.brightnessBeforeLidClose = nil }
            recovering = false
        }
        if enabled && closed == true {
            guard preferences.brightnessBeforeLidClose == nil else { return true }
            guard let current = display.read(), (0...1).contains(current) else { return false }
            guard current > 0 else { return true }
            guard display.write(0) else { return false }
            preferences.brightnessBeforeLidClose = current
        } else if let previous = preferences.brightnessBeforeLidClose {
            guard display.write(previous) else { return false }
            preferences.brightnessBeforeLidClose = nil
        }
        return true
    }
}

private final class LidEvents {
    private let service: io_service_t
    private let port: IONotificationPortRef
    private var notification: io_object_t = IO_OBJECT_NULL
    private var observers: [(NotificationCenter, NSObjectProtocol)] = []
    private let onChange: @MainActor () -> Void

    var closed: Bool? {
        IORegistryEntryCreateCFProperty(service, kAppleClamshellStateKey as CFString,
                                       kCFAllocatorDefault, 0)?.takeRetainedValue() as? Bool
    }

    @MainActor
    init?(_ onChange: @escaping @MainActor () -> Void) {
        guard let port = IONotificationPortCreate(kIOMainPortDefault) else { return nil }
        self.port = port
        self.onChange = onChange
        service = IOServiceGetMatchingService(kIOMainPortDefault, IOServiceMatching("IOPMrootDomain"))
        guard service != IO_OBJECT_NULL, closed != nil else { return nil }
        let result = IOServiceAddInterestNotification(port, service, kIOGeneralInterest, { context, _, message, _ in
            // kIOPMMessageClamshellStateChange is a C macro unavailable in Swift.
            guard message == 0xe0034100, let context else { return }
            let events = Unmanaged<LidEvents>.fromOpaque(context).takeUnretainedValue()
            MainActor.assumeIsolated { events.onChange() }
        }, Unmanaged.passUnretained(self).toOpaque(), &notification)
        guard result == KERN_SUCCESS else { return nil }
        let source = IONotificationPortGetRunLoopSource(port).takeUnretainedValue()
        CFRunLoopAddSource(CFRunLoopGetMain(), source, .commonModes)

        let workspace = NSWorkspace.shared.notificationCenter
        for (center, name) in [(workspace, NSWorkspace.didWakeNotification),
                               (workspace, NSWorkspace.screensDidWakeNotification),
                               (.default, NSApplication.didChangeScreenParametersNotification)] {
            let token = center.addObserver(forName: name, object: nil, queue: .main) { _ in
                MainActor.assumeIsolated { onChange() }
            }
            observers.append((center, token))
        }
    }

    deinit {
        for (center, token) in observers { center.removeObserver(token) }
        if notification != IO_OBJECT_NULL { IOObjectRelease(notification) }
        IONotificationPortDestroy(port)
        if service != IO_OBJECT_NULL { IOObjectRelease(service) }
    }
}
