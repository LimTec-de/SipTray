import AppKit
import CoreAudio
import Foundation

final class AudioDeviceService {
    static let systemDefaultID = "system-default"

    func mergeDeviceCatalog(
        existing: [AudioRouteKind: [HostAudioDevice]],
        discovered: [AudioRouteKind: [HostAudioDevice]]
    ) -> [AudioRouteKind: [HostAudioDevice]] {
        var merged: [AudioRouteKind: [HostAudioDevice]] = [:]

        for kind in AudioRouteKind.allCases {
            let current = existing[kind, default: []]
            let latest = discovered[kind, default: []]
            let latestByID = Dictionary(uniqueKeysWithValues: latest.map { ($0.id, $0) })
            let exactIDs = Set(current.map(\.id)).intersection(latestByID.keys)
            var unmatchedLatest = latest.filter { $0.id != AudioDeviceService.systemDefaultID && !exactIDs.contains($0.id) }
            var combined: [HostAudioDevice] = []
            var seenIDs = Set<String>()

            for device in current {
                if let updated = latestByID[device.id] {
                    combined.append(updated)
                } else if device.id == AudioDeviceService.systemDefaultID {
                    combined.append(device)
                } else if let matchedIndex = unmatchedLatest.firstIndex(where: { candidate in
                    canRestoreExistingAudioDevice(existing: device, discovered: candidate)
                }) {
                    let matched = unmatchedLatest.remove(at: matchedIndex)
                    combined.append(
                        HostAudioDevice(
                            id: device.id,
                            coreAudioID: matched.coreAudioID,
                            name: matched.name,
                            isOnline: matched.isOnline,
                            kind: device.kind
                        )
                    )
                } else {
                    combined.append(
                        HostAudioDevice(
                            id: device.id,
                            coreAudioID: 0,
                            name: device.name,
                            isOnline: false,
                            kind: device.kind
                        )
                    )
                }
                seenIDs.insert(device.id)
            }

            for device in latest where !seenIDs.contains(device.id) && unmatchedLatest.contains(where: { $0.id == device.id }) {
                combined.append(device)
            }

            let defaultDevice = combined.first(where: { $0.id == AudioDeviceService.systemDefaultID })
            let others = combined
                .filter { $0.id != AudioDeviceService.systemDefaultID }
                .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
            merged[kind] = (defaultDevice.map { [$0] } ?? []) + others
        }

        return merged
    }

    private func canRestoreExistingAudioDevice(existing: HostAudioDevice, discovered: HostAudioDevice) -> Bool {
        guard existing.kind == discovered.kind else { return false }
        guard existing.id != AudioDeviceService.systemDefaultID else { return false }
        guard discovered.id != AudioDeviceService.systemDefaultID else { return false }
        guard existing.id != discovered.id else { return false }
        return normalizedAudioDeviceMatchKey(existing.name) == normalizedAudioDeviceMatchKey(discovered.name)
    }

    private func normalizedAudioDeviceMatchKey(_ name: String) -> String {
        name
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current)
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    func loadDevices() -> [AudioRouteKind: [HostAudioDevice]] {
        [
            .ringtone: defaultOutputOption(kind: .ringtone) + outputDevices(kind: .ringtone),
            .speaker: defaultOutputOption(kind: .speaker) + outputDevices(kind: .speaker),
            .microphone: defaultInputOption() + inputDevices()
        ]
    }

    func preferredDeviceName(for kind: AudioRouteKind, selectedIDs: [String], devices: [HostAudioDevice]) -> String {
        let explicitDevices = selectedIDs.filter { $0 != Self.systemDefaultID }
        for id in explicitDevices {
            if let device = devices.first(where: { $0.id == id && $0.isOnline }) {
                return device.name
            }
        }

        if selectedIDs.contains(Self.systemDefaultID) {
            return "System Default"
        }

        return "Kein aktives Gerät"
    }

    private func defaultOutputOption(kind: AudioRouteKind) -> [HostAudioDevice] {
        let id = intProperty(objectID: AudioObjectID(kAudioObjectSystemObject), selector: kAudioHardwarePropertyDefaultOutputDevice, scope: kAudioObjectPropertyScopeGlobal)
        return [HostAudioDevice(id: Self.systemDefaultID, coreAudioID: id, name: "System Default", isOnline: id != 0, kind: kind)]
    }

    private func defaultInputOption() -> [HostAudioDevice] {
        let id = intProperty(objectID: AudioObjectID(kAudioObjectSystemObject), selector: kAudioHardwarePropertyDefaultInputDevice, scope: kAudioObjectPropertyScopeGlobal)
        return [HostAudioDevice(id: Self.systemDefaultID, coreAudioID: id, name: "System Default", isOnline: id != 0, kind: .microphone)]
    }

    private func outputDevices(kind: AudioRouteKind) -> [HostAudioDevice] {
        allAudioDeviceIDs().compactMap { deviceID in
            guard hasOutput(deviceID) else { return nil }
            let uid = deviceUID(deviceID) ?? String(deviceID)
            return HostAudioDevice(
                id: uid,
                coreAudioID: deviceID,
                name: deviceName(deviceID),
                isOnline: isOnline(deviceID),
                kind: kind
            )
        }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private func inputDevices() -> [HostAudioDevice] {
        allAudioDeviceIDs().compactMap { deviceID in
            guard hasInput(deviceID) else { return nil }
            let uid = deviceUID(deviceID) ?? String(deviceID)
            return HostAudioDevice(
                id: uid,
                coreAudioID: deviceID,
                name: deviceName(deviceID),
                isOnline: isOnline(deviceID),
                kind: .microphone
            )
        }
        .sorted { $0.name.localizedCaseInsensitiveCompare($1.name) == .orderedAscending }
    }

    private func allAudioDeviceIDs() -> [AudioDeviceID] {
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )

        var dataSize: UInt32 = 0
        let systemObjectID = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(systemObjectID, &propertyAddress, 0, nil, &dataSize) == noErr else {
            return []
        }

        let count = Int(dataSize) / MemoryLayout<AudioDeviceID>.size
        var deviceIDs = Array(repeating: AudioDeviceID(), count: count)

        guard AudioObjectGetPropertyData(systemObjectID, &propertyAddress, 0, nil, &dataSize, &deviceIDs) == noErr else {
            return []
        }

        return deviceIDs
    }

    private func deviceName(_ deviceID: AudioDeviceID) -> String {
        stringProperty(
            objectID: deviceID,
            selector: kAudioObjectPropertyName,
            scope: kAudioObjectPropertyScopeGlobal
        ) ?? "Unbekanntes Gerät"
    }

    private func deviceUID(_ deviceID: AudioDeviceID) -> String? {
        stringProperty(
            objectID: deviceID,
            selector: kAudioDevicePropertyDeviceUID,
            scope: kAudioObjectPropertyScopeGlobal
        )
    }

    private func isOnline(_ deviceID: AudioDeviceID) -> Bool {
        intProperty(
            objectID: deviceID,
            selector: kAudioDevicePropertyDeviceIsAlive,
            scope: kAudioObjectPropertyScopeGlobal
        ) == 1
    }

    private func hasOutput(_ deviceID: AudioDeviceID) -> Bool {
        streamConfigurationChannelCount(
            objectID: deviceID,
            scope: kAudioObjectPropertyScopeOutput
        ) > 0
    }

    private func hasInput(_ deviceID: AudioDeviceID) -> Bool {
        streamConfigurationChannelCount(
            objectID: deviceID,
            scope: kAudioObjectPropertyScopeInput
        ) > 0
    }

    private func streamConfigurationChannelCount(objectID: AudioObjectID, scope: AudioObjectPropertyScope) -> Int {
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )

        var dataSize: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(objectID, &propertyAddress, 0, nil, &dataSize) == noErr else {
            return 0
        }

        let audioBufferList = UnsafeMutablePointer<AudioBufferList>.allocate(capacity: Int(dataSize))
        defer { audioBufferList.deallocate() }

        guard AudioObjectGetPropertyData(objectID, &propertyAddress, 0, nil, &dataSize, audioBufferList) == noErr else {
            return 0
        }

        let buffers = UnsafeMutableAudioBufferListPointer(audioBufferList)
        return buffers.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private func stringProperty(
        objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope
    ) -> String? {
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)

        guard AudioObjectGetPropertyData(objectID, &propertyAddress, 0, nil, &size, &name) == noErr else {
            return nil
        }

        return name?.takeUnretainedValue() as String?
    }

    private func intProperty(
        objectID: AudioObjectID,
        selector: AudioObjectPropertySelector,
        scope: AudioObjectPropertyScope
    ) -> UInt32 {
        var propertyAddress = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain
        )
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        AudioObjectGetPropertyData(objectID, &propertyAddress, 0, nil, &size, &value)
        return value
    }
}
