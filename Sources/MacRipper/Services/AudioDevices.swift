import Foundation
import CoreAudio

/// An audio interface (or the Mac's own input) that can record.
struct AudioInputDevice: Identifiable, Hashable {
    let id: AudioDeviceID
    let uid: String
    let name: String
    let manufacturer: String
    let transport: String
    let channels: Int
    let channelNames: [String]
    /// Inputs the device can switch between, such as "Internal Microphone" and "Line In".
    let sources: [Source]
    let currentSource: UInt32?
    let sampleRates: [Double]
    let currentSampleRate: Double
    /// Bit depths the converters support at each sample rate; 32 means floating point.
    let bitDepths: [Double: [Int]]
    let currentBitDepth: Int?
    let hasGain: Bool

    struct Source: Identifiable, Hashable {
        let id: UInt32
        let name: String
    }

    var summary: String {
        [manufacturer, transport, "\(channels) input\(channels == 1 ? "" : "s")"].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    func bitDepths(at rate: Double) -> [Int] {
        let depths = bitDepths[rate] ?? []
        return depths.isEmpty ? [16, 24, 32] : depths
    }

    /// Channel choices: stereo pairs first, then every input on its own.
    var channelChoices: [ChannelChoice] {
        var choices: [ChannelChoice] = []
        if channels >= 2 {
            for first in stride(from: 0, to: channels - 1, by: 2) {
                choices.append(ChannelChoice(channels: [first, first + 1], label: pairLabel(first)))
            }
        }
        for channel in 0..<channels {
            choices.append(ChannelChoice(channels: [channel], label: "\(name(of: channel)) (mono)"))
        }
        return choices
    }

    private func name(of channel: Int) -> String {
        let named = channel < channelNames.count ? channelNames[channel] : ""
        return named.isEmpty ? "Input \(channel + 1)" : named
    }

    private func pairLabel(_ first: Int) -> String {
        let a = channel(first), b = channel(first + 1)
        if a.isEmpty || b.isEmpty { return "Inputs \(first + 1)+\(first + 2) (stereo)" }
        return "\(a) + \(b) (stereo)"
    }

    private func channel(_ index: Int) -> String { index < channelNames.count ? channelNames[index] : "" }
}

struct ChannelChoice: Hashable, Identifiable {
    let channels: [Int]              // zero-based
    let label: String
    var id: [Int] { channels }
}

/// Reads and changes audio interface settings through Core Audio, and reports when interfaces come and go.
enum AudioDevices {
    static func inputDevices() -> [AudioInputDevice] {
        let ids: [AudioDeviceID] = array(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDevices) ?? []
        return ids.compactMap(device).sorted { a, b in
            // The Mac's own input last, so a connected interface is the obvious choice.
            if (a.transport == "Built-in") != (b.transport == "Built-in") { return b.transport == "Built-in" }
            return a.name.localizedStandardCompare(b.name) == .orderedAscending
        }
    }

    static func defaultInputUID() -> String? {
        var id = AudioDeviceID(0)
        guard get(AudioObjectID(kAudioObjectSystemObject), kAudioHardwarePropertyDefaultInputDevice, &id) else { return nil }
        return string(id, kAudioDevicePropertyDeviceUID)
    }

    static func device(_ id: AudioDeviceID) -> AudioInputDevice? {
        let channels = inputChannelCount(id)
        guard channels > 0, let uid = string(id, kAudioDevicePropertyDeviceUID) else { return nil }
        // Aggregate devices made by other apps for their own use are hidden, like in Audio MIDI Setup.
        if uid.hasPrefix("CADefaultDeviceAggregate") { return nil }
        let name = string(id, kAudioObjectPropertyName) ?? "Audio Device"
        let names = (0..<channels).map { channelName(id, channel: UInt32($0 + 1)) }
        let rates = sampleRates(id)
        var nominal = Float64(0)
        _ = get(id, kAudioDevicePropertyNominalSampleRate, &nominal)
        let formats = physicalFormats(id)
        var depths: [Double: [Int]] = [:]
        for rate in rates {
            depths[rate] = Array(Set(formats.filter { $0.rates.contains(rate) || $0.rates.isEmpty }.map(\.bits))).sorted()
        }
        var dataSource = UInt32(0)
        let hasSource = get(id, kAudioDevicePropertyDataSource, &dataSource, scope: kAudioObjectPropertyScopeInput)
        return AudioInputDevice(
            id: id, uid: uid, name: name, manufacturer: string(id, kAudioObjectPropertyManufacturer) ?? "",
            transport: transport(id), channels: channels, channelNames: names, sources: sources(id),
            currentSource: hasSource ? dataSource : nil, sampleRates: rates, currentSampleRate: nominal,
            bitDepths: depths, currentBitDepth: currentBitDepth(id), hasGain: gainElements(id) != nil)
    }

    // MARK: Changing settings

    static func setSampleRate(_ rate: Double, of id: AudioDeviceID) -> Bool {
        var value = Float64(rate)
        var current = Float64(0)
        if get(id, kAudioDevicePropertyNominalSampleRate, &current), current == value { return true }
        guard set(id, kAudioDevicePropertyNominalSampleRate, &value) else { return false }
        // The change happens asynchronously; wait briefly until the device reports it.
        for _ in 0..<40 {
            if get(id, kAudioDevicePropertyNominalSampleRate, &current), current == value { return true }
            usleep(25_000)
        }
        return false
    }

    /// Sets the format of the interface's converters, so the recording really has the chosen resolution.
    @discardableResult
    static func setBitDepth(_ bits: Int, rate: Double, of id: AudioDeviceID) -> Bool {
        var ok = false
        for stream in inputStreams(id) {
            // Writing the format again, even an unchanged one, makes many interfaces report a format change, and that
            // stops a running audio engine. The recorder reopened the input, wrote the format again, was stopped again …
            var current = AudioStreamBasicDescription()
            if get(stream, kAudioStreamPropertyPhysicalFormat, &current), isFormat(current, bits: bits, rate: rate) {
                ok = true
                continue
            }
            let formats: [AudioStreamRangedDescription] = array(stream, kAudioStreamPropertyAvailablePhysicalFormats) ?? []
            let match = formats.first { f in
                f.mFormat.mFormatID == kAudioFormatLinearPCM && Int(f.mFormat.mBitsPerChannel) == bits
                    && (f.mFormat.mFormatFlags & kAudioFormatFlagIsFloat != 0) == (bits == 32)
                    && f.mSampleRateRange.mMinimum <= rate && f.mSampleRateRange.mMaximum >= rate
            }
            guard var format = match?.mFormat else { continue }
            format.mSampleRate = rate
            guard set(stream, kAudioStreamPropertyPhysicalFormat, &format) else { continue }
            ok = true
            // The change happens asynchronously; an engine started before it settles is stopped by it right away.
            for _ in 0..<20 {
                if get(stream, kAudioStreamPropertyPhysicalFormat, &current), isFormat(current, bits: bits, rate: rate) { break }
                usleep(25_000)
            }
        }
        return ok
    }

    /// Whether a stream already runs as linear PCM with this bit depth (32 = floating point) and sample rate.
    static func isFormat(_ format: AudioStreamBasicDescription, bits: Int, rate: Double) -> Bool {
        format.mFormatID == kAudioFormatLinearPCM && format.mSampleRate == rate && Int(format.mBitsPerChannel) == bits
            && (format.mFormatFlags & kAudioFormatFlagIsFloat != 0) == (bits == 32)
    }

    static func setSource(_ source: UInt32, of id: AudioDeviceID) {
        var value = source
        _ = set(id, kAudioDevicePropertyDataSource, &value, scope: kAudioObjectPropertyScopeInput)
    }

    /// Input gain from 0 to 1, if the interface lets the Mac change it.
    static func gain(of id: AudioDeviceID) -> Float? {
        guard let elements = gainElements(id), let first = elements.first else { return nil }
        var value = Float32(0)
        return get(id, kAudioDevicePropertyVolumeScalar, &value, scope: kAudioObjectPropertyScopeInput, element: first)
            ? value : nil
    }

    static func setGain(_ gain: Float, of id: AudioDeviceID) {
        for element in gainElements(id) ?? [] {
            var value = Float32(min(1, max(0, gain)))
            _ = set(id, kAudioDevicePropertyVolumeScalar, &value, scope: kAudioObjectPropertyScopeInput, element: element)
        }
    }

    // MARK: Change notifications

    /// Calls `onChange` on the main queue when interfaces are connected or disconnected, or when the default input
    /// changes. Keep the returned token; releasing it stops the notifications.
    static func observeDevices(_ onChange: @escaping @MainActor () -> Void) -> PropertyObserver {
        PropertyObserver(AudioObjectID(kAudioObjectSystemObject), [
            address(kAudioHardwarePropertyDevices, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain),
            address(kAudioHardwarePropertyDefaultInputDevice, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain),
        ], onChange)
    }

    /// Calls `onChange` on the main queue when the sample rate or the inputs of a device change, or when it goes away.
    static func observe(device id: AudioDeviceID, _ onChange: @escaping @MainActor () -> Void) -> PropertyObserver {
        PropertyObserver(id, [
            address(kAudioDevicePropertyNominalSampleRate, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain),
            address(kAudioDevicePropertyStreamConfiguration, kAudioObjectPropertyScopeInput, kAudioObjectPropertyElementMain),
            address(kAudioDevicePropertyDeviceIsAlive, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain),
        ], onChange)
    }

    /// Listens to properties of an audio object until it is released.
    final class PropertyObserver {
        private let object: AudioObjectID
        private let addresses: [AudioObjectPropertyAddress]
        private let block: AudioObjectPropertyListenerBlock

        init(_ object: AudioObjectID, _ addresses: [AudioObjectPropertyAddress], _ onChange: @escaping @MainActor () -> Void) {
            self.object = object
            self.addresses = addresses
            // Delivered on the main queue (see below), so the main actor can be assumed.
            block = { _, _ in MainActor.assumeIsolated { onChange() } }
            for var address in addresses {
                AudioObjectAddPropertyListenerBlock(object, &address, .main, block)
            }
        }

        deinit {
            for var address in addresses {
                AudioObjectRemovePropertyListenerBlock(object, &address, .main, block)
            }
        }
    }

    // MARK: State of a device

    static func nominalSampleRate(_ id: AudioDeviceID) -> Double? {
        var rate = Float64(0)
        return get(id, kAudioDevicePropertyNominalSampleRate, &rate) && rate > 0 ? rate : nil
    }

    /// False once the device is gone, or about to go.
    static func isAlive(_ id: AudioDeviceID) -> Bool {
        var alive = UInt32(0)
        return get(id, kAudioDevicePropertyDeviceIsAlive, &alive) && alive != 0
    }

    /// Frames the device delivers per cycle.
    static func bufferFrameSize(_ id: AudioDeviceID) -> Int {
        var frames = UInt32(0)
        return get(id, kAudioDevicePropertyBufferFrameSize, &frames) ? Int(frames) : 0
    }

    // MARK: Reading properties

    static func inputChannelCount(_ id: AudioDeviceID) -> Int {
        var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyStreamConfiguration,
                                                 mScope: kAudioObjectPropertyScopeInput,
                                                 mElement: kAudioObjectPropertyElementMain)
        var size = UInt32(0)
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr, size > 0 else { return 0 }
        let raw = UnsafeMutableRawPointer.allocate(byteCount: Int(size), alignment: MemoryLayout<AudioBufferList>.alignment)
        defer { raw.deallocate() }
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, raw) == noErr else { return 0 }
        let list = UnsafeMutableAudioBufferListPointer(raw.assumingMemoryBound(to: AudioBufferList.self))
        return list.reduce(0) { $0 + Int($1.mNumberChannels) }
    }

    private static func channelName(_ id: AudioDeviceID, channel: UInt32) -> String {
        var address = AudioObjectPropertyAddress(mSelector: kAudioObjectPropertyElementName,
                                                 mScope: kAudioObjectPropertyScopeInput, mElement: channel)
        guard AudioObjectHasProperty(id, &address) else { return "" }
        var name: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &name) == noErr, let name else { return "" }
        return name.takeRetainedValue() as String
    }

    private static func sampleRates(_ id: AudioDeviceID) -> [Double] {
        let ranges: [AudioValueRange] = array(id, kAudioDevicePropertyAvailableNominalSampleRates,
                                               scope: kAudioObjectPropertyScopeInput) ?? []
        var rates = Set<Double>()
        for range in ranges {
            if range.mMinimum == range.mMaximum {
                rates.insert(range.mMinimum)
            } else {
                AnalogFormat.standardRates.filter { $0 >= range.mMinimum && $0 <= range.mMaximum }.forEach { rates.insert($0) }
            }
        }
        // Rates below CD quality are of no use for digitizing music.
        return rates.filter { $0 >= 44_100 }.sorted()
    }

    private static func inputStreams(_ id: AudioDeviceID) -> [AudioStreamID] {
        array(id, kAudioDevicePropertyStreams, scope: kAudioObjectPropertyScopeInput) ?? []
    }

    private static func physicalFormats(_ id: AudioDeviceID) -> [(bits: Int, rates: ClosedRange<Double>)] {
        guard let stream = inputStreams(id).first else { return [] }
        let formats: [AudioStreamRangedDescription] = array(stream, kAudioStreamPropertyAvailablePhysicalFormats) ?? []
        return formats.compactMap { f in
            guard f.mFormat.mFormatID == kAudioFormatLinearPCM else { return nil }
            let isFloat = f.mFormat.mFormatFlags & kAudioFormatFlagIsFloat != 0
            let bits = isFloat ? 32 : Int(f.mFormat.mBitsPerChannel)
            guard [16, 24, 32].contains(bits), !(bits == 32 && !isFloat) else { return nil }
            let low = f.mSampleRateRange.mMinimum, high = max(low, f.mSampleRateRange.mMaximum)
            return (bits, low...high)
        }
    }

    private static func currentBitDepth(_ id: AudioDeviceID) -> Int? {
        guard let stream = inputStreams(id).first else { return nil }
        var format = AudioStreamBasicDescription()
        guard get(stream, kAudioStreamPropertyPhysicalFormat, &format), format.mFormatID == kAudioFormatLinearPCM else { return nil }
        return format.mFormatFlags & kAudioFormatFlagIsFloat != 0 ? 32 : Int(format.mBitsPerChannel)
    }

    private static func sources(_ id: AudioDeviceID) -> [AudioInputDevice.Source] {
        let ids: [UInt32] = array(id, kAudioDevicePropertyDataSources, scope: kAudioObjectPropertyScopeInput) ?? []
        guard ids.count > 1 else { return [] }
        return ids.map { source in
            var sourceID = source
            var name: Unmanaged<CFString>?
            var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyDataSourceNameForIDCFString,
                                                     mScope: kAudioObjectPropertyScopeInput,
                                                     mElement: kAudioObjectPropertyElementMain)
            let status = withUnsafeMutablePointer(to: &sourceID) { input in
                withUnsafeMutablePointer(to: &name) { output in
                    var translation = AudioValueTranslation(
                        mInputData: input, mInputDataSize: UInt32(MemoryLayout<UInt32>.size),
                        mOutputData: output, mOutputDataSize: UInt32(MemoryLayout<Unmanaged<CFString>?>.size))
                    var size = UInt32(MemoryLayout<AudioValueTranslation>.size)
                    return AudioObjectGetPropertyData(id, &address, 0, nil, &size, &translation)
                }
            }
            let text = status == noErr ? (name?.takeRetainedValue() as String?) : nil
            return AudioInputDevice.Source(id: source, name: text ?? "Input \(source)")
        }
    }

    private static func transport(_ id: AudioDeviceID) -> String {
        var type = UInt32(0)
        guard get(id, kAudioDevicePropertyTransportType, &type) else { return "" }
        switch type {
        case kAudioDeviceTransportTypeBuiltIn: return "Built-in"
        case kAudioDeviceTransportTypeUSB: return "USB"
        case kAudioDeviceTransportTypeThunderbolt: return "Thunderbolt"
        case kAudioDeviceTransportTypeFireWire: return "FireWire"
        case kAudioDeviceTransportTypeBluetooth, kAudioDeviceTransportTypeBluetoothLE: return "Bluetooth"
        case kAudioDeviceTransportTypeHDMI: return "HDMI"
        case kAudioDeviceTransportTypeDisplayPort: return "DisplayPort"
        case kAudioDeviceTransportTypeAggregate: return "Aggregate"
        case kAudioDeviceTransportTypeVirtual: return "Virtual"
        case kAudioDeviceTransportTypePCI: return "PCI"
        case kAudioDeviceTransportTypeAVB: return "AVB"
        default: return ""
        }
    }

    /// Elements whose input volume can be set: the main element, or else the first two channels.
    private static func gainElements(_ id: AudioDeviceID) -> [UInt32]? {
        func settable(_ element: UInt32) -> Bool {
            var address = AudioObjectPropertyAddress(mSelector: kAudioDevicePropertyVolumeScalar,
                                                     mScope: kAudioObjectPropertyScopeInput, mElement: element)
            guard AudioObjectHasProperty(id, &address) else { return false }
            var isSettable: DarwinBoolean = false
            return AudioObjectIsPropertySettable(id, &address, &isSettable) == noErr && isSettable.boolValue
        }
        if settable(kAudioObjectPropertyElementMain) { return [kAudioObjectPropertyElementMain] }
        let channels = (1...UInt32(max(1, min(inputChannelCount(id), 32)))).filter(settable)
        return channels.isEmpty ? nil : channels
    }

    // MARK: Core Audio helpers

    private static func address(_ selector: AudioObjectPropertySelector, _ scope: AudioObjectPropertyScope,
                                _ element: AudioObjectPropertyElement) -> AudioObjectPropertyAddress {
        AudioObjectPropertyAddress(mSelector: selector, mScope: scope, mElement: element)
    }

    private static func get<T: BitwiseCopyable>(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector, _ value: inout T,
                               scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                               element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> Bool {
        var address = address(selector, scope, element)
        guard AudioObjectHasProperty(id, &address) else { return false }
        var size = UInt32(MemoryLayout<T>.size)
        return AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr
    }

    private static func set<T: BitwiseCopyable>(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector, _ value: inout T,
                               scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal,
                               element: AudioObjectPropertyElement = kAudioObjectPropertyElementMain) -> Bool {
        var address = address(selector, scope, element)
        guard AudioObjectHasProperty(id, &address) else { return false }
        return AudioObjectSetPropertyData(id, &address, 0, nil, UInt32(MemoryLayout<T>.size), &value) == noErr
    }

    private static func array<T>(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector,
                                 scope: AudioObjectPropertyScope = kAudioObjectPropertyScopeGlobal) -> [T]? {
        var address = address(selector, scope, kAudioObjectPropertyElementMain)
        guard AudioObjectHasProperty(id, &address) else { return nil }
        var size = UInt32(0)
        guard AudioObjectGetPropertyDataSize(id, &address, 0, nil, &size) == noErr else { return nil }
        let count = Int(size) / MemoryLayout<T>.stride
        guard count > 0 else { return [] }
        let pointer = UnsafeMutablePointer<T>.allocate(capacity: count)
        defer { pointer.deallocate() }
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, pointer) == noErr else { return nil }
        return Array(UnsafeBufferPointer(start: pointer, count: Int(size) / MemoryLayout<T>.stride))
    }

    private static func string(_ id: AudioObjectID, _ selector: AudioObjectPropertySelector) -> String? {
        var address = address(selector, kAudioObjectPropertyScopeGlobal, kAudioObjectPropertyElementMain)
        guard AudioObjectHasProperty(id, &address) else { return nil }
        var value: Unmanaged<CFString>?
        var size = UInt32(MemoryLayout<Unmanaged<CFString>?>.size)
        guard AudioObjectGetPropertyData(id, &address, 0, nil, &size, &value) == noErr, let value else { return nil }
        return value.takeRetainedValue() as String
    }
}
