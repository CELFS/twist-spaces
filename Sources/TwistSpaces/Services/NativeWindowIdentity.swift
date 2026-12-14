import CoreGraphics
import Foundation

enum NativeWindowIdentity {
    static func isVisible(_ id: CGWindowID, pid: pid_t, in onScreenEntries: [[String: Any]]) -> Bool {
        onScreenEntries.contains {
            ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == id
                && ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid
        }
    }

    static func resolve(number: CGWindowID?, in entries: [[String: Any]], pid: pid_t, frame: CGRect?,
                        excluding: Set<CGWindowID> = []) throws -> CGWindowID {
        // A missing ID is stale, not permission to select a different same-sized window.
        if let number {
            guard !excluding.contains(number), entries.contains(where: {
                ($0[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid
                    && ($0[kCGWindowNumber as String] as? NSNumber)?.uint32Value == number
            }) else { throw NativeSplitError.windowMissing }
            return number
        }
        guard let frame else { throw NativeSplitError.windowMissing }
        let matches = matchingIDs(in: entries, pid: pid, frame: frame, excluding: excluding)
        guard let id = matches.first else { throw NativeSplitError.windowMissing }
        guard matches.count == 1 else { throw NativeSplitError.ambiguousWindow }
        return id
    }

    static func matchingIDs(in entries: [[String: Any]], pid: pid_t, frame: CGRect,
                            excluding: Set<CGWindowID> = []) -> [CGWindowID] {
        entries.compactMap { entry in
            guard (entry[kCGWindowOwnerPID as String] as? NSNumber)?.int32Value == pid,
                  (entry[kCGWindowLayer as String] as? NSNumber)?.intValue == 0,
                  let id = (entry[kCGWindowNumber as String] as? NSNumber)?.uint32Value,
                  !excluding.contains(id),
                  let raw = entry[kCGWindowBounds as String] as? NSDictionary,
                  let bounds = CGRect(dictionaryRepresentation: raw),
                  abs(bounds.minX - frame.minX) <= 1, abs(bounds.minY - frame.minY) <= 1,
                  abs(bounds.width - frame.width) <= 1, abs(bounds.height - frame.height) <= 1 else { return nil }
            return id
        }
    }
}
