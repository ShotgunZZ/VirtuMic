import Foundation
import Testing
@testable import VirtuMic

struct ChannelRoutingConfigTests {
    @Test func defaultAndLegacyConfigUseStereo() throws {
        var config = AudioConfig.defaultConfig
        #expect(config.channelRouting == .stereo)
        config.inputDevice = "Test Interface"
        config.compressor.masterGain = 3.0

        var legacy = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(config)) as? [String: Any]
        )
        legacy.removeValue(forKey: "channelRouting")
        let decoded = try JSONDecoder().decode(
            AudioConfig.self, from: JSONSerialization.data(withJSONObject: legacy)
        )
        #expect(decoded.channelRouting == .stereo)
        #expect(decoded.inputDevice == "Test Interface")
        #expect(decoded.compressor.masterGain == 3.0)
    }

    @Test(arguments: ChannelRouting.allCases)
    func selectedModeSurvivesSavingAndReloading(_ mode: ChannelRouting) throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let configPath = directory.appendingPathComponent("config.json").path
        defer { try? FileManager.default.removeItem(at: directory) }

        var config = AudioConfig.defaultConfig
        config.channelRouting = mode
        try config.save(to: configPath)
        #expect(try AudioConfig.load(from: configPath).channelRouting == mode)
    }

    @Test func unknownModeFallsBackToStereo() throws {
        var json = try #require(
            JSONSerialization.jsonObject(with: JSONEncoder().encode(AudioConfig.defaultConfig)) as? [String: Any]
        )
        json["channelRouting"] = 99
        let decoded = try JSONDecoder().decode(
            AudioConfig.self, from: JSONSerialization.data(withJSONObject: json)
        )
        #expect(decoded.channelRouting == .stereo)
    }
}
