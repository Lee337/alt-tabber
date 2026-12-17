import AppKit
import ApplicationServices
import Carbon
import Darwin

@MainActor
final class PlatformCapabilities {
    static let shared = PlatformCapabilities()
    private typealias Connection = @convention(c) () -> UInt32
    private typealias Spaces = @convention(c) (UInt32, UInt64, CFArray) -> Unmanaged<CFArray>?
    private typealias Displays = @convention(c) (UInt32) -> Unmanaged<CFArray>?
    private typealias Move = @convention(c) (UInt32, CFArray, UInt64) -> Void
    private typealias ProcessForPID = @convention(c) (pid_t, UnsafeMutableRawPointer) -> OSStatus
    private typealias FrontWindow = @convention(c) (UnsafeMutableRawPointer, CGWindowID, UInt32) -> CGError
    private typealias PostWindowEvent = @convention(c) (UnsafeMutableRawPointer, UnsafeMutablePointer<UInt8>) -> CGError
    private let handle: UnsafeMutableRawPointer?
    private let connection: Connection?
    private let spaces: Spaces?
    private let displays: Displays?
    private let move: Move?
    private let processForPID: ProcessForPID?
    private let frontWindow: FrontWindow?
    private let postWindowEvent: PostWindowEvent?

    init() {
        let loadedHandle = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight", RTLD_LAZY)
        handle = loadedHandle
        func load<T>(_ name: String, _ type: T.Type) -> T? {
            guard let loadedHandle, let symbol = dlsym(loadedHandle, name) else { return nil }
            return unsafeBitCast(symbol, to: type)
        }
        connection = load("CGSMainConnectionID", Connection.self)
        spaces = load("CGSCopySpacesForWindows", Spaces.self)
        displays = load("CGSCopyManagedDisplaySpaces", Displays.self)
        move = load("CGSMoveWindowsToManagedSpace", Move.self)
        frontWindow = load("_SLPSSetFrontProcessWithOptions", FrontWindow.self)
        postWindowEvent = load("SLPSPostEventRecordTo", PostWindowEvent.self)
        processForPID = Self.loadProcessForPID()
    }

    private static func loadProcessForPID() -> ProcessForPID? {
        guard let symbols = dlopen(nil, RTLD_LAZY) else { return nil }
        defer { dlclose(symbols) }
        guard let symbol = dlsym(symbols, "GetProcessForPID") else { return nil }
        return unsafeBitCast(symbol, to: ProcessForPID.self)
    }

    func activateWindow(_ id: CGWindowID, processID: pid_t) -> Bool {
        guard let frontWindow, let processForPID else { return false }
        var process = ProcessSerialNumber()
        let userInitiated: UInt32 = 0x200

        return withUnsafeMutablePointer(to: &process) {
            let serialNumber = UnsafeMutableRawPointer($0)
            guard processForPID(processID, serialNumber) == noErr else { return false }
            guard frontWindow(serialNumber, id, userInitiated) == .success else { return false }
            if let postWindowEvent {
                requestKeyWindow(id, process: serialNumber, post: postWindowEvent)
            }
            return true
        }
    }

    private func requestKeyWindow(_ id: CGWindowID, process: UnsafeMutableRawPointer, post: PostWindowEvent) {
        // This WindowServer record targets a specific window. The location is outside its content,
        // and the down event alone requests key status without completing a click in the app.
        let locationOffset = 0x20
        let windowIDOffset = 0x3c
        var record = [UInt8](repeating: 0, count: 256)
        record[0x04] = 0xf8 // Record length on the wire.
        record[0x08] = UInt8(CGEventType.leftMouseDown.rawValue)
        record[0x3a] = 0x10 // Required by the WindowServer event format.
        withUnsafeBytes(of: CGPoint(x: -1, y: -1)) { location in
            record.replaceSubrange(locationOffset..<(locationOffset + location.count), with: location)
        }
        withUnsafeBytes(of: id) { windowID in
            record.replaceSubrange(windowIDOffset..<(windowIDOffset + windowID.count), with: windowID)
        }
        _ = post(process, &record)
    }

    var supportsSpaces: Bool { connection != nil && spaces != nil && displays != nil }
    var supportsMovingSpaces: Bool { supportsSpaces && move != nil }
    var explanation: String {
        supportsSpaces ? "Space discovery available. Private APIs are checked at runtime." : "Space discovery unavailable on this macOS version. Space filters cannot be enabled."
    }
    func spaces(for id: CGWindowID) -> [UInt64]? {
        guard let connection, let spaces, let array = spaces(connection(), 7, [NSNumber(value: id)] as CFArray)?.takeRetainedValue() as? [NSNumber] else { return nil }
        return array.map(\.uint64Value)
    }
    func currentSpaces() -> Set<UInt64>? {
        guard let connection, let displays,
              let list = displays(connection())?.takeRetainedValue() as? [[String: Any]] else { return nil }
        let ids = list.compactMap { ($0["Current Space"] as? [String: Any])?["ManagedSpaceID"] as? NSNumber }.map(\.uint64Value)
        return ids.isEmpty ? nil : Set(ids)
    }
    func bringToCurrentSpace(_ id: CGWindowID) -> Bool {
        guard let connection, let move, let space = currentSpaces()?.sorted().first else { return false }
        move(connection(), [NSNumber(value: id)] as CFArray, space)
        return true
    }
}
