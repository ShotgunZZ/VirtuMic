import AVFoundation
import AudioToolbox
import Atomics

enum ChannelRouting: UInt8, CaseIterable, Codable, AtomicValue {
    case stereo = 0
    case dualMonoLeft = 1
    case dualMonoRight = 2
    case monoMix = 3

    var title: String {
        switch self {
        case .stereo: return "Stereo"
        case .dualMonoLeft: return "Dual Mono L"
        case .dualMonoRight: return "Dual Mono R"
        case .monoMix: return "Mono Mix"
        }
    }
}

// MARK: - DSP Logic (testable, no AU dependency)

final class NoiseGateDSP {
    private var thresholdLinear: Float
    private var attackCoeff: Float
    private var releaseCoeff: Float
    private var holdSamples: Int
    private var sampleRate: Float

    private var envelope: Float = 0.0
    private var holdCounter: Int = 0

    init(thresholdDB: Float, attackTime: Float, releaseTime: Float, holdTime: Float, sampleRate: Float) {
        self.sampleRate = sampleRate
        self.thresholdLinear = powf(10.0, thresholdDB / 20.0)
        self.attackCoeff = expf(-1.0 / (attackTime * sampleRate))
        self.releaseCoeff = expf(-1.0 / (releaseTime * sampleRate))
        self.holdSamples = Int(holdTime * sampleRate)
    }

    func setThreshold(dB: Float) {
        thresholdLinear = powf(10.0, dB / 20.0)
    }

    func setAttack(time: Float) {
        attackCoeff = expf(-1.0 / (time * sampleRate))
    }

    func setRelease(time: Float) {
        releaseCoeff = expf(-1.0 / (time * sampleRate))
    }

    func setHold(time: Float) {
        holdSamples = Int(time * sampleRate)
    }

    func process(_ samples: inout [Float], frameCount: Int) {
        for i in 0..<frameCount {
            let inputLevel = fabsf(samples[i])

            if inputLevel >= thresholdLinear {
                holdCounter = holdSamples
            }

            let gateOpen = holdCounter > 0
            if gateOpen {
                holdCounter -= 1
            }

            let target: Float = gateOpen ? 1.0 : 0.0
            if target > envelope {
                envelope = attackCoeff * envelope + (1.0 - attackCoeff) * target
            } else {
                envelope = releaseCoeff * envelope + (1.0 - releaseCoeff) * target
            }

            samples[i] *= envelope
        }
    }

    func processBuffer(_ buffer: UnsafeMutablePointer<Float>, frameCount: Int) {
        for i in 0..<frameCount {
            let inputLevel = fabsf(buffer[i])

            if inputLevel >= thresholdLinear {
                holdCounter = holdSamples
            }

            let gateOpen = holdCounter > 0
            if gateOpen {
                holdCounter -= 1
            }

            let target: Float = gateOpen ? 1.0 : 0.0
            if target > envelope {
                envelope = attackCoeff * envelope + (1.0 - attackCoeff) * target
            } else {
                envelope = releaseCoeff * envelope + (1.0 - releaseCoeff) * target
            }

            buffer[i] *= envelope
        }
    }
}

// MARK: - Input routing and noise gate audio unit

final class InputProcessingAudioUnit: AUAudioUnit {
    private var _inputBusArray: AUAudioUnitBusArray!
    private var _outputBusArray: AUAudioUnitBusArray!
    private var inputBus: AUAudioUnitBus!
    private var outputBus: AUAudioUnitBus!
    private let channelRouting = ManagedAtomic<ChannelRouting>(.stereo)
    var dsp: NoiseGateDSP?

    func setChannelRouting(_ routing: ChannelRouting) {
        channelRouting.store(routing, ordering: .relaxed)
    }

    public override init(
        componentDescription: AudioComponentDescription,
        options: AudioComponentInstantiationOptions = []
    ) throws {
        try super.init(componentDescription: componentDescription, options: options)
        let defaultFormat = AVAudioFormat(standardFormatWithSampleRate: 48000, channels: 2)!
        inputBus = try AUAudioUnitBus(format: defaultFormat)
        outputBus = try AUAudioUnitBus(format: defaultFormat)
        _inputBusArray = AUAudioUnitBusArray(audioUnit: self, busType: .input, busses: [inputBus])
        _outputBusArray = AUAudioUnitBusArray(audioUnit: self, busType: .output, busses: [outputBus])
    }

    public override var inputBusses: AUAudioUnitBusArray { _inputBusArray }
    public override var outputBusses: AUAudioUnitBusArray { _outputBusArray }

    public override var internalRenderBlock: AUInternalRenderBlock {
        let dsp = self.dsp
        let channelRouting = self.channelRouting
        return { actionFlags, timestamp, frameCount, outputBusNumber, outputData, renderEvent, pullInputBlock in
            guard let pull = pullInputBlock else { return kAudioUnitErr_NoConnection }

            let status = pull(actionFlags, timestamp, frameCount, 0, outputData)
            guard status == noErr else { return status }

            let buffers = UnsafeMutableAudioBufferListPointer(outputData)
            let frames = Int(frameCount)
            let routing = channelRouting.load(ordering: .relaxed)

            // AVAudioEngine supplies one Float32 buffer per channel. For a
            // mono device the hardware mixer already sends it to both outputs.
            if routing == .stereo || buffers.count < 2 {
                if let dsp = dsp {
                    for buffer in buffers {
                        guard let samples = buffer.mData?.assumingMemoryBound(to: Float.self) else { continue }
                        dsp.processBuffer(samples, frameCount: frames)
                    }
                }
                return noErr
            }

            guard let left = buffers[0].mData?.assumingMemoryBound(to: Float.self),
                  let right = buffers[1].mData?.assumingMemoryBound(to: Float.self) else { return noErr }

            switch routing {
            case .stereo, .dualMonoLeft:
                break
            case .dualMonoRight:
                left.update(from: right, count: frames)
            case .monoMix:
                for frame in 0..<frames {
                    left[frame] = 0.5 * left[frame] + 0.5 * right[frame]
                }
            }

            // Advance the gate envelope once per frame for the routed mono
            // signal, then give EQ and compression identical L/R buffers.
            dsp?.processBuffer(left, frameCount: frames)
            right.update(from: left, count: frames)
            return noErr
        }
    }
}

// MARK: - AVAudioEngine node wrapper

private let inputProcessingDescription = AudioComponentDescription(
    componentType: kAudioUnitType_Effect,
    componentSubType: FourCharCode(truncating: "nGte"),
    componentManufacturer: FourCharCode(truncating: "VrMc"),
    componentFlags: 0,
    componentFlagsMask: 0
)

private let registerInputProcessing: Void = {
    AUAudioUnit.registerSubclass(
        InputProcessingAudioUnit.self,
        as: inputProcessingDescription,
        name: "VirtuMic Input Processing",
        version: 1
    )
}()

func makeInputProcessingNode(config: NoiseGateConfig, sampleRate: Float) throws -> (AVAudioUnitEffect, InputProcessingAudioUnit) {
    _ = registerInputProcessing

    let node = AVAudioUnitEffect(audioComponentDescription: inputProcessingDescription)
    guard let unit = node.auAudioUnit as? InputProcessingAudioUnit else {
        throw AudioEngineError.noAudioUnit
    }
    unit.dsp = NoiseGateDSP(
        thresholdDB: config.enabled ? config.thresholdDB : -96,
        attackTime: config.attackTime,
        releaseTime: config.releaseTime,
        holdTime: config.holdTime,
        sampleRate: sampleRate
    )
    return (node, unit)
}

// MARK: - FourCharCode helper

private extension FourCharCode {
    init(truncating string: String) {
        var result: FourCharCode = 0
        for (i, char) in string.utf8.prefix(4).enumerated() {
            result |= FourCharCode(char) << (8 * (3 - i))
        }
        self = result
    }
}
