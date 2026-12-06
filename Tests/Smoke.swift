import AVFoundation
import Carbon
import Foundation

@main
struct Smoke {
    static func main() throws {
        let shortcut = try Shortcut("cmd+shift+k")
        precondition(shortcut.keyCode == UInt32(kVK_ANSI_K))
        precondition(shortcut.carbonModifiers == UInt32(cmdKey | shiftKey))
        precondition((try? Shortcut("super+k")) == nil)

        var transcript = Transcript()
        try transcript.update(["utterance_id": "one", "revision": 1, "text": "Раз"], isFinal: false)
        try transcript.update(["utterance_id": "two", "revision": 1, "text": "Три."], isFinal: false)
        try transcript.update(["utterance_id": "one", "revision": 2, "text": "Раз, два."], isFinal: true)
        try transcript.update(["utterance_id": "one", "revision": 1, "text": "Раз"], isFinal: false)
        precondition(transcript.text == "Раз, два. Три.")

        let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1)!
        let input = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 4_800)!
        input.frameLength = 4_800
        for index in 0..<4_800 {
            input.floatChannelData![0][index] = 0.1 * sin(Float(index) * 0.05)
        }

        let encoder = PCMEncoder()
        guard let first = encoder.encode(input), let second = encoder.encode(input) else {
            throw DictationError("PCM conversion failed.")
        }
        precondition((4_000...4_900).contains(first.count))
        precondition((4_700...4_900).contains(second.count))
        precondition(first.contains { $0 != 0 })

        let encoder16k = PCMEncoder(sampleRate: 16_000)
        guard let pcm16 = encoder16k.encode(input) else {
            throw DictationError("16 kHz PCM conversion failed.")
        }
        precondition((2_600...3_400).contains(pcm16.count))

        let decodedEngine = try JSONDecoder().decode(Settings.Engine.self, from: Data("\"antigravity\"".utf8))
        precondition(decodedEngine == .antigravity)

        let now = ISO8601DateFormatter().date(from: "2026-12-06T10:00:00Z")!
        let consumerJSON = Data(#"{"token":{"access_token":"tok-1","expiry":"2026-12-06T11:00:00.1234567+00:00"},"auth_method":"consumer","project_id":"ignored"}"#.utf8)
        let consumer = AntigravityAccount.parse(data: consumerJSON)
        precondition(consumer?.accessToken == "tok-1")
        precondition(consumer?.isExpired(at: now) == false)
        precondition(consumer?.quotaProject == nil)

        let enterpriseJSON = Data(#"{"access_token":"tok-2","expiry":"2026-12-06T09:00:00Z","auth_method":"enterprise","project_id":"my-proj","region":"us-central1"}"#.utf8)
        let enterprise = AntigravityAccount.parse(data: enterpriseJSON)
        precondition(enterprise?.accessToken == "tok-2")
        precondition(enterprise?.isExpired(at: now) == true)
        precondition(enterprise?.quotaProject == "my-proj")
        precondition(enterprise?.region == "us-central1")

        let b64Payload = Data(("go-keyring-base64:" + Data(#"{"token":{"access_token":"tok-b64"}}"#.utf8).base64EncodedString()).utf8)
        precondition(AntigravityAccount.parse(data: b64Payload)?.accessToken == "tok-b64")
        precondition(AntigravityAccount.parse(data: Data(#"{"token":{"access_token":""}}"#.utf8)) == nil)

        var setupBuf = AntigravityWire.encodeSetup(model: "models/proactive-observer-v10")
        let setupFrames = try AntigravityWire.parseFrames(from: &setupBuf)
        precondition(setupFrames.count == 1 && setupBuf.isEmpty)
        precondition(AntigravityWire.encodeAudioChunk(Data(count: 320)).count > 325)

        let setupCompleteEv = try AntigravityWire.decodeServerMessage(Data([0x0A, 0x00]))
        precondition(setupCompleteEv.setupComplete && setupCompleteEv.committedText == nil)

        let committedBytes = Data("Привет, мир!".utf8)
        var innerTx = Data([0x0A, UInt8(committedBytes.count)])
        innerTx.append(committedBytes)
        var serverContent = Data([0x32, UInt8(innerTx.count)])
        serverContent.append(innerTx)
        serverContent.append(contentsOf: [0x18, 0x01])
        var serverMsg = Data([0x12, UInt8(serverContent.count)])
        serverMsg.append(serverContent)
        let decodedEv = try AntigravityWire.decodeServerMessage(serverMsg)
        precondition(!decodedEv.setupComplete && decodedEv.committedText == "Привет, мир!" && decodedEv.turnComplete)

        var agTx = AntigravityTranscript()
        agTx.applyUndecided("Привет")
        precondition(agTx.text == "Привет")
        agTx.applyCommitted("Привет, мир.")
        precondition(agTx.text == "Привет, мир.")
        agTx.applyUndecided("Привет, мир. Как дела?")
        precondition(agTx.text == "Привет, мир. Как дела?")
        agTx.applyCommitted("Как дела?")
        precondition(agTx.text == "Привет, мир. Как дела?")

        print("Shortcut, Codex & Antigravity transcripts, wire framing and 16/24 kHz PCM: OK")
    }
}
