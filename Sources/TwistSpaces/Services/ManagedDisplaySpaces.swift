import AppKit
import Darwin

// Read-only SkyLight access. Resolve at runtime so a missing private symbol cannot prevent launch.
private struct SpaceReader: Sendable {
    typealias MainConnection = @convention(c) () -> Int32
    typealias CopyDisplays = @convention(c) (Int32) -> Unmanaged<CFArray>?

    static let shared = SpaceReader()
    let mainConnection: MainConnection
    let copyDisplays: CopyDisplays

    private init?() {
        guard let library = dlopen("/System/Library/PrivateFrameworks/SkyLight.framework/SkyLight",
                                   RTLD_LAZY | RTLD_LOCAL) else { return nil }
        guard let main = dlsym(library, "SLSMainConnectionID"),
              let copy = dlsym(library, "SLSCopyManagedDisplaySpaces") else {
            dlclose(library)
            return nil
        }
        // Keep the library loaded for the lifetime of these function pointers.
        mainConnection = unsafeBitCast(main, to: MainConnection.self)
        copyDisplays = unsafeBitCast(copy, to: CopyDisplays.self)
    }
}

struct ManagedDisplaySpaces: Equatable, Sendable {
    struct Space: Equatable, Sendable {
        enum Kind: Int, Sendable { case desktop = 0, fullscreen = 4 }
        let id: UInt64
        let kind: Kind

        init?(_ entry: [String: Any]) {
            guard let id = entry["ManagedSpaceID"] as? UInt64, id > 0,
                  let type = entry["type"] as? Int, let kind = Kind(rawValue: type) else { return nil }
            self.id = id
            self.kind = kind
        }
    }

    let current: Space
    let spaces: [Space]
    let destinationIndex: Int
    var destinationID: UInt64 { spaces[destinationIndex].id }
    var requiresSwitch: Bool { current.id != destinationID }

    static func read(on target: NativeDisplayTarget) throws -> Self {
        guard target.activeBounds() != nil,
              let uuid = CGDisplayCreateUUIDFromDisplayID(target.displayID)?.takeRetainedValue(),
              let identifier = CFUUIDCreateString(nil, uuid) as String? else {
            throw NativeSplitError.targetDisplayUnavailable
        }
        guard let reader = SpaceReader.shared,
              let entries = reader.copyDisplays(reader.mainConnection())?.takeRetainedValue() as? [[String: Any]],
              let result = Self(entries: entries, identifier: identifier, isMain: target.displayID == CGMainDisplayID())
        else { throw NativeSplitError.windowPlacementUnavailable }
        return result
    }

    init?(entries: [[String: Any]], identifier: String, isMain: Bool) {
        let matches = entries.filter { entry in
            guard let value = entry["Display Identifier"] as? String else { return false }
            return value.caseInsensitiveCompare(identifier) == .orderedSame
                || (isMain && entries.count == 1 && value == "Main")
        }
        guard matches.count == 1, let entry = matches.first,
              let active = entry["Current Space"] as? [String: Any], let current = Space(active),
              let list = entry["Spaces"] as? [[String: Any]] else { return nil }
        // Never drop unknown entries. Every index must still line up with the Mission Control list.
        let spaces = list.compactMap(Space.init)
        guard spaces.count == list.count, Set(spaces.map(\.id)).count == list.count,
              spaces.contains(current) else { return nil }
        // A display can have several ordinary desktops. Keep the one the user is working on.
        guard let index = spaces.firstIndex(where: {
            current.kind == .desktop ? $0 == current : $0.kind == .desktop
        }) else { return nil }
        self.current = current
        self.spaces = spaces
        destinationIndex = index
    }

    func buttonIndex(count: Int) -> Int? {
        requiresSwitch && count == spaces.count ? destinationIndex : nil
    }

    func matchesButtonOrder(_ snapshot: Self) -> Bool {
        // Mission Control temporarily reports an ordinary desktop as current even before a press.
        spaces == snapshot.spaces
    }
}
