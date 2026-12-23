import ScreeningKit
import Testing

@Test(arguments: [("0.2", "0.1.0", true), ("0.10", "0.9", true), ("1.0", "1.0.0", false), ("1.0.1", "1.0", true), ("0.9", "0.10", false),
                  ("0.1.0", "0.1.0", false), ("", "0.1", false), ("2", "1.0", false), ("9.9; rm", "1.0", false), ("1.0-beta", "0.9", false)])
func knowsNewerVersions(new: String, current: String, isNewer: Bool) { #expect(Version.isNewer(new, than: current) == isNewer) }
