import AVFoundation
import Foundation

/// Sprachansagen beim Laufen (PLAN.md §6). AVSpeechSynthesizer, Deutsch.
/// Regel (Nutzer-Vorgabe): 10 m vor jeder Abbiegung „In 10 Metern …
/// abbiegen“, danach alle 500 m die Restdistanz bis zum Ziel ansagen.
final class VoiceNavigator: NSObject {
    private let synthesizer = AVSpeechSynthesizer()

    func speak(_ text: String) {
        let utterance = AVSpeechUtterance(string: text)
        utterance.voice = AVSpeechSynthesisVoice(language: "de-DE")
        utterance.rate = 0.52
        synthesizer.stopSpeaking(at: .immediate)
        synthesizer.speak(utterance)
    }

    /// Abbiegehinweis. Mit `inMeters: 10` genau der gewünschte Satz:
    /// „In 10 Metern rechts abbiegen“. Mit 0: „Jetzt … abbiegen“.
    func announceTurn(kind: Maneuver.Kind, inMeters: Double) {
        let direction: String
        switch kind {
        case .left: direction = "links"
        case .right: direction = "rechts"
        case .sharpLeft: direction = "scharf links"
        case .sharpRight: direction = "scharf rechts"
        case .uTurn:
            speak(inMeters >= 10
                  ? "In 10 Metern kehren und zurücklaufen"
                  : "Jetzt kehren und zurücklaufen")
            return
        default:
            return
        }
        if inMeters >= 10 {
            speak("In \(Int(inMeters)) Metern \(direction) abbiegen")
        } else {
            speak("Jetzt \(direction) abbiegen")
        }
    }

    /// Restdistanz-Ansage (alle 500 m ausgelöst): z. B. „Noch 4,5
    /// Kilometer bis zum Ziel“ bzw. unter 1 km „Noch 500 Meter bis zum Ziel“.
    func announceRemaining(remainingMeters: Double) {
        speak(Self.remainingText(remainingMeters: remainingMeters))
    }

    /// Reine Textbildung (testbar, ohne Synthesizer).
    static func remainingText(remainingMeters: Double) -> String {
        if remainingMeters >= 1000 {
            let km = remainingMeters / 1000
            if abs(km - km.rounded()) < 0.05 {
                return "Noch \(Int(km.rounded())) Kilometer bis zum Ziel"
            }
            let kmText = String(format: "%.1f", km).replacingOccurrences(of: ".", with: ",")
            return "Noch \(kmText) Kilometer bis zum Ziel"
        }
        let meters = max(0, Int((remainingMeters / 10).rounded() * 10))
        return "Noch \(meters) Meter bis zum Ziel"
    }
}
