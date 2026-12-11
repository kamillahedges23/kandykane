import Foundation
import AVFoundation

// Runs inside the broadcast extension, which keeps running whichever app is
// on screen: sends frames to Claude, speaks answers, and records the session
// for the app to display.
final class BroadcastScanner: NSObject, AVSpeechSynthesizerDelegate {

    private let queue = DispatchQueue(label: "kandykane.scanner")
    private let client = ClaudeClient()
    private let backup = QwenClient()
    private let secondBackup = MistralClient()
    private let synth = AVSpeechSynthesizer()

    // Everything below is only touched on `queue`.
    private var snapshot = SessionSnapshot()
    private var pending: Data?
    private var lastAnalysis = Date.distantPast
    // The last question each AI answered. Kept per AI, so after a switch to
    // Qwen it still answers a question Claude already answered.
    private var lastQuestion: [AIModel: String] = [:]
    // The last answer each AI gave, repeated while its question stays on screen.
    private var lastAnswer: [AIModel: String] = [:]
    private var busy = false
    private var speaking = false
    private var retryScheduled = false
    private var stopped = false
    // When "none of the AIs could answer" was last said. It's said again at
    // most every 20 seconds while they keep failing, not on every retry.
    private var lastFailureAnnouncement = Date.distantPast

    // Only touched on the main thread, where speech is started.
    private var lastUtterance: AVSpeechUtterance?

    override init() {
        super.init()
        synth.delegate = self
        SessionState.write(snapshot)
        configureAudio()
    }

    // Called with every frame the extension captures. Only the newest one is
    // kept, so a question that appears while an answer is being spoken is
    // still picked up afterwards.
    func offer(_ jpeg: Data) {
        queue.async {
            self.pending = jpeg
            self.tryAnalyze()
        }
    }

    func stop() {
        queue.async {
            self.stopped = true
            self.pending = nil
        }
        DispatchQueue.main.async {
            self.synth.stopSpeaking(at: .immediate)
        }
    }

    private func configureAudio() {
        do {
            try AVAudioSession.sharedInstance().setCategory(
                .playback,
                mode: .spokenAudio,
                options: [.duckOthers]
            )
            try AVAudioSession.sharedInstance().setActive(true)
        } catch {
            queue.async {
                self.update { $0.error = "Couldn't start audio: \(error.localizedDescription)" }
            }
        }
    }

    private func tryAnalyze() {
        guard !stopped, !busy, !speaking, pending != nil else { return }

        // Don't pay to scan KandyKane's own screen.
        if FrameBridge.isAppVisible {
            pending = nil
            return
        }

        let wait = KandyKaneConfig.analysisInterval - Date().timeIntervalSince(lastAnalysis)
        if wait > 0 {
            if !retryScheduled {
                retryScheduled = true
                queue.asyncAfter(deadline: .now() + wait) {
                    self.retryScheduled = false
                    self.tryAnalyze()
                }
            }
            return
        }

        guard let frame = pending else { return }
        pending = nil
        busy = true
        lastAnalysis = Date()
        update {
            $0.status = "Scanning"
            $0.error = nil
        }

        let previous = lastQuestion
        let answered = Set(lastAnswer.keys)
        let start = AIModel.current
        Task {
            let result: Result<(ClaudeResponse, AIModel), Error>
            do {
                result = .success(try await answer(frame: frame, start: start, previousQuestions: previous, answered: answered))
            } catch {
                result = .failure(error)
            }
            queue.async { self.finish(result, from: start) }
        }
    }

    // Asks the AI picked in the app, then the others in turn if it fails or
    // declines: Claude, then Qwen, then Mistral; from Mistral back to Qwen,
    // then Claude. Whichever AI answers stays picked for the next screenshots.
    // Any error or decline hands off to the next AI.
    // Returns the response and which AI gave it.
    private func answer(frame: Data, start: AIModel, previousQuestions: [AIModel: String], answered: Set<AIModel>) async throws -> (ClaudeResponse, AIModel) {
        let order: [AIModel]
        switch start {
        case .claude: order = [.claude, .qwen, .mistral]
        case .qwen: order = [.qwen, .mistral, .claude]
        case .mistral: order = [.mistral, .qwen, .claude]
        }

        var lastError: Error = ClaudeError.declined
        for model in order {
            let previous = previousQuestions[model] ?? ""
            do {
                let response: ClaudeResponse
                switch model {
                case .claude:
                    if model == start {
                        // If the quick check fails, still let the full call look.
                        let check = (try? await client.quickCheck(frame: frame, previousQuestion: previous)) ?? .new
                        if check == .nothing { return (ClaudeResponse.none, .claude) }
                        if check == .same && answered.contains(.claude) { return (ClaudeResponse.sameAsBefore, .claude) }
                    }
                    response = try await client.analyze(frame: frame, previousQuestion: previous)
                case .qwen:
                    response = try await backup.analyze(frame: frame, previousQuestion: previous)
                case .mistral:
                    response = try await secondBackup.analyze(frame: frame, previousQuestion: previous)
                }
                // A question with no answer counts as not answering.
                if response.hasQuestion && response.answer.isEmpty && response.adjust.isEmpty {
                    throw ClaudeError.declined
                }
                if AIModel.current != model { AIModel.current = model }
                return (response, model)
            } catch {
                lastError = error
            }
        }
        throw lastError
    }

    private func finish(_ result: Result<(ClaudeResponse, AIModel), Error>, from start: AIModel) {
        busy = false
        guard !stopped else { return }

        guard case .success(let (response, model)) = result else {
            if case .failure(let error) = result {
                update {
                    $0.status = "Watching"
                    $0.error = error.localizedDescription
                }
            }
            if Date().timeIntervalSince(lastFailureAnnouncement) >= 20 {
                lastFailureAnnouncement = Date()
                say("None of the AIs could answer this.", status: "No AI could answer")
            } else {
                tryAnalyze()
            }
            return
        }
        lastFailureAnnouncement = .distantPast

        // Said before anything else when a different AI answered.
        let intro = model == start ? "" : "Switched to \(model.rawValue.capitalized).\n"

        if (response.sameQuestion || (response.hasQuestion && response.question == lastQuestion[model]))
            && !(lastAnswer[model] ?? "").isEmpty {
            // The same question is still on screen: say its answer again.
            say(intro + (lastAnswer[model] ?? ""), status: "Repeating")
        } else if response.hasQuestion && !response.answer.isEmpty {
            lastQuestion[model] = response.question
            lastAnswer[model] = response.answer
            update { $0.answers.append(.init(question: response.question, answer: response.answer)) }
            say(intro + response.answer, status: "Speaking")
        } else if !response.adjust.isEmpty {
            say(intro + response.adjust, status: response.adjust)
        } else if !intro.isEmpty {
            say(intro, status: "Watching")
        } else {
            update { $0.status = "Watching" }
            tryAnalyze()
        }
    }

    private func say(_ text: String, status: String) {
        speaking = true
        update { $0.status = status }
        DispatchQueue.main.async { self.speak(text) }
    }

    // Read slowly and evenly, one line at a time with a short pause between
    // lines, then say the answer a second time so it can be checked.
    private func speak(_ text: String) {
        var lines = text.split(whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
        if let last = lines.last, last.lowercased().hasPrefix("the answer") {
            lines.append("One more time, the" + last.dropFirst("The".count))
        }
        lastUtterance = nil
        for (index, line) in lines.enumerated() {
            let utterance = AVSpeechUtterance(string: line)
            utterance.rate = AVSpeechUtteranceDefaultSpeechRate * 0.6
            utterance.voice = AVSpeechSynthesisVoice(language: "en-US")
            if index > 0 { utterance.preUtteranceDelay = 0.6 }
            lastUtterance = utterance
            synth.speak(utterance)
        }
        if lastUtterance == nil { finishedSpeaking() }
    }

    private func finishedSpeaking() {
        queue.async {
            self.speaking = false
            guard !self.stopped else { return }
            self.update { $0.status = "Watching" }
            self.tryAnalyze()
        }
    }

    private func update(_ change: (inout SessionSnapshot) -> Void) {
        change(&snapshot)
        SessionState.write(snapshot)
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didFinish utterance: AVSpeechUtterance) {
        DispatchQueue.main.async {
            guard utterance === self.lastUtterance else { return }
            self.finishedSpeaking()
        }
    }

    func speechSynthesizer(_ synthesizer: AVSpeechSynthesizer, didCancel utterance: AVSpeechUtterance) {
        finishedSpeaking()
    }
}
