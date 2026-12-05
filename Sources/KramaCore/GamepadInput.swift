import Foundation
import GameController
import os

/// Connected gamepads and HID controllers listened to via Apple's `GameController`
/// framework (KRAMA_SPEC.md section 6.5). Values live at `/gamepad/<device>/<control>`
/// normalized to `0...1` behind a lock so callbacks and UI reads stay thread-safe.
public final class GamepadInput: @unchecked Sendable {
    private struct State {
        var values: [String: Double] = [:]
        var moved: [String: Date] = [:]
        var devices: [ObjectIdentifier: String] = [:]
        var deadzone: Double = 0.05
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private nonisolated(unsafe) var observers: [NSObjectProtocol] = []

    /// Thumbstick center deadzone (`0...0.4`).
    public var deadzone: Double {
        get { state.withLock { $0.deadzone } }
        set { state.withLock { $0.deadzone = min(max(newValue, 0.0), 0.4) } }
    }

    public init() {
        let center = NotificationCenter.default
        observers.append(center.addObserver(forName: .GCControllerDidConnect, object: nil, queue: nil) { [weak self] note in
            guard let controller = note.object as? GCController else { return }
            self?.attach(controller)
        })
        observers.append(center.addObserver(forName: .GCControllerDidDisconnect, object: nil, queue: nil) { [weak self] note in
            guard let controller = note.object as? GCController else { return }
            self?.detach(controller)
        })
        for controller in GCController.controllers() {
            attach(controller)
        }
    }

    deinit {
        for observer in observers {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    private func attach(_ controller: GCController) {
        let cleaned = Signals.midiName(controller.vendorName ?? "")
        let device = cleaned.isEmpty ? "pad1" : cleaned
        let key = ObjectIdentifier(controller)
        state.withLock { $0.devices[key] = device }

        if let pad = controller.extendedGamepad {
            pad.valueChangedHandler = { [weak self] pad, element in
                self?.sample(extended: pad, element: element, device: device)
            }
        } else if let micro = controller.microGamepad {
            micro.valueChangedHandler = { [weak self] pad, element in
                self?.sample(micro: pad, element: element, device: device)
            }
        }
    }

    private func detach(_ controller: GCController) {
        let key = ObjectIdentifier(controller)
        controller.extendedGamepad?.valueChangedHandler = nil
        controller.microGamepad?.valueChangedHandler = nil
        _ = state.withLock { $0.devices.removeValue(forKey: key) }
    }

    private func sample(extended pad: GCExtendedGamepad, element: GCControllerElement, device: String) {
        let now = Date()
        let dz = deadzone
        if element === pad.leftThumbstick {
            record(device: device, control: "lx", value: Signals.gamepadAxis(pad.leftThumbstick.xAxis.value, deadzone: dz), now: now)
            record(device: device, control: "ly", value: Signals.gamepadAxis(pad.leftThumbstick.yAxis.value, deadzone: dz), now: now)
        } else if element === pad.rightThumbstick {
            record(device: device, control: "rx", value: Signals.gamepadAxis(pad.rightThumbstick.xAxis.value, deadzone: dz), now: now)
            record(device: device, control: "ry", value: Signals.gamepadAxis(pad.rightThumbstick.yAxis.value, deadzone: dz), now: now)
        } else if element === pad.dpad {
            record(device: device, control: "dpad-x", value: Signals.gamepadAxis(pad.dpad.xAxis.value), now: now)
            record(device: device, control: "dpad-y", value: Signals.gamepadAxis(pad.dpad.yAxis.value), now: now)
            record(device: device, control: "up", value: pad.dpad.up.isPressed ? 1 : 0, now: now)
            record(device: device, control: "down", value: pad.dpad.down.isPressed ? 1 : 0, now: now)
            record(device: device, control: "left", value: pad.dpad.left.isPressed ? 1 : 0, now: now)
            record(device: device, control: "right", value: pad.dpad.right.isPressed ? 1 : 0, now: now)
        } else if element === pad.leftTrigger {
            record(device: device, control: "lt", value: Double(pad.leftTrigger.value), now: now)
        } else if element === pad.rightTrigger {
            record(device: device, control: "rt", value: Double(pad.rightTrigger.value), now: now)
        } else if element === pad.leftShoulder {
            record(device: device, control: "lb", value: Double(pad.leftShoulder.value), now: now)
        } else if element === pad.rightShoulder {
            record(device: device, control: "rb", value: Double(pad.rightShoulder.value), now: now)
        } else if element === pad.buttonA {
            record(device: device, control: "a", value: Double(pad.buttonA.value), now: now)
        } else if element === pad.buttonB {
            record(device: device, control: "b", value: Double(pad.buttonB.value), now: now)
        } else if element === pad.buttonX {
            record(device: device, control: "x", value: Double(pad.buttonX.value), now: now)
        } else if element === pad.buttonY {
            record(device: device, control: "y", value: Double(pad.buttonY.value), now: now)
        } else if element === pad.leftThumbstickButton, let l3 = pad.leftThumbstickButton {
            record(device: device, control: "l3", value: l3.isPressed ? 1 : 0, now: now)
        } else if element === pad.rightThumbstickButton, let r3 = pad.rightThumbstickButton {
            record(device: device, control: "r3", value: r3.isPressed ? 1 : 0, now: now)
        }
    }

    private func sample(micro pad: GCMicroGamepad, element: GCControllerElement, device: String) {
        let now = Date()
        if element === pad.dpad {
            record(device: device, control: "dpad-x", value: Signals.gamepadAxis(pad.dpad.xAxis.value), now: now)
            record(device: device, control: "dpad-y", value: Signals.gamepadAxis(pad.dpad.yAxis.value), now: now)
            record(device: device, control: "up", value: pad.dpad.up.isPressed ? 1 : 0, now: now)
            record(device: device, control: "down", value: pad.dpad.down.isPressed ? 1 : 0, now: now)
            record(device: device, control: "left", value: pad.dpad.left.isPressed ? 1 : 0, now: now)
            record(device: device, control: "right", value: pad.dpad.right.isPressed ? 1 : 0, now: now)
        } else if element === pad.buttonA {
            record(device: device, control: "a", value: Double(pad.buttonA.value), now: now)
        } else if element === pad.buttonX {
            record(device: device, control: "x", value: Double(pad.buttonX.value), now: now)
        }
    }

    private func record(device: String, control: String, value: Double, now: Date) {
        let clamped = min(max(value, 0), 1)
        let address = "/gamepad/\(device)/\(control)"
        state.withLock { s in
            if abs((s.values[address] ?? -1) - clamped) > 0.002 {
                s.moved[address] = now
            }
            s.values[address] = clamped
        }
    }

    /// Inject a gamepad control value directly (used by tests and `krm gamepad`).
    public func inject(device: String = "pad1", control: String, value: Double, now: Date = Date()) {
        guard Signals.gamepadControl(control) else { return }
        let cleanDevice = Signals.midiName(device)
        let resolvedDevice = cleanDevice.isEmpty ? "pad1" : cleanDevice
        record(device: resolvedDevice, control: control, value: value, now: now)
    }

    /// The last value at `/gamepad/<device>/<control>`, or nil if not yet seen.
    public func value(_ address: String) -> Double? {
        state.withLock { $0.values[address] }
    }

    /// Connected controller device names, as they appear in bus addresses.
    public var devices: [String] {
        state.withLock { Array(Set($0.devices.values)).sorted() }
    }

    /// Every gamepad control that has moved, most recent first.
    public var moved: [String] {
        state.withLock { s in s.moved.sorted { $0.value > $1.value }.map(\.key) }
    }

    /// When each control last changed value meaningfully, for Learn.
    public var changes: [String: Date] {
        state.withLock { $0.moved }
    }
}
