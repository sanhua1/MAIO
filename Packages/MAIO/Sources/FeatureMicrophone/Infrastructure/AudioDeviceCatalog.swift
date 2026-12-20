import CoreAudio
import Foundation

/// CoreAudio 输入设备枚举、UID 解析（含隐藏设备）与热插拔监听。
public final class AudioDeviceCatalog: @unchecked Sendable {
    private let listenerQueue = DispatchQueue(label: "app.maio.microphone.device-watch")
    private var devicesListenerBlock: AudioObjectPropertyListenerBlock?
    private var defaultInputListenerBlock: AudioObjectPropertyListenerBlock?
    private var defaultOutputListenerBlock: AudioObjectPropertyListenerBlock?
    private var isListening = false

    public init() {}

    deinit {
        stopListening()
    }

    /// 枚举当前系统中所有拥有输入通道的音频设备。
    public func inputDevices() -> [AudioInputDevice] {
        let defaultID = defaultInputDeviceID()
        let ids = allDeviceIDs()
        var result: [AudioInputDevice] = []
        result.reserveCapacity(ids.count)
        for id in ids {
            let channels = channelCount(id, scope: kAudioObjectPropertyScopeInput)
            guard channels > 0,
                  let uid = stringProperty(id, selector: kAudioDevicePropertyDeviceUID),
                  let name = stringProperty(id, selector: kAudioObjectPropertyName)
            else { continue }
            let rate = sampleRate(id)
            let transport = uint32Property(id, selector: kAudioDevicePropertyTransportType) ?? 0
            let isVirtual = transport == kAudioDeviceTransportTypeVirtual
                || transport == kAudioDeviceTransportTypeAggregate
            result.append(AudioInputDevice(
                uid: uid,
                name: name,
                channelCount: channels,
                sampleRate: rate,
                isDefaultInput: id == defaultID,
                isVirtualLoopback: isVirtual,
            ))
        }
        return result
    }

    /// 按 DeviceUID 解析 AudioObjectID（对 `IsHidden = 1` 的隐藏桥接设备同样生效）。
    public func deviceID(forUID uid: String) -> AudioObjectID? {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyTranslateUIDToDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain,
        )
        var cfUID = uid as CFString
        var devID = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        let status = withUnsafePointer(to: &cfUID) { ptr in
            AudioObjectGetPropertyData(
                AudioObjectID(kAudioObjectSystemObject),
                &addr,
                UInt32(MemoryLayout<CFString>.size),
                ptr,
                &size,
                &devID,
            )
        }
        guard status == noErr, devID != kAudioObjectUnknown else { return nil }
        return devID
    }

    /// 读取当前系统默认输出设备的 UID（用于监听用户切换音响/耳机时重绑 AEC 参考流）。
    public func defaultOutputDeviceUID() -> String? {
        defaultOutputDeviceID().flatMap { stringProperty($0, selector: kAudioDevicePropertyDeviceUID) }
    }

    /// 当前系统默认输出设备。
    public func defaultOutputDeviceID() -> AudioObjectID? {
        var devAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain,
        )
        var devID = AudioObjectID(kAudioObjectUnknown)
        var devSize = UInt32(MemoryLayout<AudioObjectID>.size)
        guard AudioObjectGetPropertyData(
            AudioObjectID(kAudioObjectSystemObject), &devAddr, 0, nil, &devSize, &devID,
        ) == noErr, devID != kAudioObjectUnknown else { return nil }
        return devID
    }

    /// 设备显示名。
    public func deviceName(_ id: AudioObjectID) -> String? {
        stringProperty(id, selector: kAudioObjectPropertyName)
    }

    /// 设备标称采样率。
    public func nominalSampleRate(_ id: AudioObjectID) -> Double {
        sampleRate(id)
    }

    /// 监听系统音频设备插拔、驱动重载或默认输入变化。
    public func startListening(onChange: @escaping @Sendable () -> Void) {
        guard !isListening else { return }
        isListening = true
        let block: AudioObjectPropertyListenerBlock = { _, _ in
            onChange()
        }
        devicesListenerBlock = block
        defaultInputListenerBlock = block
        defaultOutputListenerBlock = block

        var devAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain,
        )
        var defAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain,
        )
        var defOutAddr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultOutputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain,
        )
        let sys = AudioObjectID(kAudioObjectSystemObject)
        AudioObjectAddPropertyListenerBlock(sys, &devAddr, listenerQueue, block)
        AudioObjectAddPropertyListenerBlock(sys, &defAddr, listenerQueue, block)
        AudioObjectAddPropertyListenerBlock(sys, &defOutAddr, listenerQueue, block)
    }

    public func stopListening() {
        guard isListening else { return }
        isListening = false
        let sys = AudioObjectID(kAudioObjectSystemObject)
        if let block = devicesListenerBlock {
            var devAddr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDevices,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain,
            )
            AudioObjectRemovePropertyListenerBlock(sys, &devAddr, listenerQueue, block)
            devicesListenerBlock = nil
        }
        if let block = defaultInputListenerBlock {
            var defAddr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultInputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain,
            )
            AudioObjectRemovePropertyListenerBlock(sys, &defAddr, listenerQueue, block)
            defaultInputListenerBlock = nil
        }
        if let block = defaultOutputListenerBlock {
            var defOutAddr = AudioObjectPropertyAddress(
                mSelector: kAudioHardwarePropertyDefaultOutputDevice,
                mScope: kAudioObjectPropertyScopeGlobal,
                mElement: kAudioObjectPropertyElementMain,
            )
            AudioObjectRemovePropertyListenerBlock(sys, &defOutAddr, listenerQueue, block)
            defaultOutputListenerBlock = nil
        }
    }

    private func allDeviceIDs() -> [AudioObjectID] {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDevices,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain,
        )
        var size: UInt32 = 0
        let sys = AudioObjectID(kAudioObjectSystemObject)
        guard AudioObjectGetPropertyDataSize(sys, &addr, 0, nil, &size) == noErr, size > 0 else {
            return []
        }
        let count = Int(size) / MemoryLayout<AudioObjectID>.size
        var ids = [AudioObjectID](repeating: 0, count: count)
        guard AudioObjectGetPropertyData(sys, &addr, 0, nil, &size, &ids) == noErr else {
            return []
        }
        return ids
    }

    private func defaultInputDeviceID() -> AudioObjectID {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioHardwarePropertyDefaultInputDevice,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain,
        )
        var id = AudioObjectID(kAudioObjectUnknown)
        var size = UInt32(MemoryLayout<AudioObjectID>.size)
        _ = AudioObjectGetPropertyData(AudioObjectID(kAudioObjectSystemObject), &addr, 0, nil, &size, &id)
        return id
    }

    private func channelCount(_ id: AudioObjectID, scope: AudioObjectPropertyScope) -> Int {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyStreamConfiguration,
            mScope: scope,
            mElement: kAudioObjectPropertyElementMain,
        )
        var size: UInt32 = 0
        guard AudioObjectGetPropertyDataSize(id, &addr, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(
            byteCount: Int(size),
            alignment: MemoryLayout<AudioBufferList>.alignment,
        )
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private func stringProperty(_ id: AudioObjectID, selector: AudioObjectPropertySelector) -> String? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain,
        )
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr,
              let cf = value?.takeRetainedValue()
        else { return nil }
        return cf as String
    }

    private func uint32Property(_ id: AudioObjectID, selector: AudioObjectPropertySelector) -> UInt32? {
        var addr = AudioObjectPropertyAddress(
            mSelector: selector,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain,
        )
        var value: UInt32 = 0
        var size = UInt32(MemoryLayout<UInt32>.size)
        return AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value) == noErr ? value : nil
    }

    private func sampleRate(_ id: AudioObjectID) -> Double {
        var addr = AudioObjectPropertyAddress(
            mSelector: kAudioDevicePropertyNominalSampleRate,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain,
        )
        var value: Float64 = AudioConstants.sampleRate
        var size = UInt32(MemoryLayout<Float64>.size)
        _ = AudioObjectGetPropertyData(id, &addr, 0, nil, &size, &value)
        return value
    }
}
