// FineTune/Audio/Engine/AudioEngine+DevicePriority.swift
import AudioToolbox
import Foundation
import os
import UserNotifications

@MainActor
extension AudioEngine {
    /// Output devices sorted by user-defined priority order.
    /// Devices in the priority list appear in that order; new/unknown devices are appended alphabetically.
    var prioritySortedOutputDevices: [AudioDevice] {
        let devices = outputDevices
        let priorityOrder = settingsManager.devicePriorityOrder
        let devicesByUID = Dictionary(devices.map { ($0.uid, $0) }, uniquingKeysWith: { _, latest in latest })

        // Collect devices in priority order (skip stale UIDs)
        var sorted: [AudioDevice] = []
        var seen = Set<String>()
        for uid in priorityOrder {
            if let device = devicesByUID[uid] {
                sorted.append(device)
                seen.insert(uid)
            }
        }

        // Append new devices alphabetically
        let remaining = devices
            .filter { !seen.contains($0.uid) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        sorted.append(contentsOf: remaining)

        return sorted
    }

    /// Input devices sorted by user-defined priority order.
    var prioritySortedInputDevices: [AudioDevice] {
        let devices = inputDevices
        let priorityOrder = settingsManager.inputDevicePriorityOrder
        let devicesByUID = Dictionary(devices.map { ($0.uid, $0) }, uniquingKeysWith: { _, latest in latest })

        var sorted: [AudioDevice] = []
        var seen = Set<String>()
        for uid in priorityOrder {
            if let device = devicesByUID[uid] {
                sorted.append(device)
                seen.insert(uid)
            }
        }

        let remaining = devices
            .filter { !seen.contains($0.uid) }
            .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
        sorted.append(contentsOf: remaining)

        return sorted
    }

    /// Registers any output devices not yet in the priority list.
    /// Call this when devices change (not from computed properties).
    func registerNewDevicesInPriority() {
        for device in outputDevices {
            settingsManager.ensureDeviceInPriority(device.uid)
        }
        for device in inputDevices {
            settingsManager.ensureInputDeviceInPriority(device.uid)
        }
    }

    /// Returns the highest-priority device that is both connected and alive.
    /// `isDeviceAlive()` is checked internally — callers never need to check separately.
    static func resolveHighestPriority(
        priorityOrder: [String],
        connectedDevices: [AudioDevice],
        excluding: String? = nil,
        isAlive: ((AudioDeviceID) -> Bool)? = nil
    ) -> AudioDevice? {
        let aliveCheck = isAlive ?? { $0.isDeviceAlive() }
        let connected = Dictionary(
            connectedDevices.map { ($0.uid, $0) },
            uniquingKeysWith: { _, latest in latest }
        )
        for uid in priorityOrder {
            guard uid != excluding,
                  let device = connected[uid],
                  aliveCheck(device.id) else { continue }
            return device
        }
        // Fallback: any alive connected device not excluded
        return connectedDevices.first {
            $0.uid != excluding && aliveCheck($0.id)
        }
    }
    /// Records both manual and automatic selections for disconnect recovery.
    func confirmDefaultOutput(_ uid: String, routeApps: Bool = true) {
        if uid != lastConfirmedDefaultUID {
            previousOutputUIDs.removeAll { $0 == uid }
            if let previous = lastConfirmedDefaultUID,
               let device = deviceMonitor.device(for: previous),
               isAliveCheck(device.id) {
                previousOutputUIDs.append(previous)
            }
            lastConfirmedDefaultUID = uid
        }
        if routeApps { routeFollowsDefaultApps(to: uid) }
    }

    @discardableResult
    func selectDefaultOutput(_ device: AudioDevice, routeApps: Bool = true) -> Bool {
        // Some monitor implementations deliver the HAL write callback synchronously.
        isSettingDefaultOutput = true
        defer { isSettingDefaultOutput = false }
        if deviceVolumeMonitor.readCurrentDefaultOutputUID() != device.uid {
            guard deviceVolumeMonitor.setDefaultDevice(device.id),
                  deviceVolumeMonitor.readCurrentDefaultOutputUID() == device.uid else { return false }
        }
        confirmDefaultOutput(device.uid, routeApps: routeApps)
        return true
    }

    func cancelPendingOutputSelection() {
        pendingConnectedOutputUID = nil
        outputSelectionRetryTask?.cancel()
        outputSelectionRetryTask = nil
        retryingOutputUID = nil
    }

    /// Retries only this selection. A newer automatic or manual selection cancels it.
    func retryDefaultOutput(_ uid: String, onConfirmed: (@MainActor () -> Void)? = nil) {
        outputSelectionRetryTask?.cancel()
        retryingOutputUID = uid
        let initialOutput = deviceVolumeMonitor.readCurrentDefaultOutputUID()
        outputSelectionRetryTask = Task { @MainActor [weak self] in
            defer {
                if !Task.isCancelled {
                    self?.outputSelectionRetryTask = nil
                    self?.retryingOutputUID = nil
                }
            }
            for delay in [Duration.milliseconds(100), .milliseconds(250)] {
                try? await Task.sleep(for: delay)
                guard let self, !Task.isCancelled,
                      let device = self.deviceMonitor.device(for: uid) else { return }
                let current = self.deviceVolumeMonitor.readCurrentDefaultOutputUID()
                // An independent change to a live output takes precedence.
                if let current, current != initialOutput, current != uid { return }
                guard self.isAliveCheck(device.id),
                      self.selectDefaultOutput(device, routeApps: onConfirmed == nil) else { continue }
                onConfirmed?()
                return
            }
            self?.logger.warning("Could not confirm the requested default output after retrying")
        }
    }

    func fallbackOutput(excluding uid: String) -> AudioDevice? {
        let candidates = [lastConfirmedDefaultUID].compactMap { $0 }
            + Array(previousOutputUIDs.reversed())
            + [deviceVolumeMonitor.defaultDeviceUID].compactMap { $0 }
        for candidate in candidates where candidate != uid {
            if let device = deviceMonitor.device(for: candidate), isAliveCheck(device.id) {
                return device
            }
        }
        return outputDevices.first { $0.uid != uid && isAliveCheck($0.id) }
    }

    /// Ensures system default input matches highest-priority alive connected input device.
    /// Returns the resolved target UID.
    @discardableResult
    func reEvaluateInputDefault(excluding: String? = nil) -> String? {
        guard let target = Self.resolveHighestPriority(
            priorityOrder: settingsManager.inputDevicePriorityOrder,
            connectedDevices: inputDevices,
            excluding: excluding,
            isAlive: isAliveCheck
        ) else { return nil }

        if target.uid != deviceVolumeMonitor.defaultInputDeviceUID {
            if deviceVolumeMonitor.setDefaultInputDevice(target.id) {
                inputEchoTracker.increment(target.uid)
                logger.info("Default input → \(target.name)")
            }
        }
        return target.uid
    }

    /// Routes all followsDefault apps to the given device UID and switches their taps.
    /// Early-exits if all apps are already routed to the target (avoids unnecessary tap switches).
    func routeFollowsDefaultApps(to targetUID: String) {
        guard !followsDefault.allSatisfy({ appDeviceRouting[$0] == targetUID }) else { return }

        for pid in followsDefault {
            appDeviceRouting[pid] = targetUID
        }

        var tapsToSwitch: [(app: AudioApp, tap: any ProcessTapControlling)] = []
        for app in apps {
            guard followsDefault.contains(app.id), let tap = taps[app.id] else { continue }
            tapsToSwitch.append((app, tap))
        }
        guard !tapsToSwitch.isEmpty else { return }

        Task {
            for (app, tap) in tapsToSwitch {
                guard self.followsDefault.contains(app.id),
                      self.appDeviceRouting[app.id] == targetUID else { continue }
                let preferredTapSourceUID = self.preferredTapSourceDeviceUID(forOutputUIDs: [targetUID], isFollowsDefault: true)
                if await self.switchDeviceWithRetry(tap, to: [targetUID], preferredTapSourceDeviceUID: preferredTapSourceUID) {
                    self.applyTapOutputState(to: tap, for: app.id, deviceUIDs: [targetUID])
                    self.applyAutoEQToTap(tap)
                }
            }
        }
    }

    /// Switches/updates a tap's output device(s) with bounded retries. CoreAudio
    /// device switches can fail transiently (target just (re)connected, source just
    /// died, HAL momentarily busy); without a retry the app is left on a wrong or
    /// dead device with no recovery. Returns whether the switch ultimately succeeded.
    @discardableResult
    func switchDeviceWithRetry(
        _ tap: any ProcessTapControlling,
        to uids: [String],
        preferredTapSourceDeviceUID: String?,
        sourceDeviceDead: Bool = false,
        multiDevice: Bool = false,
        attempts: Int = 3
    ) async -> Bool {
        for attempt in 1...max(1, attempts) {
            do {
                if multiDevice {
                    try await tap.updateDevices(to: uids, preferredTapSourceDeviceUID: preferredTapSourceDeviceUID, sourceDeviceDead: sourceDeviceDead)
                } else {
                    guard let uid = uids.first else { return false }
                    try await tap.switchDevice(to: uid, preferredTapSourceDeviceUID: preferredTapSourceDeviceUID, sourceDeviceDead: sourceDeviceDead)
                }
                return true
            } catch is CancellationError {
                return false  // a newer switch superseded this one — don't fight it
            } catch {
                logger.warning("Device switch attempt \(attempt)/\(attempts) failed for \(tap.app.name): \(error.localizedDescription)")
                if attempt < attempts {
                    try? await Task.sleep(for: .milliseconds(400))
                }
            }
        }
        logger.error("Device switch gave up after \(attempts) attempts for \(tap.app.name)")
        return false
    }

    /// Called when device disappears - updates routing and switches taps immediately
    func handleDeviceDisconnected(_ deviceUID: String, name deviceName: String) {
        // Clean up alive watcher — use UID lookup since device is already removed from monitor
        removeAliveWatcher(forUID: deviceUID)

        if pendingConnectedOutputUID == deviceUID || retryingOutputUID == deviceUID {
            cancelPendingOutputSelection()
        }
        previousOutputUIDs.removeAll { $0 == deviceUID }

        // macOS may already have changed the default before the disconnect callback.
        let wasDefaultOutput = deviceUID == (lastConfirmedDefaultUID ?? deviceVolumeMonitor.defaultDeviceUID)
        let preferred = fallbackOutput(excluding: deviceUID)
        guard wasDefaultOutput else {
            routeAppsAfterOutputDisconnect(deviceUID, name: deviceName, fallback: preferred)
            return
        }

        if let preferred, selectDefaultOutput(preferred, routeApps: false) {
            routeAppsAfterOutputDisconnect(deviceUID, name: deviceName, fallback: preferred)
            routeFollowsDefaultApps(to: preferred.uid)
            return
        }

        // If the write failed, use only an output the HAL actually selected.
        let actual = deviceVolumeMonitor.readCurrentDefaultOutputUID().flatMap { uid -> AudioDevice? in
            guard uid != deviceUID, let device = deviceMonitor.device(for: uid),
                  isAliveCheck(device.id) else { return nil }
            return device
        }
        if let actual {
            confirmDefaultOutput(actual.uid, routeApps: false)
        } else {
            lastConfirmedDefaultUID = nil
        }
        routeAppsAfterOutputDisconnect(deviceUID, name: deviceName, fallback: actual)
        if let actual { routeFollowsDefaultApps(to: actual.uid) }

        if let preferred, preferred.uid != actual?.uid, pendingConnectedOutputUID == nil {
            retryDefaultOutput(preferred.uid) { [weak self] in
                guard let self else { return }
                if actual == nil {
                    self.routeAppsAfterOutputDisconnect(deviceUID, name: deviceName, fallback: preferred)
                }
                self.routeFollowsDefaultApps(to: preferred.uid)
            }
        }
    }

    private func routeAppsAfterOutputDisconnect(_ deviceUID: String, name deviceName: String, fallback fallbackDevice: AudioDevice?) {
        var affectedApps: [AudioApp] = []
        var singleModeTapsToSwitch: [(tap: any ProcessTapControlling, fallbackUID: String)] = []
        var multiModeTapsToUpdate: [(tap: any ProcessTapControlling, remainingUIDs: [String])] = []

        // Iterate over taps instead of apps - apps list may be empty if disconnected device
        // was the system default (CoreAudio removes app from process list when output disappears)
        for tap in taps.values {
            let app = tap.app
            let mode = getDeviceSelectionMode(for: app)

            // Check if this tap uses the disconnected device
            guard tap.currentDeviceUIDs.contains(deviceUID) else { continue }

            affectedApps.append(app)

            if mode == .multi && tap.currentDeviceUIDs.count > 1 {
                // Multi-device mode: remove disconnected device, keep others
                let remainingUIDs = tap.currentDeviceUIDs.filter { $0 != deviceUID }.sorted()
                if !remainingUIDs.isEmpty {
                    multiModeTapsToUpdate.append((tap: tap, remainingUIDs: remainingUIDs))
                    // Update in-memory selection to remove disconnected device (don't persist)
                    var currentSelection = volumeState.getSelectedDeviceUIDs(for: app.id)
                    currentSelection.remove(deviceUID)
                    volumeState.setSelectedDeviceUIDs(for: app.id, to: currentSelection, identifier: nil)
                    continue
                }
                // All devices gone in multi-mode, fall through to single-device fallback
            }

            // Single-device mode (or multi-mode with no remaining devices): switch to fallback
            // Keep the persisted device so an explicit route can be restored on reconnection.
            followsDefault.insert(app.id)
            if let fallback = fallbackDevice {
                appDeviceRouting[app.id] = fallback.uid
                singleModeTapsToSwitch.append((tap: tap, fallbackUID: fallback.uid))
            } else {
                appDeviceRouting.removeValue(forKey: app.id)
                logger.error("No fallback device available for \(app.name)")
            }
        }

        // Execute device switches
        if !singleModeTapsToSwitch.isEmpty || !multiModeTapsToUpdate.isEmpty {
            if !singleModeTapsToSwitch.isEmpty {
                recordRouteFallback(reason: "deviceDisconnected:\(deviceUID)")
            }
            if !multiModeTapsToUpdate.isEmpty {
                recordRouteFallback(reason: "deviceDisconnected:\(deviceUID)", isMultiDevice: true)
            }

            Task {
                // Handle single-mode switches — source device is dead, skip crossfade
                for (tap, fallbackUID) in singleModeTapsToSwitch {
                    guard self.appDeviceRouting[tap.app.id] == fallbackUID else { continue }
                    let preferredTapSourceUID = self.preferredTapSourceDeviceUID(forOutputUIDs: [fallbackUID], isFollowsDefault: true)
                    if await self.switchDeviceWithRetry(tap, to: [fallbackUID], preferredTapSourceDeviceUID: preferredTapSourceUID, sourceDeviceDead: true) {
                        self.applyTapOutputState(to: tap, for: tap.app.id, deviceUIDs: [fallbackUID])
                        self.applyAutoEQToTap(tap)
                    }
                }

                // Handle multi-mode updates (remove disconnected device from aggregate)
                // Source device is dead, skip crossfade
                for (tap, remainingUIDs) in multiModeTapsToUpdate {
                    let preferredTapSourceUID = self.preferredTapSourceDeviceUID(forOutputUIDs: remainingUIDs, isFollowsDefault: self.followsDefault.contains(tap.app.id))
                    if await self.switchDeviceWithRetry(tap, to: remainingUIDs, preferredTapSourceDeviceUID: preferredTapSourceUID, sourceDeviceDead: true, multiDevice: true) {
                        self.applyTapOutputState(to: tap, for: tap.app.id, deviceUIDs: remainingUIDs)
                        self.logger.debug("Removed \(deviceName) from \(tap.app.name) multi-device output")
                    }
                }
            }
        }

        if !affectedApps.isEmpty {
            let fallbackName = fallbackDevice?.name ?? "none"
            logger.info("\(deviceName) disconnected, \(affectedApps.count) app(s) affected")
            if settingsManager.appSettings.showDeviceDisconnectAlerts {
                showDisconnectNotification(deviceName: deviceName, fallbackName: fallbackName, affectedApps: affectedApps)
            }
        }
    }

    /// Called when a device appears - switches pinned apps back to their preferred device
    func handleDeviceConnected(_ deviceUID: String, name deviceName: String) {
        // Register newly connected device in priority list
        settingsManager.ensureDeviceInPriority(deviceUID)

        var affectedApps: [AudioApp] = []
        var tapsToSwitch: [any ProcessTapControlling] = []

        // Iterate over taps for consistency with handleDeviceDisconnected
        for tap in taps.values {
            let app = tap.app

            // Skip apps that are PERSISTED as following default - they don't have explicit device preferences
            // Note: in-memory followsDefault may include temporarily displaced apps, so check persisted state
            guard !settingsManager.isFollowingDefault(for: app.persistenceIdentifier) else { continue }

            // Check if this app was pinned to the reconnected device (from persisted settings)
            let persistedUID = settingsManager.getDeviceRouting(for: app.persistenceIdentifier)
            guard persistedUID == deviceUID else { continue }

            // App was pinned to this device - switch it back
            guard appDeviceRouting[app.id] != deviceUID else { continue }

            affectedApps.append(app)
            appDeviceRouting[app.id] = deviceUID
            // Remove from followsDefault since we're restoring explicit routing
            followsDefault.remove(app.id)
            tapsToSwitch.append(tap)
        }

        if !tapsToSwitch.isEmpty {
            Task {
                for tap in tapsToSwitch {
                    let preferredTapSourceUID = self.preferredTapSourceDeviceUID(forOutputUIDs: [deviceUID], isFollowsDefault: false)
                    if await self.switchDeviceWithRetry(tap, to: [deviceUID], preferredTapSourceDeviceUID: preferredTapSourceUID) {
                        self.applyTapOutputState(to: tap, for: tap.app.id, deviceUIDs: [deviceUID])
                        self.applyAutoEQToTap(tap)
                    }
                }
            }
        }

        // Second pass: restore multi-device apps that had this device in their selection
        var multiModeTapsToUpdate: [any ProcessTapControlling] = []
        for tap in taps.values {
            let app = tap.app
            guard settingsManager.getDeviceSelectionMode(for: app.persistenceIdentifier) == .multi else { continue }
            guard let persistedUIDs = settingsManager.getSelectedDeviceUIDs(for: app.persistenceIdentifier),
                  persistedUIDs.contains(deviceUID) else { continue }
            let currentUIDs = volumeState.getSelectedDeviceUIDs(for: app.id)
            guard !currentUIDs.contains(deviceUID) else { continue }

            // Add the reconnected device back to in-memory selection
            var updatedUIDs = currentUIDs
            updatedUIDs.insert(deviceUID)
            volumeState.setSelectedDeviceUIDs(for: app.id, to: updatedUIDs, identifier: app.persistenceIdentifier)
            multiModeTapsToUpdate.append(tap)
        }

        if !multiModeTapsToUpdate.isEmpty {
            Task {
                for tap in multiModeTapsToUpdate {
                    await self.updateTapForCurrentMode(for: tap.app)
                }
            }
            logger.info("\(deviceName) reconnected, restored to \(multiModeTapsToUpdate.count) multi-device app(s)")
        }

        if !affectedApps.isEmpty {
            logger.info("\(deviceName) reconnected, switched \(affectedApps.count) app(s) back")
            if settingsManager.appSettings.showDeviceDisconnectAlerts {
                showReconnectNotification(deviceName: deviceName, affectedApps: affectedApps)
            }
        }

        if lastConfirmedDefaultUID == nil {
            lastConfirmedDefaultUID = deviceVolumeMonitor.defaultDeviceUID
        }
        cancelPendingOutputSelection()
        pendingConnectedOutputUID = deviceUID
        selectConnectedOutputIfReady(deviceUID, name: deviceName)
    }

    func selectConnectedOutputIfReady(_ uid: String, name: String) {
        guard pendingConnectedOutputUID == uid, let device = deviceMonitor.device(for: uid) else { return }
        guard isAliveCheck(device.id) else {
            installAliveWatcher(deviceID: device.id, uid: uid, name: name)
            return
        }
        pendingConnectedOutputUID = nil
        if !selectDefaultOutput(device) {
            retryDefaultOutput(uid)
        }
    }

    // MARK: - Alive Watchers

    /// Installs a one-shot HAL listener for kAudioDevicePropertyDeviceIsAlive on a device
    /// that is present but not yet alive. Self-removes after firing or timeout.
    func installAliveWatcher(deviceID: AudioDeviceID, uid: String, name: String) {
        guard aliveWatchers[deviceID] == nil else { return }

        var address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        let block: AudioObjectPropertyListenerBlock = { [weak self] _, _ in
            Task { @MainActor [weak self] in
                guard let self, self.aliveWatchers[deviceID]?.uid == uid,
                      self.isAliveCheck(deviceID) else { return }
                self.removeAliveWatcher(deviceID)
                self.selectConnectedOutputIfReady(uid, name: name)
            }
        }

        let status = AudioObjectAddPropertyListenerBlock(deviceID, &address, .main, block)
        guard status == noErr else {
            logger.warning("Failed to install alive watcher for \(name) (\(deviceID)): \(status)")
            return
        }

        let timeoutTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(30))
            guard let self, !Task.isCancelled else { return }
            self.logger.debug("Alive watcher timed out for \(name) (\(uid))")
            self.removeAliveWatcher(deviceID)
            if self.pendingConnectedOutputUID == uid {
                self.pendingConnectedOutputUID = nil
            }
        }

        aliveWatchers[deviceID] = (uid: uid, block: block, timeout: timeoutTask)
        logger.debug("Installed alive watcher for \(name) (\(uid))")
    }

    /// Removes a one-shot alive watcher by device ID, cleaning up the HAL listener and timeout.
    func removeAliveWatcher(_ deviceID: AudioDeviceID) {
        guard let watcher = aliveWatchers.removeValue(forKey: deviceID) else { return }
        watcher.timeout.cancel()

        let address = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyDeviceIsAlive,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        HALListenerRetirement.remove(deviceID, address: address, block: watcher.block)
    }

    /// Removes a one-shot alive watcher by device UID. Used during disconnect when the
    /// device is already removed from the monitor's list and device(for:) returns nil.
    func removeAliveWatcher(forUID uid: String) {
        guard let (deviceID, _) = aliveWatchers.first(where: { $0.value.uid == uid }) else { return }
        removeAliveWatcher(deviceID)
    }
    func handleDefaultDeviceChanged(_ newDefaultUID: String) {
        guard !isSettingDefaultOutput, newDefaultUID != lastConfirmedDefaultUID else { return }

        // The HAL may report a new default before it reports the jack/device list change.
        // Reconcile that change before treating the default notification as a manual choice.
        let priorDefault = lastConfirmedDefaultUID
        (deviceMonitor as? AudioDeviceMonitor)?.refreshForDefaultOutputChange(newDefaultUID)
        guard lastConfirmedDefaultUID == priorDefault else { return }

        let priorOutputDisappeared = priorDefault.map { uid in
            deviceMonitor.device(for: uid).map { isAliveCheck($0.id) } != true
        } ?? false

        if priorOutputDisappeared, let priorDefault,
           let fallback = fallbackOutput(excluding: priorDefault), fallback.uid != newDefaultUID {
            if selectDefaultOutput(fallback) { return }
            if retryingOutputUID != fallback.uid { retryDefaultOutput(fallback.uid) }
        }

        guard let newDevice = deviceMonitor.device(for: newDefaultUID) else {
            recordUnknownDefaultDevice()
            logger.debug("Default changed to unknown device \(newDefaultUID), deferring to device list refresh")
            return
        }
        if !isAliveCheck(newDevice.id) {
            if let fallback = fallbackOutput(excluding: newDefaultUID) {
                selectDefaultOutput(fallback)
            }
        } else {
            if !priorOutputDisappeared { cancelPendingOutputSelection() }
            recordDefaultDeviceChange()
            confirmDefaultOutput(newDefaultUID)

            let affectedApps = apps.filter { followsDefault.contains($0.id) }
            if !affectedApps.isEmpty {
                let deviceName = deviceMonitor.device(for: newDefaultUID)?.name ?? "Default Output"
                logger.info("Default changed to \(deviceName), \(affectedApps.count) app(s) following")
                if settingsManager.appSettings.showDeviceDisconnectAlerts {
                    showDefaultChangedNotification(newDeviceName: deviceName, affectedApps: affectedApps)
                }
            }
        }
    }

    /// Returns the preferred tap source device UID for stream-specific capture.
    /// Only follows-default apps use stream-specific taps (multichannel preserved, tap always
    /// valid because the app switches device when default changes). Explicitly-routed apps
    /// always use stereo mixdown (nil) — their tap never goes stale when the default changes.
    func preferredTapSourceDeviceUID(forOutputUIDs outputUIDs: [String], isFollowsDefault: Bool) -> String? {
        guard isFollowsDefault else { return nil }
        guard let defaultUID = lastConfirmedDefaultUID ?? deviceVolumeMonitor.defaultDeviceUID else { return nil }
        return outputUIDs.contains(defaultUID) ? defaultUID : nil
    }
}
