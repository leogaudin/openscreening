public enum Version {
    /// 0.10 is newer than 0.9. Anything that isn't a version is never newer.
    public static func isNewer(_ version: String, than current: String) -> Bool {
        (try? Engine.ask("isNewer", ["version": version, "current": current])) ?? false
    }
}
