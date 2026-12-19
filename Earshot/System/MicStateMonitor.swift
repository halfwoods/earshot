import Foundation
import CoreAudio
import AudioToolbox

// MARK: - Callback type

public typealias MicStateCallback = @convention(c) (Bool) -> Void

// MARK: - MicStateMonitor

/// Monitors the default input device's `kAudioDevicePropertyDeviceIsRunningSomewhere`
/// property to detect when any process activates the microphone. Event-driven — zero
/// CPU cost when idle. Separate from AudioCapture to keep audio capture and meeting
/// detection decoupled.
final class MicStateMonitor {
    static let shared = MicStateMonitor()

    private var callback: MicStateCallback?
    private var currentDeviceID: AudioDeviceID = kAudioObjectUnknown
    private var micListenerBlock: AudioObjectPropertyListenerBlock?
    private var deviceChangeListenerBlock: AudioObjectPropertyListenerBlock?
    private var isRunning = false
    /// Listener delivery queue. CoreAudio accepts nil here, but an explicit
    /// queue is the configuration verified to deliver on real hardware.
    private let listenerQueue = DispatchQueue(label: "com.halfwoods.earshot.mic-state-monitor")

    private init() {}

    func start(cb: @escaping MicStateCallback) -> Int32 {
        guard !isRunning else { return -1 }
        callback = cb
        isRunning = true

        // Get device ID before registering the change listener to avoid a
        // TOCTOU window where a device change during registration would
        // leave two mic listeners registered (one stale, one current).
        let deviceID = getDefaultInputDevice()
        guard deviceID != kAudioObjectUnknown else {
            NSLog("[MicStateMonitor] No default input device found")
            return -2
        }

        registerMicListener(on: deviceID)
        registerDefaultDeviceChangeListener()
        readCurrentState(deviceID)
        return 0
    }

    func stop() {
        guard isRunning else { return }
        isRunning = false

        // Nil callback before removing listeners — CoreAudio's HAL thread may
        // have an in-flight callback already dispatched. With callback = nil,
        // readCurrentState's callback?(active) becomes a no-op even if the
        // listener block fires after the remove call returns.
        callback = nil

        removeMicListener()
        removeDefaultDeviceChangeListener()

        currentDeviceID = kAudioObjectUnknown
    }

    // MARK: - Default Input Device Tracking

    private func getDefaultInputDevice() -> AudioDeviceID {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var deviceID: AudioDeviceID = kAudioObjectUnknown
        var size = UInt32(MemoryLayout<AudioDeviceID>.size)
        let status = AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            0, nil,
            &size,
            &deviceID
        )
        if status != noErr {
            NSLog("[MicStateMonitor] Failed to get default input device: %d", status)
            return kAudioObjectUnknown
        }
        return deviceID
    }

    private func registerDefaultDeviceChangeListener() {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self = self, self.isRunning else { return }
            let newDevice = self.getDefaultInputDevice()
            if newDevice != self.currentDeviceID && newDevice != kAudioObjectUnknown {
                NSLog("[MicStateMonitor] Default input device changed: %u -> %u",
                      self.currentDeviceID, newDevice)
                self.removeMicListener()
                self.registerMicListener(on: newDevice)
                self.readCurrentState(newDevice)
            }
        }
        deviceChangeListenerBlock = block

        let status = AudioObjectAddPropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            listenerQueue,
            block
        )
        if status != noErr {
            NSLog("[MicStateMonitor] Failed to register default device change listener: %d", status)
        }
    }

    private func removeDefaultDeviceChangeListener() {
        guard let block = deviceChangeListenerBlock else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectRemovePropertyListenerBlock(
            AudioObjectID(kAudioObjectSystemObject),
            &address,
            listenerQueue,
            block
        )
        deviceChangeListenerBlock = nil
    }

    // MARK: - IsRunningSomewhere Listener

    private func registerMicListener(on deviceID: AudioDeviceID) {
        currentDeviceID = deviceID

        // IsRunningSomewhere notifications are posted with GLOBAL scope.
        // Registering with input scope returns noErr but never fires —
        // verified live on macOS 15 (the listener stays silent while a
        // global-scope listener on the same device fires on every toggle).
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            guard let self = self, self.isRunning else { return }
            self.readCurrentState(self.currentDeviceID)
        }
        micListenerBlock = block

        let status = AudioObjectAddPropertyListenerBlock(
            deviceID,
            &address,
            listenerQueue,
            block
        )
        if status != noErr {
            NSLog("[MicStateMonitor] Failed to register IsRunningSomewhere listener on device %u: %d",
                  deviceID, status)
        }

        logTransportType(deviceID)
    }

    private func removeMicListener() {
        guard currentDeviceID != kAudioObjectUnknown, let block = micListenerBlock else { return }
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        AudioObjectRemovePropertyListenerBlock(currentDeviceID, &address, listenerQueue, block)
        micListenerBlock = nil
    }

    // MARK: - State Reading

    private func readCurrentState(_ deviceID: AudioDeviceID) {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsRunningSomewhere,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var isRunning: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &isRunning)
        if status == noErr {
            let active = isRunning != 0
            NSLog("[MicStateMonitor] Mic state: %@", active ? "ACTIVE" : "INACTIVE")
            callback?(active)
        } else {
            NSLog("[MicStateMonitor] Failed to read IsRunningSomewhere: %d", status)
        }
    }

    private func logTransportType(_ deviceID: AudioDeviceID) {
        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyTransportType,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        var transportType: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        let status = AudioObjectGetPropertyData(deviceID, &address, 0, nil, &size, &transportType)
        if status == noErr {
            let isBluetooth = transportType == kAudioDeviceTransportTypeBluetooth
                || transportType == kAudioDeviceTransportTypeBluetoothLE
            if isBluetooth {
                NSLog("[MicStateMonitor] WARNING: Bluetooth input device — detection may be unreliable")
            }
        }
    }
}
