import Foundation

public enum Version {
    /// 0.10 is newer than 0.9. Anything that isn't a version is never newer.
    public static func isNewer(_ version: String, than current: String) -> Bool {
        guard version.wholeMatch(of: /\d+(\.\d+){1,3}/) != nil else { return false }
        let parts = { (text: String) in text.split(separator: ".").map { Int($0) ?? 0 } }
        let (new, old) = (parts(version), parts(current))
        for i in 0..<max(new.count, old.count) {
            let (a, b) = (i < new.count ? new[i] : 0, i < old.count ? old[i] : 0)
            if a != b { return a > b }
        }
        return false
    }
}
