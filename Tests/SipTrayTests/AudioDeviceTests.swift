import Foundation

@main
struct AudioDeviceTests {
    static func main() {
        let service = AudioDeviceService()
        for kind in [AudioRouteKind.microphone, .speaker] {
            let preferred = HostAudioDevice(id: "preferred", coreAudioID: 10, name: "Preferred", isOnline: true, kind: kind)
            let secondary = HostAudioDevice(id: "secondary", coreAudioID: 20, name: "Secondary", isOnline: true, kind: kind)
            let offline = HostAudioDevice(id: "preferred", coreAudioID: 10, name: "Preferred", isOnline: false, kind: kind)
            let selection = ["preferred", "secondary", AudioDeviceService.systemDefaultID]
            func chosen(_ devices: [HostAudioDevice]) -> String {
                service.preferredDeviceName(for: kind, selectedIDs: selection, devices: devices)
            }
            precondition(chosen([preferred, secondary]) == "Preferred")
            precondition(chosen([offline, secondary]) == "Secondary")
            precondition(chosen([preferred, secondary]) == "Preferred")
            precondition(chosen([]) == "System Default")
            let oldDefault = HostAudioDevice(id: AudioDeviceService.systemDefaultID, coreAudioID: 10, name: "System Default", isOnline: true, kind: kind)
            let newDefault = HostAudioDevice(id: AudioDeviceService.systemDefaultID, coreAudioID: 20, name: "System Default", isOnline: true, kind: kind)
            precondition([kind: [oldDefault]] != [kind: [newDefault]])

            var catalog = [kind: [preferred, secondary]]
            for cycle in 1...20 {
                catalog = service.mergeDeviceCatalog(existing: catalog, discovered: [kind: [secondary]])
                precondition(catalog[kind]!.first(where: { $0.id == preferred.id })?.isOnline == false)
                let reconnected = HostAudioDevice(id: "reconnected-\(cycle)", coreAudioID: UInt32(100 + cycle), name: preferred.name, isOnline: true, kind: kind)
                let discovered = [kind: [reconnected, secondary]]
                for _ in 0..<10 {
                    catalog = service.mergeDeviceCatalog(existing: catalog, discovered: discovered)
                    let restored = catalog[kind]!.filter { $0.id == preferred.id }
                    precondition(restored.count == 1 && restored[0].isOnline)
                    precondition(restored[0].coreAudioID == reconnected.coreAudioID)
                    precondition(catalog[kind]!.count == 2)
                    precondition(chosen(catalog[kind]!) == "Preferred")
                }
            }
            let sameName = HostAudioDevice(id: "other", coreAudioID: 30, name: preferred.name, isOnline: false, kind: kind)
            let exact = service.mergeDeviceCatalog(existing: [kind: [sameName, preferred]], discovered: [kind: [preferred]])
            precondition(exact[kind]!.first(where: { $0.id == "other" })?.isOnline == false)
            precondition(exact[kind]!.first(where: { $0.id == preferred.id })?.coreAudioID == preferred.coreAudioID)
        }
        print("Audio selection checks passed: removal, reconnection, priority, default-device identity.")
    }
}
