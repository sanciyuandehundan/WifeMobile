import AudioRing
import AudioToolbox
import AVFoundation

/// A stereo effect after the main mixer, with no look-ahead or added buffering.
final class RelayLimiter: AUAudioUnit {
    private static let component = AudioComponentDescription(componentType: kAudioUnitType_Effect,
        componentSubType: 0x776c696d, componentManufacturer: 0x77696665, componentFlags: 0, componentFlagsMask: 0)
    private static let registered: Void = AUAudioUnit.registerSubclass(RelayLimiter.self, as: component,
                                                                      name: "Wife: Relay Limiter", version: 1)
    private var input: AUAudioUnitBusArray!
    private var output: AUAudioUnitBusArray!

    override init(componentDescription: AudioComponentDescription, options: AudioComponentInstantiationOptions) throws {
        try super.init(componentDescription: componentDescription, options: options)
        let format = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
        input = AUAudioUnitBusArray(audioUnit: self, busType: .input, busses: [try AUAudioUnitBus(format: format)])
        output = AUAudioUnitBusArray(audioUnit: self, busType: .output, busses: [try AUAudioUnitBus(format: format)])
    }

    static func make(_ done: @escaping (AVAudioUnit?) -> Void) {
        _ = registered
        AVAudioUnit.instantiate(with: component, options: [.loadInProcess]) { unit, _ in
            DispatchQueue.main.async { done(unit) }
        }
    }

    override var inputBusses: AUAudioUnitBusArray { input }
    override var outputBusses: AUAudioUnitBusArray { output }
    override var canProcessInPlace: Bool { true }

    override var internalRenderBlock: AUInternalRenderBlock {
        var gain: Float = 1
        return { flags, time, frames, _, data, _, pull in
            guard let pull else { return kAudioUnitErr_NoConnection }
            let status = pull(flags, time, frames, 0, data)
            if status != noErr { return status }
            let buffers = UnsafeMutableAudioBufferListPointer(data)
            if buffers.count == 2, let left = buffers[0].mData, let right = buffers[1].mData {
                relay_limit(left.assumingMemoryBound(to: Float.self), right.assumingMemoryBound(to: Float.self),
                            frames, &gain, 0.00025)
            }
            return noErr
        }
    }
}
