import Foundation

/// A microphone macOS reports, identified by its stable Core Audio UID (survives reconnects and reboots).
public struct AudioInputDevice: Equatable, Hashable, Sendable, Identifiable {
    public var uid: String
    public var name: String
    public var isBluetooth: Bool
    public var id: String { uid }

    public init(uid: String, name: String, isBluetooth: Bool = false) {
        self.uid = uid
        self.name = name
        self.isBluetooth = isBluetooth
    }
}

/// Which microphone a recording should use.
public enum InputDeviceResolution: Equatable, Sendable {
    /// No microphone chosen: use whatever macOS has as the default input.
    case systemDefault
    /// The chosen microphone is connected.
    case device(AudioInputDevice)
    /// The chosen microphone is not connected (earbuds in the case, Bluetooth off): use the system default.
    case missing(name: String)

    /// UID to bind the recorder to, or nil for the system default.
    public var uid: String? {
        if case .device(let device) = self { return device.uid }
        return nil
    }

    /// Short note for the status line when the chosen microphone was not used.
    public var note: String? {
        if case .missing(let name) = self { return "\(name) isn’t connected — using the system default microphone." }
        return nil
    }

    public static func resolve(preferredUID: String?, preferredName: String?, available: [AudioInputDevice]) -> InputDeviceResolution {
        guard let preferredUID, !preferredUID.isEmpty else { return .systemDefault }
        if let match = available.first(where: { $0.uid == preferredUID }) { return .device(match) }
        return .missing(name: preferredName?.isEmpty == false ? preferredName! : "The selected microphone")
    }
}
