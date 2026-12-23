import Foundation
import IOKit

/// Whether an iPhone or iPad is plugged into this Mac over USB, even when Continuity Camera is disconnected
/// and the microphone is therefore missing from CoreAudio.
enum PhonePresence {
    static func usbPhoneAttached() -> Bool {
        var iterator: io_iterator_t = 0
        let matching = IOServiceMatching("IOUSBHostDevice")
        guard IOServiceGetMatchingServices(kIOMainPortDefault, matching, &iterator) == KERN_SUCCESS else { return false }
        defer { IOObjectRelease(iterator) }
        while true {
            let service = IOIteratorNext(iterator)
            guard service != 0 else { break }
            defer { IOObjectRelease(service) }
            if let name = usbProductName(service), isPhone(name) { return true }
        }
        return false
    }

    private static func usbProductName(_ service: io_object_t) -> String? {
        let keys = ["USB Product Name", "kUSBProductString"]
        for key in keys {
            if let value = IORegistryEntryCreateCFProperty(service, key as CFString, kCFAllocatorDefault, 0)?.takeRetainedValue() as? String,
               !value.isEmpty {
                return value
            }
        }
        return nil
    }

    private static func isPhone(_ name: String) -> Bool {
        let n = name.lowercased()
        return n.contains("iphone") || n.contains("ipad")
    }
}
