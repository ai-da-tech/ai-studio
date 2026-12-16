import CoreAudio
import Foundation

/// Tells when a call starts: an app that makes calls — Zoom, Teams, FaceTime, Telegram, a browser with Meet —
/// takes the microphone. Core Audio says which processes are taking input, without listening to anything.
public enum CallDetector {
    /// Apps that make calls, by bundle identifier, with the name to show.
    static let apps: [String: String] = [
        "us.zoom.xos": "Zoom",
        "com.microsoft.teams2": "Microsoft Teams",
        "com.microsoft.teams": "Microsoft Teams",
        "com.apple.FaceTime": "FaceTime",
        "com.apple.TelephonyUtilities": "FaceTime",
        "ru.keepcoder.Telegram": "Telegram",
        "org.telegram.desktop": "Telegram",
        "com.tinyspeck.slackmacgap": "Slack",
        "com.hnc.Discord": "Discord",
        "net.whatsapp.WhatsApp": "WhatsApp",
        "desktop.WhatsApp": "WhatsApp",
        "com.skype.skype": "Skype",
        "com.cisco.webexmeetingsapp": "Webex",
        "Cisco-Systems.Spark": "Webex",
        "ru.yandex.telemost": "Telemost",
        "com.vk.calls": "VK Calls",
        "com.google.Chrome": "Google Chrome",
        "com.apple.Safari": "Safari",
        "company.thebrowser.Browser": "Arc",
        "org.mozilla.firefox": "Firefox",
        "com.microsoft.edgemac": "Microsoft Edge",
        "ru.yandex.desktop.yandex-browser": "Yandex Browser",
    ]

    /// The call app among those taking the microphone: a dedicated one before a browser. A helper process
    /// (`com.google.Chrome.helper`, `us.zoom.xos.Hotkey`) counts as its app.
    public static func callApp(amongTakingInput bundleIDs: [String]) -> String? {
        let names = bundleIDs.compactMap { id in
            apps[id] ?? apps.first { id.hasPrefix($0.key + ".") }?.value
        }
        let browsers: Set = ["Google Chrome", "Safari", "Arc", "Firefox", "Microsoft Edge", "Yandex Browser"]
        return names.first { !browsers.contains($0) } ?? names.first
    }

    /// The bundle identifiers of the processes taking audio input now, this one left out.
    public static func takingInput() -> [String] {
        var address = AudioObjectPropertyAddress(mSelector: kAudioHardwarePropertyProcessObjectList,
                                                 mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size) == noErr, size > 0 else { return [] }
        var processes = [AudioObjectID](repeating: 0, count: Int(size) / MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &address, 0, nil, &size, &processes) == noErr else { return [] }
        let own = ProcessInfo.processInfo.processIdentifier
        return processes.compactMap { process in
            guard uint32(process, kAudioProcessPropertyIsRunningInput) == 1 else { return nil }
            if let pid = uint32(process, kAudioProcessPropertyPID), pid_t(bitPattern: pid) == own { return nil }
            return bundleID(process)
        }
    }

    private static func uint32(_ object: AudioObjectID, _ selector: AudioObjectPropertySelector) -> UInt32? {
        var address = AudioObjectPropertyAddress(mSelector: selector, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr ? value : nil
    }

    private static func bundleID(_ object: AudioObjectID) -> String? {
        var address = AudioObjectPropertyAddress(mSelector: kAudioProcessPropertyBundleID, mScope: kAudioObjectPropertyScopeGlobal, mElement: kAudioObjectPropertyElementMain)
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(object, &address, 0, nil, &size, &value) == noErr, let value else { return nil }
        let id = value.takeRetainedValue() as String
        return id.isEmpty ? nil : id
    }
}
