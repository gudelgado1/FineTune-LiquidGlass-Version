// FineTune/Audio/Monitors/AudioDeviceMonitor.swift
import AppKit
import AudioToolbox
import os

@Observable
@MainActor
final class AudioDeviceMonitor: AudioDeviceProviding {
    // MARK: - Output Devices

    private(set) var outputDevices: [AudioDevice] = []

    /// O(1) device lookup by UID
    private(set) var devicesByUID: [String: AudioDevice] = [:]

    /// O(1) device lookup by AudioDeviceID
    private(set) var devicesByID: [AudioDeviceID: AudioDevice] = [:]

    /// Called immediately when output device disappears (passes UID and name)
    var onDeviceDisconnected: ((_ uid: String, _ name: String) -> Void)?

    /// Called when an output device appears (passes UID and name)
    var onDeviceConnected: ((_ uid: String, _ name: String) -> Void)?

    // MARK: - Input Devices

    private(set) var inputDevices: [AudioDevice] = []

    /// O(1) input device lookup by UID
    private(set) var inputDevicesByUID: [String: AudioDevice] = [:]

    /// O(1) input device lookup by AudioDeviceID
    private(set) var inputDevicesByID: [AudioDeviceID: AudioDevice] = [:]

    /// Called immediately when input device disappears (passes UID and name)
    var onInputDeviceDisconnected: ((_ uid: String, _ name: String) -> Void)?

    /// Called when an input device appears (passes UID and name)
    var onInputDeviceConnected: ((_ uid: String, _ name: String) -> Void)?

    /// Called once after every debounced device-list change (see protocol doc).
    var onDeviceListChanged: (() -> Void)?

    /// Returns current input device priority order (highest priority first) for deterministic callback ordering
    var inputPriorityOrder: (() -> [String])?

    private let logger = Logger(subsystem: Bundle.main.bundleIdentifier ?? "FineTune", category: "AudioDeviceMonitor")

    private var listenerLifetime = UUID()
    private var deviceListListenerBlock: AudioObjectPropertyListenerBlock?
    private var deviceListAddress = AudioObjectPropertyAddress(
        mSelector: kAudioHardwarePropertyDevices,
        mScope: kAudioObjectPropertyScopeGlobal,
        mElement: kAudioObjectPropertyElementMain
    )

    private var lastEnumeratedDeviceIDs: [AudioDeviceID] = []
    private var knownOutputUIDs: [String] = []
    private var knownInputDeviceUIDs: Set<String> = []

    /// Listeners for kAudioDevicePropertyDataSource changes on built-in devices (headphone jack detection)
    @ObservationIgnored private var dataSourceListeners: [AudioDeviceID: AudioObjectPropertyListenerBlock] = [:]

    /// Debounces rapid HAL device-list notifications (e.g. Bluetooth connect fires 2-3 in ~20ms).
    /// Querying device properties during the burst produces HALC_ShellObject errors because
    /// HAL proxy objects are mid-transition. 50ms lets the HAL stabilize before we enumerate.
    private var deviceListDebounceTask: Task<Void, Never>?
    private var pendingDataSourceRefresh = false
    private var lastEagerRefresh: ContinuousClock.Instant?

    func start() {
        guard deviceListListenerBlock == nil else { return }

        logger.debug("Starting audio device monitor")

        refresh()

        let lifetime = listenerLifetime
        deviceListListenerBlock = { [weak self] _, _ in
            Task { @MainActor [weak self] in
                guard let self, self.listenerLifetime == lifetime else { return }
                self.scheduleDeviceListRefresh()
            }
        }

        let status = AudioObjectAddPropertyListenerBlock(
            .system,
            &deviceListAddress,
            .main,
            deviceListListenerBlock!
        )

        if status != noErr {
            logger.error("Failed to add device list listener: \(status)")
        }
    }

    func stop() {
        listenerLifetime = UUID()
        logger.debug("Stopping audio device monitor")

        deviceListDebounceTask?.cancel()
        deviceListDebounceTask = nil
        pendingDataSourceRefresh = false
        lastEagerRefresh = nil

        if let block = deviceListListenerBlock {
            HALListenerRetirement.remove(.system, address: deviceListAddress, block: block)
            deviceListListenerBlock = nil
        }
        removeAllDataSourceListeners()
    }

    /// O(1) lookup by device UID (output devices)
    func device(for uid: String) -> AudioDevice? {
        devicesByUID[uid]
    }

    /// O(1) lookup by AudioDeviceID (output devices)
    func device(for id: AudioDeviceID) -> AudioDevice? {
        devicesByID[id]
    }

    /// O(1) lookup by device UID (input devices)
    func inputDevice(for uid: String) -> AudioDevice? {
        inputDevicesByUID[uid]
    }

    /// O(1) lookup by AudioDeviceID (input devices)
    func inputDevice(for id: AudioDeviceID) -> AudioDevice? {
        inputDevicesByID[id]
    }

    private func refresh(using currentDeviceIDs: [AudioDeviceID]? = nil) {
        do {
            let deviceIDs = try currentDeviceIDs ?? AudioObjectID.readDeviceList()
            var outputDeviceList: [AudioDevice] = []
            var inputDeviceList: [AudioDevice] = []

            for deviceID in deviceIDs {
                guard let uid = try? deviceID.readDeviceUID(),
                      let name = try? deviceID.readDeviceName() else {
                    continue
                }

                // FineTune's own internal aggregates (used for process taps) are
                // `kAudioAggregateDeviceIsPrivateKey: true`, but still visible to the
                // creating process. Skip them by name prefix so they don't appear in
                // our own picker. User-created aggregates (Audio MIDI Setup Multi-Output,
                // etc.) pass through.
                if deviceID.isAggregateDevice() && name.hasPrefix("FineTune-") { continue }

                // Respect the driver's own opt-out. `kAudioDevicePropertyIsHidden` is
                // how drivers signal "maintenance/utility device, don't show in
                // pickers" — mirrors what Apple's System Settings does.
                if deviceID.isHidden() { continue }

                // Output devices. Virtual outputs (BlackHole, Loopback, Teams Audio)
                // are NOT filtered out here — users who don't want them in their
                // picker can hide them per-device via the reorder-mode eye toggle.
                if deviceID.hasOutputStreams() {
                    // Try Core Audio icon first (via LRU cache), fall back to SF Symbol
                    let icon = DeviceIconCache.shared.icon(for: uid) {
                        deviceID.readDeviceIcon()
                    } ?? NSImage(systemSymbolName: deviceID.suggestedIconSymbol(), accessibilityDescription: name)

                    let device = AudioDevice(
                        id: deviceID,
                        uid: uid,
                        name: name,
                        icon: icon,
                        supportsAutoEQ: deviceID.supportsAutoEQ()
                    )
                    outputDeviceList.append(device)
                }

                // Input devices. Zombie virtuals (registered but not alive — e.g.
                // Teams Audio when Teams isn't running) are no longer filtered
                // here; the hide toggle provides per-device suppression.
                if deviceID.hasInputStreams() {
                    // Try Core Audio icon first, fall back to smart detection
                    let icon = DeviceIconCache.shared.icon(for: uid) {
                        deviceID.readDeviceIcon()
                    } ?? NSImage(systemSymbolName: deviceID.suggestedInputIconSymbol(),
                                 accessibilityDescription: name)

                    let device = AudioDevice(
                        id: deviceID,
                        uid: uid,
                        name: name,
                        icon: icon,
                        supportsAutoEQ: false
                    )
                    inputDeviceList.append(device)
                }
            }

            // Update output devices
            lastEnumeratedDeviceIDs = deviceIDs
            outputDevices = outputDeviceList.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            knownOutputUIDs = outputDeviceList.map(\.uid)
            devicesByUID = Dictionary(uniqueKeysWithValues: outputDevices.map { ($0.uid, $0) })
            devicesByID = Dictionary(uniqueKeysWithValues: outputDevices.map { ($0.id, $0) })

            // Update input devices
            inputDevices = inputDeviceList.sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            knownInputDeviceUIDs = Set(inputDeviceList.map(\.uid))
            inputDevicesByUID = Dictionary(uniqueKeysWithValues: inputDevices.map { ($0.uid, $0) })
            inputDevicesByID = Dictionary(uniqueKeysWithValues: inputDevices.map { ($0.id, $0) })

            syncDataSourceListeners(outputDeviceIDs: outputDeviceList.map(\.id))

        } catch {
            logger.error("Failed to refresh device list: \(error.localizedDescription)")
        }
    }

    /// Installs/removes kAudioDevicePropertyDataSource listeners on built-in output devices
    /// so headphone jack plug/unplug triggers a refresh.
    private func syncDataSourceListeners(outputDeviceIDs: [AudioDeviceID]) {
        let builtInIDs = Set(outputDeviceIDs.filter { $0.readTransportType() == .builtIn })
        let currentIDs = Set(dataSourceListeners.keys)

        // Remove listeners for devices no longer present
        for deviceID in currentIDs.subtracting(builtInIDs) {
            removeDataSourceListener(for: deviceID)
        }

        // Add listeners for new built-in devices
        for deviceID in builtInIDs.subtracting(currentIDs) {
            var address = AudioObjectPropertyAddress(
                mSelector: kAudioDevicePropertyDataSource,
                mScope: kAudioObjectPropertyScopeOutput,
                mElement: kAudioObjectPropertyElementMain
            )
            let lifetime = listenerLifetime
            let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
                Task { @MainActor [weak self] in
                    guard let self, self.listenerLifetime == lifetime else { return }
                    self.scheduleDeviceListRefresh(dataSourceChanged: true)
                }
            }
            let status = AudioObjectAddPropertyListenerBlock(deviceID, &address, .main, block)
            if status == noErr {
                dataSourceListeners[deviceID] = block
            } else {
                logger.warning("Failed to add data source listener for device \(deviceID): \(status)")
            }
        }
    }

    private func removeDataSourceListener(for deviceID: AudioDeviceID) {
        guard let block = dataSourceListeners.removeValue(forKey: deviceID) else { return }
        let address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDataSource,
            mScope: kAudioObjectPropertyScopeOutput,
            mElement: kAudioObjectPropertyElementMain
        )
        HALListenerRetirement.remove(deviceID, address: address, block: block)
    }

    private func removeAllDataSourceListeners() {
        for deviceID in dataSourceListeners.keys {
            removeDataSourceListener(for: deviceID)
        }
    }

    /// Sorts UIDs by priority order: UIDs in the priority list come first (in priority order),
    /// followed by any remaining UIDs sorted alphabetically for determinism.
    private func sortByPriority(uids: Set<String>, priorityOrder: [String]) -> [String] {
        guard uids.count > 1 else { return Array(uids) }
        var sorted: [String] = []
        for uid in priorityOrder where uids.contains(uid) {
            sorted.append(uid)
        }
        let remaining = uids.subtracting(sorted).sorted()
        sorted.append(contentsOf: remaining)
        return sorted
    }

    /// Coalesces rapid HAL notifications into a single refresh after 50ms of quiet.
    /// Without this, querying device properties mid-burst produces HALC_ShellObject errors
    /// because HAL proxy objects haven't stabilized yet.
    private func scheduleDeviceListRefresh(dataSourceChanged: Bool = false) {
        pendingDataSourceRefresh = pendingDataSourceRefresh || dataSourceChanged
        deviceListDebounceTask?.cancel()
        deviceListDebounceTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .milliseconds(50))
            guard !Task.isCancelled, let self else { return }
            self.deviceListDebounceTask = nil
            let dataSourceChanged = self.pendingDataSourceRefresh
            self.pendingDataSourceRefresh = false
            let eagerRefresh = self.lastEagerRefresh
            self.lastEagerRefresh = nil

            // A default-output callback can reconcile an inventory just before
            // the hardware list notification arrives. Reuse that inventory if
            // the IDs are still the same. A jack notification always refreshes.
            if !dataSourceChanged, let eagerRefresh,
               eagerRefresh.duration(to: .now) < .milliseconds(150),
               let ids = try? AudioObjectID.readDeviceList() {
                if ids == self.lastEnumeratedDeviceIDs {
                    self.onDeviceListChanged?()
                } else {
                    self.handleDeviceListChanged(using: ids)
                }
                return
            }
            self.handleDeviceListChanged()
        }
    }

    func refreshForDefaultOutputChange(_ uid: String) {
        guard let deviceIDs = try? AudioObjectID.readDeviceList(),
              deviceIDs != lastEnumeratedDeviceIDs || devicesByUID[uid] == nil else { return }
        // The upcoming list refresh is covered by this reconciliation. Keep its
        // liveness notification even if the rebuilt lists have not changed.
        let hadQueuedRefresh = deviceListDebounceTask != nil
        deviceListDebounceTask?.cancel()
        deviceListDebounceTask = nil
        pendingDataSourceRefresh = false
        lastEagerRefresh = .now
        handleDeviceListChanged(using: deviceIDs, notifyIfUnchanged: hadQueuedRefresh)
    }

    private func handleDeviceListChanged(using deviceIDs: [AudioDeviceID]? = nil, notifyIfUnchanged: Bool = true) {
        let previousOutputUIDs = Set(knownOutputUIDs)
        let previousInputUIDs = knownInputDeviceUIDs

        // Capture names before refresh removes devices from list
        var outputDeviceNames: [String: String] = [:]
        for device in outputDevices {
            outputDeviceNames[device.uid] = device.name
        }
        var inputDeviceNames: [String: String] = [:]
        for device in inputDevices {
            inputDeviceNames[device.uid] = device.name
        }

        refresh(using: deviceIDs)

        // Handle output device changes
        let currentOutputUIDs = Set(knownOutputUIDs)
        let disconnectedOutputUIDs = previousOutputUIDs.subtracting(currentOutputUIDs)
        for uid in disconnectedOutputUIDs {
            let name = outputDeviceNames[uid] ?? uid
            logger.info("Output device disconnected: \(name) (\(uid))")
            onDeviceDisconnected?(uid, name)
        }
        // One HAL refresh can report several additions without individual timestamps.
        for uid in knownOutputUIDs where !previousOutputUIDs.contains(uid) {
            if let device = devicesByUID[uid] {
                logger.info("Output device connected: \(device.name) (\(uid))")
                onDeviceConnected?(uid, device.name)
            }
        }

        // Handle input device changes
        let currentInputUIDs = knownInputDeviceUIDs
        let disconnectedInputUIDs = previousInputUIDs.subtracting(currentInputUIDs)
        for uid in disconnectedInputUIDs {
            let name = inputDeviceNames[uid] ?? uid
            logger.info("Input device disconnected: \(name) (\(uid))")
            onInputDeviceDisconnected?(uid, name)
        }
        let connectedInputUIDs = currentInputUIDs.subtracting(previousInputUIDs)
        let sortedConnectedInput = sortByPriority(uids: connectedInputUIDs, priorityOrder: inputPriorityOrder?() ?? [])
        for uid in sortedConnectedInput {
            if let device = inputDevicesByUID[uid] {
                logger.info("Input device connected: \(device.name) (\(uid))")
                onInputDeviceConnected?(uid, device.name)
            }
        }

        // Always notify, even when no real input/output device changed: a
        // coreaudiod restart destroys our private aggregate devices and surfaces
        // as a bare device-list change (no per-device disconnect), so this is the
        // hook that lets the engine revalidate tap liveness in that case.
        if notifyIfUnchanged || previousOutputUIDs != currentOutputUIDs || previousInputUIDs != currentInputUIDs {
            onDeviceListChanged?()
        }
    }

}
