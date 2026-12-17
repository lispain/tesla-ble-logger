import Foundation
import AVFoundation
#if canImport(UIKit)
import UIKit
#endif

// MARK: - 단속 알림음 (TesDrive 스타일, 자체 생성)
//
// 저작권 있는 음원을 복제하지 않고 사인파 비프를 직접 합성한다.
// - 카메라 접근: 부드러운 2연 비프(880Hz) + 한국어 음성 안내 1회
//   (800m 진입 시, 300m 이내에서 한 번 더 짧게)
// - 제한속도 초과: 빠른 3연 비프(1320Hz)를 4초 간격 반복 + 진동,
//   음성 "속도를 줄이세요"는 20초 간격으로만
// 음성 안내는 AVSpeechSynthesizer(ko-KR)로 가능해 함께 구현했다.
// 오디오 세션은 .playback + .mixWithOthers라 무음 스위치와 무관하게 들리고,
// 재생 중인 음악은 작아지지 않고 그대로 유지된다(ducking 없음).
// PiP와 같은 카테고리를 써서 서로 세션을 뺏지 않는다.

@MainActor
final class AlertSound {
    static let shared = AlertSound()

    private let engine = AVAudioEngine()
    private let player = AVAudioPlayerNode()
    private let synthesizer = AVSpeechSynthesizer()
    private var engineReady = false

    private var announcedKey: String?
    private var announcedClose = false
    private var lastOverBeep: Date = .distantPast
    private var lastOverVoice: Date = .distantPast

    private init() {
        engine.attach(player)
        engine.connect(player, to: engine.mainMixerNode, format: nil)
    }

    // MARK: 공개 API

    /// 단속 카메라가 안내 범위에 들어올 때/가까워질 때 호출한다. 중복 안내는 내부에서 막는다.
    func cameraApproach(name: String, limitKmh: Int?, distanceM: Double) {
        let key = "\(name)|\(limitKmh ?? 0)"
        if announcedKey != key {
            announcedKey = key
            announcedClose = distanceM <= 300
            beep(frequency: 880, count: 2, duration: 0.12, gap: 0.09)
            let limitText = limitKmh.map { " 제한속도 \($0)킬로미터입니다." } ?? ""
            speak("전방에 \(name)가 있습니다.\(limitText)")
        } else if !announcedClose, distanceM <= 300 {
            announcedClose = true
            beep(frequency: 880, count: 2, duration: 0.12, gap: 0.09)
        }
    }

    /// 제한속도 초과 상태일 때 반복 호출해도 내부 간격으로 조절된다.
    func overSpeed(limitKmh: Int?) {
        let now = Date()
        if now.timeIntervalSince(lastOverBeep) > 4 {
            lastOverBeep = now
            beep(frequency: 1320, count: 3, duration: 0.09, gap: 0.06)
            #if canImport(UIKit)
            UINotificationFeedbackGenerator().notificationOccurred(.warning)
            #endif
        }
        if now.timeIntervalSince(lastOverVoice) > 20 {
            lastOverVoice = now
            speak("제한속도를 초과했습니다. 속도를 줄이세요.")
        }
    }

    /// 안내가 끝나면 다음 카메라를 새로 안내할 수 있게 초기화한다.
    func cameraCleared() {
        announcedKey = nil
        announcedClose = false
    }

    // MARK: 비프 합성

    private func beep(frequency: Double, count: Int, duration: Double, gap: Double) {
        // 설정에서 단속 경고음을 끄면(또는 단속 경고 자체를 끄면) 비프를 울리지 않는다.
        guard DriveSettings.alertSound, DriveSettings.cameraAlerts else { return }
        guard prepareEngine(), let buffer = makeBuffer(frequency: frequency, count: count,
                                                       duration: duration, gap: gap) else { return }
        player.scheduleBuffer(buffer, at: nil, options: [])
        if !player.isPlaying { player.play() }
    }

    private func prepareEngine() -> Bool {
        if engineReady, engine.isRunning { return true }
        do {
            let session = AVAudioSession.sharedInstance()
            try session.setCategory(.playback, mode: .default, options: [.mixWithOthers])
            try session.setActive(true)
            if !engine.isRunning { try engine.start() }
            engineReady = true
            return true
        } catch {
            return false
        }
    }

    private func makeBuffer(frequency: Double, count: Int, duration: Double, gap: Double) -> AVAudioPCMBuffer? {
        let sampleRate = 44_100.0
        let toneFrames = Int(sampleRate * duration)
        let gapFrames = Int(sampleRate * gap)
        let totalFrames = count * toneFrames + max(0, count - 1) * gapFrames
        guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(totalFrames)),
              let channel = buffer.floatChannelData?[0] else { return nil }
        buffer.frameLength = AVAudioFrameCount(totalFrames)
        for index in 0..<totalFrames { channel[index] = 0 }
        for beepIndex in 0..<count {
            let start = beepIndex * (toneFrames + gapFrames)
            for frame in 0..<toneFrames {
                let t = Double(frame) / sampleRate
                // 클릭 노이즈 방지용 페이드 인/아웃
                let envelope = min(1.0, min(Double(frame), Double(toneFrames - frame)) / (sampleRate * 0.01))
                channel[start + frame] = Float(sin(2 * .pi * frequency * t) * 0.5 * envelope)
            }
        }
        return buffer
    }

    // MARK: 음성 안내

    private func speak(_ text: String) {
        // 설정에서 음성 안내 멘트를 끄면 말하지 않는다.
        guard DriveSettings.voiceGuide, DriveSettings.cameraAlerts else { return }
        _ = prepareEngine()
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: "ko-KR")
        utterance.rate = 0.52
        utterance.volume = 1.0
        synthesizer.speak(utterance)
    }
}
