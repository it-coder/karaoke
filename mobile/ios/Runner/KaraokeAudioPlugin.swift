import Foundation
import AVFoundation
import Flutter

/// 一期 iOS 音频插件骨架：伴奏播放 + 麦克风采集。
/// 注意：低延迟耳返需按 ADR-005 使用 AVAudioEngine / RemoteIO，尚未实现。
class KaraokeAudioPlugin: NSObject, FlutterPlugin {
    private var player: AVAudioPlayer?
    private var engine: AVAudioEngine?
    private var samples: [[String: Any]] = []
    private var startedAt: Date = Date()

    static func register(with registrar: FlutterPluginRegistrar) {
        let channel = FlutterMethodChannel(name: "com.karaoke.app/audio", binaryMessenger: registrar.messenger())
        let instance = KaraokeAudioPlugin()
        registrar.addMethodCallDelegate(instance, channel: channel)
    }

    func handle(_ call: FlutterMethodCall, result: @escaping FlutterResult) {
        switch call.method {
        case "playAccompaniment":
            guard let path = call.arguments as? [String: Any], let filePath = path["path"] as? String else {
                result(FlutterError(code: "NO_PATH", message: "missing path", details: nil))
                return
            }
            do {
                player = try AVAudioPlayer(contentsOf: URL(fileURLWithPath: filePath))
                player?.prepareToPlay()
                player?.play()
                result(nil)
            } catch {
                result(FlutterError(code: "PLAY_FAILED", message: error.localizedDescription, details: nil))
            }
        case "pause":
            player?.pause(); result(nil)
        case "resume":
            player?.play(); result(nil)
        case "seek":
            if let args = call.arguments as? [String: Any], let ms = args["positionMs"] as? Double {
                player?.currentTime = ms / 1000.0
            }
            result(nil)
        case "setSpeed":
            // TODO(ADR-005): 变速不变调尚未实现。
            result(nil)
        case "getPosition":
            result(Int((player?.currentTime ?? 0) * 1000))
        case "isPlaying":
            result(player?.isPlaying ?? false)
        case "startMicrophone":
            startMicrophone(result: result)
        case "stopMicrophone":
            engine?.stop()
            engine?.inputNode.removeTap(onBus: 0)
            engine = nil
            result(nil)
        case "readPitchSamples":
            // TODO(ADR-005/006): 端侧音高提取（YIN）尚未实现。
            result(samples)
        default:
            result(FlutterMethodNotImplemented)
        }
    }

    private func startMicrophone(result: FlutterResult) {
        let audioEngine = AVAudioEngine()
        let input = audioEngine.inputNode
        let format = input.outputFormat(forBus: 0)
        input.installTap(onBus: 0, bufferSize: 1024, format: format) { buffer, _ in
            let now = Int(Date().timeIntervalSince(self.startedAt) * 1000)
            self.samples.append(["time_ms": now, "midi": 60])
            if self.samples.count > 20000 { self.samples.removeFirst() }
        }
        do {
            try audioEngine.start()
            engine = audioEngine
            startedAt = Date()
            result(nil)
        } catch {
            result(FlutterError(code: "MIC_FAILED", message: error.localizedDescription, details: nil))
        }
    }
}
