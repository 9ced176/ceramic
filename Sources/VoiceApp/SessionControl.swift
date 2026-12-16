import Foundation

/// Standalone controls only. In particular, "I said stop listening" and
/// "he asked me to quit Safari" remain prose. Held dictation never calls this.
enum SessionControl {
    case startWriting, commands, finishWriting, stop, discardDraft, scratch
    case copyRecovered, discardRecovered

    static func parse(_ text: String, writing: Bool, recovering: Bool) -> Self? {
        guard text.count <= 108, text == text.displaySafe, !text.contains("\n") else { return nil }
        // Do not interpret requests, greetings or quoted phrases inside a
        // draft as control words. Only a leading/trailing "please" is optional.
        let words = (writing ? text.utterance
            .replacing(#"^please,? "#, with: "")
            .replacing(#",? please$"#, with: "") : Language.conversational(text)).folded
        switch words {
        case "start dictation", "start dictating", "dictation mode", "switch to dictation",
             "switch to dictation mode", "switch back to dictation", "switch back to dictation mode":
            return .startWriting
        case "command mode", "start command mode", "switch to command mode", "switch to commands",
             "switch back to commands", "switch back to command mode", "back to command mode":
            return .commands
        case "finish dictation", "finish dictating", "stop dictating", "stop dictation", "end dictation":
            return .finishWriting
        case "cancel dictation", "discard dictation": return .discardDraft
        default: break
        }
        if writing {
            switch words {
            // The recognizer can spell the isolated command "Finnish dictation".
            // Only consume this homophone while already writing, as a whole turn.
            case "finnish dictation", "finish the dictation": return .finishWriting
            case "cancel": return .discardDraft
            case "stop", "stop listening", "end session", "end conversation",
                 "end the session", "end this session", "end this conversation", "end the conversation",
                 "stop listening to me", "stop listening now", "stop the conversation", "stop the session":
                return .stop
            case "scratch that", "delete the last sentence", "actually, change that last sentence",
                 "change that last sentence": return .scratch
            default: return nil
            }
        }
        if recovering {
            switch words {
            case "copy text", "copy the text", "copy that text", "copy it": return .copyRecovered
            case "discard text", "discard that text", "discard the text": return .discardRecovered
            default: break
            }
        }
        return nil
    }
}
