import AppKit
import SwitcherCore

/// The system spell checker, for code that runs while the keyboard waits.
///
/// NSSpellChecker answers from another process, AppleSpell, and there is no timeout
/// on the call. Asked from the tap callback it held every keystroke of the system for
/// as long as that process took: warm 1-3 ms, but 30 ms after half a minute without a
/// question and 50-220 ms after a few (19-21.11: 75 of 120 mid-word conversions held
/// the keyboard for more than 50 ms). A ping did not help, because the spelling check
/// it made and the completions the rules ask for go cold separately.
///
/// So the speller is only ever asked on a queue of its own, and the keyboard waits for
/// an answer for `budget` and no longer. An answer that comes later is kept, and
/// `onLateAnswer` tells the app, which may still act on it (a rewrite in the next
/// callback). The first letter of a word warms the same questions up in the
/// background, with a fixed text, never with what the user typed.
final class SpellerGate {

    private struct Question: Hashable {
        enum Kind: Hashable { case prefix, word }
        let kind: Kind
        let language: String
        let text: String
    }

    private let speller = NSSpellChecker.shared
    /// The only thread that talks to the speller.
    private let queue = DispatchQueue(label: "com.oateplov.layoutswitcher.speller", qos: .userInteractive)
    private let lock = NSLock()

    // Under the lock.
    private var answers: [Question: (known: Bool, at: TimeInterval)] = [:]
    /// Asked for and not answered in time: whoever asked is told when the answer is in.
    private var late: Set<Question> = []
    private var lastAnswer = -TimeInterval.infinity
    private var warmedAt = -TimeInterval.infinity
    private var hold: TimeInterval = 0

    /// How long a keystroke waits for an answer. Main thread only.
    var budget: TimeInterval = SpellerGate.keyboardBudget
    static let keyboardBudget: TimeInterval = 0.020

    /// On the main thread: an answer that came after its keystroke had gone on, and
    /// that would have let a mid-word rule through ("no word starts like this").
    var onLateAnswer: (() -> Void)?

    private static let warmAfter: TimeInterval = 10
    private static let warmTimeout: TimeInterval = 5
    /// The speller learns words too: what it said is not kept for long.
    private static let answerLife: TimeInterval = 600
    private static let answersKept = 400

    private var now: TimeInterval { ProcessInfo.processInfo.systemUptime }

    /// Cheap, for the first letter of a word: the questions of the rules, asked of a
    /// fixed text, so that the real one two letters later finds the process awake.
    func wakeUp() {
        lock.lock()
        let due = now - lastAnswer > Self.warmAfter && now - warmedAt > Self.warmTimeout
        if due { warmedAt = now }
        lock.unlock()
        guard due else { return }
        queue.async { [self] in warm() }
    }

    private func warm() {
        for language in ["ru", "en"] where speller.availableLanguages.contains(language) {
            _ = completes(language == "ru" ? "при" : "the", language: language)
            _ = spells(language == "ru" ? "привет" : "hello", language: language)
        }
        lock.lock()
        lastAnswer = now
        lock.unlock()
    }

    // MARK: - the speller itself, on `queue`

    private func completes(_ prefix: String, language: String) -> Bool {
        let n = (prefix as NSString).length
        let found = speller.completions(forPartialWordRange: NSRange(location: 0, length: n), in: prefix,
                                        language: language, inSpellDocumentWithTag: 0) ?? []
        return !found.isEmpty
    }

    private func spells(_ word: String, language: String) -> Bool {
        let wrong = speller.checkSpelling(of: word, startingAt: 0, language: language, wrap: false,
                                          inSpellDocumentWithTag: 0, wordCount: nil)
        return wrong.location == NSNotFound
    }

    // MARK: - asking, on the main thread

    /// What is already known. No word starts with the letters of a longer prefix
    /// either, once none starts with a shorter one. Under the lock.
    private func remembered(_ q: Question) -> Bool? {
        let fresh = now - Self.answerLife
        if let a = answers[q], a.at >= fresh { return a.known }
        guard q.kind == .prefix, q.text.count > 1 else { return nil }
        for n in 1..<q.text.count {
            let shorter = Question(kind: .prefix, language: q.language, text: String(q.text.prefix(n)))
            if let a = answers[shorter], a.at >= fresh, !a.known { return false }
        }
        return nil
    }

    /// nil when the speller did not answer within `budget`.
    private func ask(_ q: Question, timings: CallbackTimings) -> Bool? {
        lock.lock()
        if let known = remembered(q) { lock.unlock(); return known }
        lock.unlock()
        let answered = DispatchSemaphore(value: 0)
        queue.async { [self] in
            lock.lock()
            let known = remembered(q)
            // Answered by a question before this one: whoever waited was told then.
            if known != nil { late.remove(q) }
            let wait = hold
            lock.unlock()
            if known == nil {
                if wait > 0 { Thread.sleep(forTimeInterval: wait) }
                let answer = q.kind == .prefix ? completes(q.text, language: q.language)
                                               : spells(q.text, language: q.language)
                lock.lock()
                if answers.count >= Self.answersKept { answers.removeAll(keepingCapacity: true) }
                answers[q] = (answer, now)
                lastAnswer = now
                // Only "nothing starts like this" lets a rule through after the fact.
                let tell = late.remove(q) != nil && q.kind == .prefix && !answer
                lock.unlock()
                if tell { DispatchQueue.main.async { [weak self] in self?.onLateAnswer?() } }
            }
            answered.signal()
        }
        if answered.wait(timeout: .now() + budget) == .success {
            lock.lock()
            defer { lock.unlock() }
            return remembered(q)
        }
        lock.lock()
        defer { lock.unlock() }
        // The answer may have come in between the two: then it is simply used.
        if let known = remembered(q) { return known }
        late.insert(q)
        timings.spellerMisses += 1
        return nil
    }

    /// Give the engine the dictionaries of the system, far larger than ours, for the
    /// rare words about to be rewritten. The process is woken up right away, before
    /// the keyboard depends on it.
    func attach(to engine: DetectionEngine, timings: CallbackTimings, mayAsk: @escaping () -> Bool) {
        func oracle(_ kind: Question.Kind, _ language: String) -> (String) -> Bool? {
            { [self] text in
                timings.spellerAsked += 1
                return timings.measure("spell") {
                    ask(Question(kind: kind, language: language, text: text), timings: timings)
                }
            }
        }
        if speller.availableLanguages.contains("ru") {
            engine.ruPrefixOracle = oracle(.prefix, "ru")
            engine.ruWordOracle = oracle(.word, "ru")
        }
        if speller.availableLanguages.contains("en") {
            engine.enPrefixOracle = oracle(.prefix, "en")
            engine.enWordOracle = oracle(.word, "en")
        }
        engine.spellerReady = mayAsk
        lock.lock()
        warmedAt = now
        lock.unlock()
        queue.async { [self] in warm() }
    }

    // MARK: - for the scenarios

    /// Every new answer takes `delay` longer and the keyboard waits `budget` for it;
    /// what was answered before is forgotten, so that the question is asked again.
    func rehearse(delay: TimeInterval, budget: TimeInterval) {
        queue.sync {}                       // answers still on their way belong to the scenario before
        lock.lock()
        hold = delay
        answers.removeAll()
        late.removeAll()
        lock.unlock()
        self.budget = budget
    }
}
