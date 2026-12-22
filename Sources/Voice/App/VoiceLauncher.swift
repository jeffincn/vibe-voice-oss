import AVFoundation
import os
import SwiftUI

/// Run device checks inside the signed app, with its real TCC identity and
/// Metal resources. Neither check starts the hotkey handler or API clients.
@main
enum VoiceLauncher {
    @MainActor
    static func main() async {
        let args = CommandLine.arguments
        do {
            switch args.dropFirst().first {
            case "--voice-smoke" where args.count == 4:
                let modelDir = args[3]
                let isSenseVoice = FileManager.default.fileExists(
                    atPath: URL(fileURLWithPath: modelDir).appendingPathComponent(SenseVoiceModelManifest.modelFilename).path
                )
                let engine: IntegratedASREngine = isSenseVoice ? .senseVoiceOnnx : .qwen3MLX
                let config = TranscriptionConfiguration(
                    backend: .integrated, integratedEngine: engine,
                    integratedModelPath: modelDir, qwenModelRepo: "", whisperKitModel: "",
                    endpoint: "", model: "", language: "zh", prompt: "", apiKey: ""
                )
                let wav = try Data(contentsOf: URL(fileURLWithPath: args[2]))
                // Warm up model load first so elapsed time reflects inference latency.
                try await NativeASRClient.shared.checkRuntime(configuration: config)
                let started = CFAbsoluteTimeGetCurrent()
                let text = try await TranscriptionClient().transcribe(wav: wav, configuration: config)
                let elapsedMs = Int(((CFAbsoluteTimeGetCurrent() - started) * 1000).rounded())
                print(text)
                FileHandle.standardError.write(Data("engine=\(engine.rawValue) inference_ms=\(elapsedMs)\n".utf8))
            case "--prepare-sensevoice" where args.count == 2:
                let config = TranscriptionConfiguration(
                    backend: .integrated, integratedEngine: .senseVoiceOnnx,
                    integratedModelPath: "", qwenModelRepo: "", whisperKitModel: "",
                    endpoint: "", model: "", language: "auto", prompt: "", apiKey: ""
                )
                let result = try await NativeASRClient.shared.prepareRuntime(
                    configuration: config,
                    onProgress: { message in
                        FileHandle.standardError.write(Data("\(message)\n".utf8))
                    }
                )
                print(result.message)
                if let path = result.modelPath {
                    print(path)
                }
            case "--mic-smoke" where args.count == 2:
                // Count frames only. Never save, transcribe or paste microphone audio.
                print("Insertion permission: \(PasteService.access().canInsert)")
                guard AVCaptureDevice.authorizationStatus(for: .audio) == .authorized else {
                    throw AudioRecorderError.microphoneDenied
                }
                let recorder = AudioRecorder()
                let frames = OSAllocatedUnfairLock(initialState: 0)
                recorder.onPCMFrame = { _ in frames.withLock { $0 += 1 } }
                try await recorder.start()
                defer { recorder.cancel() }
                try await Task.sleep(for: .seconds(1))
                let count = frames.withLock { $0 }
                guard count > 0 else { throw AudioRecorderError.noSamples }
                print("Microphone: \(count) PCM frames at 16 kHz")
            default:
                VibeVoiceOSSApp.main()
            }
        } catch {
            FileHandle.standardError.write(Data("error: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }
}
