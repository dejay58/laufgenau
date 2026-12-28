import AVFoundation
import Foundation

/// Sprachansagen beim Laufen (PLAN.md §6). AVSpeechSynthesizer, Deutsch.
/// M3 verdrahtet ihn mit CoreLocation-Fortschritt + Manöverliste.
final class VoiceNavigator: NSObject {
    private let synthesizer = AVSpeechSynthesizer()

    func speak(_ text: String) {
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: "de-DE")
        utterance.rate = 0.52
        synthesizer.stopSpeaking(at: .immediate)
        synthesizer.speak(utterance)
    }

    /// Standard-Ansagen (Texte hier zentral pflegen).
    func announceTurn(kind: Maneuver.Kind, inMeters: Double) {
        let direction: String
        switch kind {
        case .left, .sharpLeft: direction = "links"
        case .right, .sharpRight: direction = "rechts"
        case .uTurn: direction = "kehrt"
        default: direction = ""
        }
        guard !direction.isEmpty else { return }
        if inMeters >= 10 {
            speak("In \(Int(inMeters)) Metern \(direction) abbiegen")
        } else {
            speak("Jetzt \(direction) abbiegen")
        }
    }
}
