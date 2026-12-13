#if DEBUG
import Foundation

/// `-StudioSheet <name>` opens that sheet at launch, for screenshots; each sheet's place names its flag.
enum DebugSheet {
    static func wants(_ name: String) -> Bool { UserDefaults.standard.string(forKey: "StudioSheet") == name }
}
#endif
