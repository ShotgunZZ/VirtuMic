import AVFoundation
import Testing
@testable import VirtuMic

@Suite(.serialized)
struct ChannelRoutingTests {
    @Test func testStereoPassesBothInputChannelsUnchanged() throws {
        #expect(try render(.stereo) == [[1, -0.5, 0.25], [-0.5, 0.75, -0.25]])
    }

    @Test func testDualMonoCopiesSelectedInputAtUnityGain() throws {
        #expect(try render(.dualMonoLeft) == [[1, -0.5, 0.25], [1, -0.5, 0.25]])
        #expect(try render(.dualMonoRight) == [[-0.5, 0.75, -0.25], [-0.5, 0.75, -0.25]])
    }

    @Test func testMonoMixAveragesInputsIncludingOppositePolarity() throws {
        #expect(try render(.monoMix) == [[0.25, 0.125, 0], [0.25, 0.125, 0]])
    }

    @Test func testMonoInputReachesBothOutputsInEveryMode() throws {
        for routing in ChannelRouting.allCases {
            let channels = try render(routing, inputChannels: 1)
            #expect(channels == [[1, -0.5, 0.25], [1, -0.5, 0.25]], "\(routing)")
        }
    }

    @Test func testRoutingChangesBetweenRenderBlocks() throws {
        let output = try renderBlocks([.stereo, .dualMonoRight, .monoMix, .stereo])
        #expect(output == [
            [[1, -0.5, 0.25], [-0.5, 0.75, -0.25]],
            [[-0.5, 0.75, -0.25], [-0.5, 0.75, -0.25]],
            [[0.25, 0.125, 0], [0.25, 0.125, 0]],
            [[1, -0.5, 0.25], [-0.5, 0.75, -0.25]],
        ])
    }

    @Test func testRoutedSignalReachesGateAndStaysMatchedAcrossOutputs() throws {
        let channels = try render(.dualMonoRight, gateEnabled: true)
        #expect(channels[0] == channels[1])
        #expect(channels[0][0] < 0)
        #expect(channels[0][0] > -0.5)
    }

    private func render(
        _ routing: ChannelRouting,
        inputChannels: AVAudioChannelCount = 2,
        gateEnabled: Bool = false
    ) throws -> [[Float]] {
        try renderBlocks([routing], inputChannels: inputChannels, gateEnabled: gateEnabled)[0]
    }

    private func renderBlocks(
        _ routingModes: [ChannelRouting],
        inputChannels: AVAudioChannelCount = 2,
        gateEnabled: Bool = false
    ) throws -> [[[Float]]] {
        let sampleRate = 48_000.0
        let inputFormat = try #require(AVAudioFormat(
            standardFormatWithSampleRate: sampleRate, channels: inputChannels
        ))
        let stereoFormat = try #require(AVAudioFormat(
            standardFormatWithSampleRate: sampleRate, channels: 2
        ))
        let samples: [[Float]] = [[1, -0.5, 0.25], [-0.5, 0.75, -0.25]]
        let frames = AVAudioFrameCount(samples[0].count)
        let totalFrames = frames * AVAudioFrameCount(routingModes.count)
        let input = try #require(AVAudioPCMBuffer(pcmFormat: inputFormat, frameCapacity: totalFrames))
        input.frameLength = totalFrames
        let inputData = try #require(input.floatChannelData)
        for channel in 0..<Int(inputChannels) {
            for frame in 0..<Int(totalFrames) {
                inputData[channel][frame] = samples[channel][frame % Int(frames)]
            }
        }

        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        let (gate, unit) = try makeInputProcessingNode(
            config: AudioConfig.defaultConfig.noiseGate, sampleRate: Float(sampleRate)
        )
        if !gateEnabled { unit.dsp = nil }
        engine.attach(player)
        engine.attach(gate)
        engine.connect(player, to: gate, format: inputFormat)
        engine.connect(gate, to: engine.mainMixerNode, format: inputFormat)
        try engine.enableManualRenderingMode(.offline, format: stereoFormat, maximumFrameCount: 512)
        let output = try #require(AVAudioPCMBuffer(pcmFormat: stereoFormat, frameCapacity: frames))
        player.scheduleBuffer(input)
        try engine.start()
        defer { engine.stop() }
        player.play()

        return try routingModes.map { routing in
            unit.setChannelRouting(routing)
            try #require(engine.renderOffline(frames, to: output) == .success)
            try #require(output.frameLength == frames)
            let outputData = try #require(output.floatChannelData)
            return (0..<2).map { Array(UnsafeBufferPointer(start: outputData[$0], count: Int(frames))) }
        }
    }
}
