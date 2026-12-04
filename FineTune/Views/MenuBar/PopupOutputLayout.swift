/// Displays every available output, with the active output first when present.
struct PopupOutputLayout {
    let visibleDevices: [AudioDevice]

    init(devices: [AudioDevice], defaultUID: String?) {
        guard let active = devices.first(where: { $0.uid == defaultUID }) else {
            visibleDevices = devices
            return
        }
        visibleDevices = [active] + devices.filter { $0.uid != active.uid }
    }
}
