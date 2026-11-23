import Foundation

private let commonWords: Set<String> = [
  "the", "and", "that", "this", "with", "from", "have", "your", "you", "for", "are", "was",
  "but", "because", "not", "une", "les", "des", "dans", "pour", "est", "que", "qui",
]

/// Numbers as dictation may write them where a script has digits, or the reverse: every single-word
/// spelling from zero to ninety-nine ("five", "twenty", not "twenty-one", which is two words), and
/// the first three ordinals.
private let spelledNumbers: [String: String] = {
  let formatter = NumberFormatter()
  formatter.numberStyle = .spellOut
  formatter.locale = Locale(identifier: "en_GB")
  var table = ["first": "1st", "second": "2nd", "third": "3rd"]
  for number in 0...99 {
    if let word = formatter.string(from: number as NSNumber), word.allSatisfy(\.isLetter) { table[word] = "\(number)" }
  }
  return table
}()

public struct PhraseMatch: Equatable, Sendable {
  public var tokenIndex: Int
  public var score: Double
  public var direction: Direction
  public enum Direction: Sendable { case forward, backward }
}
public struct PhraseMatcher: Sendable {
  public var backwardWindow: Int
  public var forwardWindow: Int
  public var minimumBackwardTokens: Int
  public init(backwardWindow: Int = 120, forwardWindow: Int = 80, minimumBackwardTokens: Int = 4) {
    self.backwardWindow = backwardWindow
    self.forwardWindow = forwardWindow
    self.minimumBackwardTokens = minimumBackwardTokens
  }
  public var language: ScriptLanguage = .english
  /// Continuation runs (`forwardExtension`, the local forward match) only start from this many most
  /// recent recognised words. `RecognitionTracker` bounds it, because Parakeet keeps one revision for
  /// a whole reading and trying every start made each result cost the square of everything said
  /// since Start.
  public var runStarts = Int.max
  /// The longest evidence the general forward search can use. At most one word per window token can
  /// match, so longer evidence covers under 0.63 of itself: below the 0.68 threshold less the 0.05
  /// runner margin, it can neither win nor block a winner, and skipping it changes no result.
  public var forwardEvidenceLimit: Int { Int(Double(backwardWindow + forwardWindow + 1) / 0.63) }
  /// Rewrites recognised text before matching; see `HeardWordList`. The one place it is applied is
  /// `RecognitionTracker.consumeCandidates`, which every engine's text passes through.
  public var heardWords: HeardWordList?
  fileprivate var common: Set<String> { language == .english ? commonWords : language.commonWords }
  public func match(recognised: [String], script: [DocumentToken], currentIndex: Int)
    -> PhraseMatch?
  {
    let words = recognised.map(PrompterDocument.normalise).filter { !$0.isEmpty }
    let target = script.map(\.normalised)
    guard !words.isEmpty && !target.isEmpty else { return nil }
    let current = min(max(0, currentIndex), target.count - 1)
    if words.count >= minimumBackwardTokens {
      let phrase = Array(words.suffix(min(words.count, 10)))
      let informative = phrase.filter { $0.count > 2 && !common.contains($0) }
      guard informative.count >= minimumBackwardTokens else {
        if let match = localForwardMatch(words: words, target: target, current: current) { return match }
        return forwardMatch(words: words, script: script, current: current)
      }
      let lo = max(0, current - backwardWindow)
      let hi = min(target.count, current + forwardWindow + 1)
      var starts: [Int] = []
      if hi - lo >= phrase.count {
        for i in lo...(hi - phrase.count) where Array(target[i..<i + phrase.count]) == phrase {
          starts.append(i)
        }
      }
      let behind = starts.filter { $0 + phrase.count - 1 < current }
      if behind.count == 1 && starts.count == 1 {
        return PhraseMatch(tokenIndex: behind[0] + phrase.count - 1, score: 1, direction: .backward)
      }
    }
    if let match = localForwardMatch(words: words, target: target, current: current) { return match }
    return forwardMatch(words: words, script: script, current: current)
  }
  /// The tail of a fresh revision, when it continues the script exactly from the next token, is
  /// speech the reader has just produced, so it is credited at once rather than waiting for enough
  /// later evidence to clear the ordinary forward thresholds. That wait is what made the word being
  /// spoken dim only once the next word had begun.
  ///
  /// The run must end on the revision's last word, which keeps this to speech just heard, and must
  /// continue the script contiguously from the next token, which keeps it from speculating ahead or
  /// moving back. It deliberately does not require the revision to be a pure append: the dictation
  /// engine rewrites its own tail constantly ("a better champ" becoming "a better Champions
  /// League"), and gating on appends alone left the fix dormant for most of a reading.
  public func forwardExtension(words: [String], script: [DocumentToken], currentIndex: Int)
    -> PhraseMatch?
  {
    let target = script.map(\.normalised)
    guard !words.isEmpty, !target.isEmpty else { return nil }
    let start = min(max(0, currentIndex), target.count - 1) + 1
    guard start < target.count else { return nil }
    for source in recentStarts(words.count) {
      let (word, index, _) = follow(words, from: source, along: target, at: start)
      guard word == words.count, index > start,
        target[start..<index].contains(where: continues)
      else { continue }
      // Below 1 so a proper match always outranks a fresh tail, and never on filler alone:
      // a trailing "and" or "the" would otherwise win every candidate sort on its own.
      return PhraseMatch(tokenIndex: index - 1, score: 0.99, direction: .forward)
    }
    return nil
  }
  private func localForwardMatch(
    words: [String], target: [String], current: Int
  ) -> PhraseMatch? {
    let start = current + 1
    guard start < target.count else { return nil }
    for wordStart in recentStarts(words.count) {
      let (source, targetIndex, informative) = follow(words, from: wordStart, along: target, at: start)
      let sourceCount = source - wordStart
      let rest = words[source...]
      // The run has to sit at the reader's frontier, so no more of the revision may be left
      // unexplained after it than the run itself covers. Without that, any interior window could
      // be credited: on a script that repeats a phrase, the "a better Champions League player
      // than" he had spoken a paragraph earlier matched the same phrase ahead of him and dimmed
      // six words he had not reached, while the eleven words he had actually said since were
      // ignored. A misrecognised tail is short, so this still credits the nearest continuation; but
      // a longer one must name a word of what follows, or it is speech after an older copy of the
      // run: "in the Champions League and you in" (he had said "... fewer minutes in") dimmed the
      // repeat's "League" before he said it.
      let next = target[targetIndex..<min(target.count, targetIndex + rest.count + 2)]
      if rest.count <= sourceCount, sourceCount >= 3, informative >= 2,
        rest.count < 2 || rest.contains(where: { continues($0) && next.contains($0) })
      {
        return PhraseMatch(tokenIndex: targetIndex - 1, score: 1, direction: .forward)
      }
    }
    return nil
  }
  private func forwardMatch(words spoken: [String], script: [DocumentToken], current: Int) -> PhraseMatch? {
    // Normalise numbers once, retaining the same year-shortening rule as local continuations.
    let target = script.map { key($0.normalised) }
    let words = spoken.map(key)
    let lo = max(0, current - backwardWindow)
    let hi = min(target.count, current + forwardWindow + 1)
    var destinationScores: [Int: Double] = [:]
    for recognisedStart in max(0, words.count - forwardEvidenceLimit)..<words.count {
      let evidence = Array(words[recognisedStart...])
      guard evidence.count >= min(2, words.count) else { continue }
      let informativeCount = evidence.filter { $0.count > 2 && !common.contains($0) }.count
      guard informativeCount > 0 else { continue }
      for start in lo..<hi where sameKey(evidence[0], target[start]) {
        var ti = start
        var matched = 0
        var last = start
        var trailingMatches = 0
        var leadingInformative = 0
        var leadingIntact = true
        // After a skip of eight or more words inside the phrase, the run that resumes there.
        var landing: (informative: Int, intact: Bool)?
        for word in evidence {
          let before = ti
          while ti < hi && !sameKey(word, target[ti]) { ti += 1 }
          if ti < hi {
            let informative = word.count > 2 && !common.contains(word) ? 1 : 0
            leadingIntact = leadingIntact && ti == before
            if leadingIntact { leadingInformative += informative }
            if ti - max(before, current + 1) >= 8 { landing = (0, true) } else if ti != before { landing?.intact = false }
            if landing?.intact == true { landing?.informative += informative }
            matched += 1
            last = ti
            ti += 1
            trailingMatches = ti - before == 1 ? trailingMatches + 1 : 1
          } else {
            // A word that appears nowhere ahead is a misrecognition, not the end of the phrase.
            // Leaving the scan at the window's end discarded every word after it, so one wrong
            // word ("point" for "points") stranded the rest of a sentence. The run is broken all
            // the same, so the contiguity counter starts again.
            ti = before
            trailingMatches = 0
            leadingIntact = false
            landing?.intact = false
          }
        }
        let coverage = Double(matched) / Double(evidence.count)
        let gaps = Double(max(0, last - start + 1 - matched))
        // Skipping eight or more words he has not been heard saying takes an unbroken run of at least
        // three informative words where the match lands, before the phrase or inside it. On weaker
        // evidence a phrase said here ("their defence", "argue that Barcelona", "you still") was
        // credited to the same words a paragraph ahead and dimmed everything in between. A shorter
        // skip keeps the looser rules: that is the recogniser dropping or garbling a word or two.
        if start > current + 8, leadingInformative < 3 { continue }
        // Nor do words he has only just read: those are the same words said again, not a skip. On
        // 25 October "Liverpool are a bigger club than", heard while "Liverpool are bigger than
        // Barça" was being read, was credited to "PSG were a bigger club than Arsenal" 26 words on.
        // The same holds for a skip inside the phrase. Distinct words, so a name said twice does
        // not count as two.
        if start > current + 8 || landing != nil, current >= 0 {
          let recent = Set(target[max(0, current - 10)...current])
          let repeated = Set(evidence.filter { $0.count > 2 && !common.contains($0) }).intersection(recent).count
          if repeated >= 2 { continue }
        }
        if let landing, landing.informative < 3 { continue }
        // A lone word after a gap is weak evidence wherever the phrase starts: "ties that ... they"
        // credited the "they" four words on, over the "knocked them out" he had not said.
        guard gaps == 0 || trailingMatches >= 2 || last <= current + 1 else { continue }
        guard words.count == 1 || informativeCount >= 2 || start <= current + 1 else { continue }
        let distance = Double(max(0, start - current))
        let score =
          coverage - gaps * 0.035 - distance * 0.002 - min(0.18, Double(recognisedStart) * 0.025)
        destinationScores[last] = max(destinationScores[last] ?? -1, score)
      }
    }
    let ranked = destinationScores.map { (index: $0.key, score: $0.value) }.sorted {
      $0.score > $1.score
    }
    let best = ranked.first
    let runner = ranked.dropFirst().first?.score ?? 0
    guard let best, best.index >= current, best.score >= (words.count == 1 ? 0.98 : 0.68),
      best.score - runner >= (words.count == 1 ? 0.2 : 0.05)
    else { return nil }
    return PhraseMatch(tokenIndex: best.index, score: best.score, direction: .forward)
  }
  /// Word-onset credit. A live hypothesis often ends on the start of the word being spoken ("a better
  /// champ"), a few hundred milliseconds before the recogniser commits to the whole word. When the
  /// words before that fragment end exactly where the reader already is (or continue the script from
  /// there, as `forwardExtension` credits), and the fragment is the first three or more letters of
  /// the very next script word, that word is dimmed now.
  ///
  /// Only the next word is ever considered, so nothing is skipped and nothing moves back. A fragment
  /// that is a whole common word ("the" before "these") or that begins a common word proves nothing
  /// and is refused, as is a fragment with no anchoring words before it.
  public func onsetCredit(words: [String], script: [DocumentToken], currentIndex: Int) -> PhraseMatch? {
    let target = script.map(\.normalised)
    guard let fragment = words.last, words.count >= 2, target.indices.contains(currentIndex) else { return nil }
    let head = Array(words.dropLast())
    let reached: Int
    if head.count >= 2, endsOn(head.suffix(2), target: target, through: currentIndex) {
      reached = currentIndex
    } else if let run = forwardExtension(words: head, script: script, currentIndex: currentIndex) {
      reached = run.tokenIndex
    } else {
      return nil
    }
    let next = reached + 1
    guard next < target.count, fragment.count >= 3, fragment != target[next],
      target[next].hasPrefix(fragment), !common.contains(target[next]),
      !common.contains(where: { $0.hasPrefix(fragment) })
    else { return nil }
    return PhraseMatch(tokenIndex: next, score: 0.98, direction: .forward)
  }
  private func recentStarts(_ count: Int) -> Range<Int> { max(0, count - runStarts)..<count }
  /// Whether `words` are exactly the script tokens ending at `through`.
  private func endsOn(_ words: ArraySlice<String>, target: [String], through: Int) -> Bool {
    var end = through + 1
    for word in words.reversed() {
      if end >= 1, same(word, target[end - 1]) {
        end -= 1
        continue
      }
      let expanded = contractionComponents(word)
      guard expanded.count > 1, end >= expanded.count,
        Array(target[(end - expanded.count)..<end]) == expanded
      else { return false }
      end -= expanded.count
    }
    return true
  }
  /// Follows `words` from `source` along the script from `index` while each word continues it. A
  /// reader leaves a word out ("saying [that] he's a better") and the recogniser drops one ("G/A"
  /// heard as "G"), which stranded the whole continuation, so one script word may be stepped over,
  /// once, when at least two recognised words carry on after it (with only one, a false start,
  /// "defender in 2024" before "defender in the 2024", dimmed the "the" too early). Stepping over
  /// the very next word also needs the two words heard before the run to end where he is, or an
  /// already credited "I'm not saying" skips "saying" onto the "I am not saying" after it.
  private func follow(_ words: [String], from source: Int, along target: [String], at start: Int)
    -> (word: Int, index: Int, informative: Int)
  {
    let anchored = source >= 2 && endsOn(words[(source - 2)..<source], target: target, through: start - 1)
    var word = source, index = start, informative = 0
    var skip: (word: Int, index: Int, informative: Int)?
    while word < words.count {
      var covered = coverage(of: words[word], in: target, at: index)
      if covered == nil, skip == nil, word > source || anchored,
        let next = coverage(of: words[word], in: target, at: index + 1)
      {
        skip = (word, index, informative)
        index += 1
        covered = next
      }
      guard let covered else { break }
      informative += target[index..<index + covered].filter(continues).count
      index += covered
      word += 1
    }
    if let skip, word - skip.word < 2 { return skip }
    return (word, index, informative)
  }
  /// Whether a script word, heard right where the reader is, is evidence he is saying it: an
  /// informative word or a number. Numbers count only here, next to the reader: "from an xG of 5.4
  /// and" is all short words, filler and digits, and stayed bright until "put". Far from the reader
  /// they prove nothing, because a script repeats its figures ("2.88", "2024-25").
  private func continues(_ word: String) -> Bool {
    word.count > 2 && !common.contains(word) || word.contains(where: \.isNumber)
  }
  /// How many script tokens a recognised word covers at `index`: itself, or for a contraction the
  /// words it stands for ("I'm" continues a script's "I'm" as well as its "I am"), or none for the
  /// "percent" dictation may add after a script's "35%".
  private func coverage(of word: String, in target: [String], at index: Int) -> Int? {
    guard index < target.count else { return nil }
    if same(word, target[index]) { return 1 }
    if language == .english, word == "percent", index > 0, target[index - 1].allSatisfy(\.isNumber) { return 0 }
    let expanded = contractionComponents(word)
    return expanded.count > 1 && target[index...].starts(with: expanded) ? expanded.count : nil
  }
  /// The form words are compared in: a spelled number is its digits ("five" is "5", "second" is
  /// "2nd"), so dictation and the script match whichever way each writes it. Without it every
  /// "five" against a "5" broke the run.
  func key(_ word: String) -> String { language == .english ? (spelledNumbers[word] ?? word) : word }
  /// Whether a recognised word next to the reader is this script token: the same key, or a year
  /// for its short form ("2025" for the "25" of "2024-25").
  private func same(_ word: String, _ token: String) -> Bool {
    sameKey(key(word), key(token))
  }
  private func sameKey(_ word: String, _ token: String) -> Bool {
    word == token || language == .english && word.count == 4 && token.count == 2 && word.hasSuffix(token) && word.allSatisfy(\.isNumber)
  }
  private func contractionComponents(_ word: String) -> [String] {
    guard language == .english else { return [word] }
    switch word {
    case "i'm": return ["i", "am"]
    case "he's": return ["he", "is"]
    case "she's": return ["she", "is"]
    case "we're": return ["we", "are"]
    case "they're": return ["they", "are"]
    default: return [word]
    }
  }
}

/// Whole-script recovery takes an exact, unique passage with several distinct words that are
/// uncommon in this script. Ordinary continuation still uses the local matcher.
private struct PassageIndex: Sendable {
  static let minimumWords = 6
  let words: [String]
  let positions: [String: [Int]]

  init(_ script: [DocumentToken], key: (String) -> String) {
    // Matched on the matcher's keys, so "one"/"1" and "third"/"3rd" are the same word here too.
    let words = script.map { key($0.normalised) }
    self.words = words
    positions = Dictionary(grouping: words.indices, by: { words[$0] })
  }

  func recover(_ fresh: ArraySlice<String>, from current: Int, rewindWords: Int,
    common: Set<String>) -> PhraseMatch?
  {
    let longest = min(12, fresh.count)
    guard longest >= Self.minimumWords else { return nil }
    for length in stride(from: longest, through: Self.minimumWords, by: -1) {
      let phrase = fresh.suffix(length)
      let distinct = Set(phrase.filter {
        $0.count > 2 && !common.contains($0) && !$0.contains(where: \.isNumber)
      })
      let weight = distinct.reduce(0.0) { sum, word in
        sum + 1 / Double(positions[word]?.count ?? 1)
      }
      guard weight >= 2.5, let first = phrase.first else { continue }

      var start: Int?
      for index in positions[first] ?? [] where words[index...].starts(with: phrase) {
        if start != nil { return nil }
        start = index
      }
      guard let start else { continue }
      let end = start + length - 1
      // A nearby echo can be the tail of the current sentence, including an ad-lib at the end.
      if current - end >= 8 {
        if length <= rewindWords { return .init(tokenIndex: end, score: 1, direction: .backward) }
        if rewindWords >= Self.minimumWords { continue }
      }
      if start > current + 8 {
        return .init(tokenIndex: end, score: 1, direction: .forward)
      }
      return nil
    }
    return nil
  }

  /// Find the baseline's last words near the abandoned position. A new exact run into those same
  /// words shows the speaker went back, whereas an old transcript can simply keep extending.
  func restarts(_ fresh: ArraySlice<String>, endingAt end: Int, baseline: [String], near abandoned: Int) -> Bool {
    let tail = baseline.suffix(6)
    guard tail.count >= 2, let last = tail.last else { return false }
    let landings = (positions[last] ?? []).filter {
      $0 >= max(tail.count - 1, abandoned - 2) && $0 <= abandoned + RecognitionTracker.abandonedReach
        && words[($0 + 1 - tail.count)...$0].elementsEqual(tail)
    }
    guard landings.count == 1 else { return false }
    let length = zip(fresh.reversed(), words[...end].reversed()).prefix { $0 == $1 }.count
    return end + 1 - length < landings[0]
  }
}

public struct RecognitionUpdate: Equatable, Sendable {
  public enum Status: Equatable, Sendable {
    case advanced, held, staleGeneration, duplicateRevision
  }
  public var status: Status
  public var tokenIndex: Int
  public internal(set) var recoveredPassage = false
}
public struct RecognitionTracker: Sendable {
  private struct Revision: Sendable {
    var words: [String]
    var isFinal: Bool
    var advanced: Bool
    /// Words a whole-script recovery has already used; local matches do not credit words, so a
    /// longer distant phrase can still override a provisional local match.
    var creditedWords = 0
    var audioEnd: TimeInterval = -.infinity
    var rewindBaseline: [String] = []
    var pending: PendingPassage?
  }

  private struct PendingPassage: Sendable {
    var match: PhraseMatch
    var words: [String]
    var readyAt: TimeInterval
    var needsMatchingContinuation: Bool
  }
  public private(set) var generation: UInt64
  public private(set) var tokenIndex: Int
  private var revisions: [String: Revision] = [:]
  private var seekBaselines: [String: [String]] = [:]
  /// Revisions whose first result covering audio past the re-anchor watermark has been taken as a
  /// baseline rather than credited. See `consumeCandidates`.
  private var postSeekBaselined: Set<String> = []
  private var minimumSeekAudioStart: TimeInterval?
  private var acceptedAudio: [ClosedRange<TimeInterval>] = []
  private var progressAudioEnd = -Double.infinity
  /// A late cumulative transcript can keep describing the abandoned passage indefinitely.
  /// During the lookahead, even a proven restart there waits for reconsideration.
  private var recoveryHold: (until: TimeInterval, anchor: Int, abandoned: Int)?
  /// Long enough for a recogniser whose words trail its submitted audio by several seconds; it only
  /// blocks the abandoned stretch, so it never delays a genuine jump elsewhere.
  static let recoveryLookahead: TimeInterval = 5
  /// How far past the abandoned position a late hypothesis can still reach.
  static let abandonedReach = 40
  private var matcher: PhraseMatcher
  private var passageIndex: (script: [DocumentToken], index: PassageIndex)?
  /// `HeardWordList.scriptWords` for the last script seen. Same-storage arrays compare in O(1), so
  /// a caller passing one cached token array never refolds the whole script per result.
  private var scriptWordsCache: (script: [DocumentToken], words: Set<String>)?
  /// How far back in a revision the matcher starts runs, unless more words than this are new.
  public static let recentRunStarts = 64
  public init(generation: UInt64 = 0, tokenIndex: Int = 0, matcher: PhraseMatcher = .init()) {
    self.generation = generation
    self.tokenIndex = tokenIndex
    self.matcher = matcher
  }
  public mutating func invalidate(startingAt index: Int? = nil) {
    generation &+= 1
    revisions.removeAll()
    seekBaselines.removeAll()
    postSeekBaselined.removeAll()
    minimumSeekAudioStart = nil
    acceptedAudio.removeAll()
    progressAudioEnd = -.infinity
    recoveryHold = nil
    if let index { tokenIndex = max(0, index) }
  }
  public mutating func seek(to index: Int) {
    tokenIndex = max(0, index)
    invalidate(startingAt: tokenIndex)
  }
  public mutating func reanchor(to index: Int, minimumAudioStart: TimeInterval) {
    let abandoned = tokenIndex
    tokenIndex = max(0, index)
    acceptedAudio.removeAll()
    progressAudioEnd = minimumAudioStart
    minimumSeekAudioStart = minimumAudioStart
    recoveryHold = (minimumAudioStart + Self.recoveryLookahead, tokenIndex, abandoned)
    postSeekBaselined.removeAll()
    seekBaselines = revisions.mapValues(\.words)
    for key in revisions.keys { revisions[key]?.pending = nil }
  }

  /// How many words this revision adds after the previous one's recent words, or nil when those
  /// words (bar the last two, which may still be corrected) no longer read in order. Only the recent
  /// tail counts, so an early rewrite such as "twenty five" to "25" does not hold a jump.
  static func appendedAfterRecentTail(of old: [String], in new: [String]) -> Int? {
    if new.starts(with: old) { return new.count - old.count }
    let tail = old.suffix(12).dropLast(2)
    guard !tail.isEmpty else { return max(0, new.count - old.count) }
    guard new.count >= tail.count,
      let start = (0...(new.count - tail.count)).last(where: { new[$0..<($0 + tail.count)].elementsEqual(tail) })
    else { return nil }
    return max(0, new.count - (start + tail.count + 2))
  }
  public mutating func consume(_ event: RecognitionEvent, script: [DocumentToken], allowsBackward: Bool = true)
    -> RecognitionUpdate
  {
    consumeCandidates([event], script: script, allowsBackward: allowsBackward)
  }
  public mutating func consumeCandidates(_ events: [RecognitionEvent], script: [DocumentToken], allowsBackward: Bool = true)
    -> RecognitionUpdate
  {
    guard !events.isEmpty else { return .init(status: .held, tokenIndex: tokenIndex) }
    var candidates: [(event: RecognitionEvent, match: PhraseMatch, recovery: Bool)] = []
    var sawFresh = false
    var scriptWords: Set<String> = []
    if matcher.heardWords != nil {
      if let cache = scriptWordsCache, cache.script == script {
        scriptWords = cache.words
      } else {
        scriptWords = HeardWordList.scriptWords(script)
        scriptWordsCache = (script, scriptWords)
      }
    }
    for event in events where event.generation == generation {
      let key = "\(event.localeIdentifier)|\(event.replacementID)"
      let text = matcher.heardWords?.rewrite(event.text, avoiding: scriptWords) ?? event.text
      let words = PrompterDocument(markdown: text, language: matcher.language).spokenTokens.map(\.normalised)
      let old = revisions[key]
      let newAudio = old.map { event.audioEnd > $0.audioEnd } ?? true
      let pending = old?.pending.flatMap { words.starts(with: $0.words) ? $0 : nil }
      let canReconsider = pending.map { newAudio && event.audioEnd >= $0.readyAt } ?? false
      if old?.words == words && old?.isFinal == event.isFinal && !canReconsider { continue }
      var wordsToMatch = words
      if let baseline = seekBaselines[key] {
        // Audio the reader had already spoken before re-anchoring must not count again, and the
        // first result that reaches past the watermark still describes mostly that older audio: it
        // arrives a moment late and its tail is speech from before the move. Crediting it threw the
        // reader straight back to where the scroll-back had just taken him from. Take that result
        // as the baseline too, so only what the revision adds afterwards is treated as new speech.
        if let minimumSeekAudioStart,
          event.audioEnd <= minimumSeekAudioStart || !postSeekBaselined.contains(key)
        {
          if event.audioEnd > minimumSeekAudioStart { postSeekBaselined.insert(key) }
          revisions[key] = .init(words: words, isFinal: event.isFinal, advanced: false, audioEnd: event.audioEnd)
          seekBaselines[key] = words
          sawFresh = true
          continue
        }
        guard words.starts(with: baseline) else {
          revisions[key] = .init(words: words, isFinal: event.isFinal, advanced: false, audioEnd: event.audioEnd)
          seekBaselines[key] = words
          sawFresh = true
          continue
        }
        wordsToMatch = Array(words.dropFirst(baseline.count))
      } else if let minimumSeekAudioStart, event.audioStart < minimumSeekAudioStart {
        revisions[key] = .init(words: words, isFinal: event.isFinal, advanced: false, audioEnd: event.audioEnd)
        seekBaselines[key] = words
        sawFresh = true
        continue
      }
      // Continuation runs start among the recent or new words only. The matcher gets every word any
      // of its searches can start from, plus eight more so its earliest-start penalty and the
      // anchoring words before a run come out as on the whole revision.
      let unchanged = zip(old?.words ?? [], words).prefix { $0 == $1 }.count
      var matcher = self.matcher
      matcher.runStarts = max(Self.recentRunStarts, words.count - unchanged)
      wordsToMatch = Array(wordsToMatch.suffix(max(matcher.runStarts, matcher.forwardEvidenceLimit) + 8))
      let appendedWords = old.flatMap { words.starts(with: $0.words) ? words.dropFirst($0.words.count) : nil }
      let credited = old?.creditedWords ?? 0
      let hasAudioRange = event.audioEnd > event.audioStart
      // With overlapping audio, the words already observed at the accepted frontier form a
      // baseline. Align its text so an early insertion cannot masquerade as freshly spoken words.
      let rewindBaseline = if let old {
        old.audioEnd <= progressAudioEnd ? old.words : old.rewindBaseline
      } else {
        hasAudioRange && event.audioStart < progressAudioEnd ? words : []
      }
      revisions[key] = .init(words: words, isFinal: event.isFinal, advanced: old?.advanced ?? false,
        creditedWords: credited, audioEnd: event.audioEnd, rewindBaseline: rewindBaseline, pending: pending)
      sawFresh = true
      let added: Int? = if let old {
        appendedWords?.count ?? Self.appendedAfterRecentTail(of: old.words, in: words)
      } else {
        words.count
      }
      let freshAudio = !hasAudioRange || event.audioEnd > progressAudioEnd
      let rewindCount = allowsBackward && freshAudio
        ? min(wordsToMatch.count, Self.appendedAfterRecentTail(of: rewindBaseline, in: words) ?? 0) : 0
      let ordinary = matcher.match(recognised: wordsToMatch, script: script, currentIndex: tokenIndex)
      if let ordinary {
        if ordinary.direction == .backward {
          if newAudio || !hasAudioRange, let added, added > 0, rewindCount >= matcher.minimumBackwardTokens,
            let fresh = matcher.match(recognised: Array(wordsToMatch.suffix(rewindCount)), script: script, currentIndex: tokenIndex),
            fresh.direction == .backward
          {
            candidates.append((event, fresh, false))
          }
        } else if !(old?.advanced == true && appendedWords?.isEmpty == false
          && appendedWords?.allSatisfy { matcher.common.contains($0) } == true
          && ordinary.tokenIndex - tokenIndex > (appendedWords?.count ?? 0))
        {
          candidates.append((event, ordinary, false))
        }
      }
      // Keep the whole-script search open across local progress. A quarantined rewrite can only
      // contribute the words after it until a later callback confirms its exact continuation.
      let rewriteFloor = pending.flatMap { $0.needsMatchingContinuation ? $0.words.count : nil } ?? 0
      let recoveryFloor = max(credited, rewriteFloor)
      let freshCount = min(max(0, words.count - recoveryFloor), wordsToMatch.count)
      if freshCount >= PassageIndex.minimumWords, added != 0 {
        if passageIndex?.script != script { passageIndex = (script, PassageIndex(script, key: matcher.key)) }
        let fresh = wordsToMatch.suffix(freshCount).map(matcher.key)
        if let passages = passageIndex?.index,
          let recovered = passages.recover(fresh[...], from: tokenIndex, rewindWords: rewindCount, common: matcher.common)
        {
          var readyAt = -Double.infinity
          if let hold = recoveryHold, isAbandoned(recovered.tokenIndex),
            let minimumSeekAudioStart, event.audioStart < minimumSeekAudioStart
          {
            if seekBaselines[key].map({
                passages.restarts(fresh[...], endingAt: recovered.tokenIndex, baseline: $0.map(matcher.key), near: hold.abandoned)
              }) == true
            {
              readyAt = hold.until
            } else {
              readyAt = .infinity
            }
          }
          if readyAt < .infinity {
            if newAudio, added != nil, event.audioEnd >= readyAt {
              candidates.append((event, recovered, true))
            } else {
              let appendedAfterAnchor = seekBaselines[key] != nil
                && (appendedWords?.count ?? 0) >= PassageIndex.minimumWords
              let uncertainSpeech = !newAudio || (added == nil && recovered.direction == .backward)
              revisions[key]?.pending = .init(match: recovered, words: words, readyAt: readyAt,
                needsMatchingContinuation: uncertainSpeech && !appendedAfterAnchor)
            }
          }
        }
      }
      if canReconsider, let pending {
        var match = pending.match
        let directionStillApplies = match.direction == .forward ? match.tokenIndex > tokenIndex + 8
          : rewindCount >= PassageIndex.minimumWords && tokenIndex - match.tokenIndex >= 8
        if directionStillApplies {
          let following = script.dropFirst(match.tokenIndex + 1).lazy.map { matcher.key($0.normalised) }
          let continuation = zip(words.dropFirst(pending.words.count).lazy.map(matcher.key), following)
            .prefix { $0 == $1 }.count
          if !pending.needsMatchingContinuation || continuation >= PassageIndex.minimumWords {
            match.tokenIndex += continuation
            if match.direction == .forward || tokenIndex - match.tokenIndex >= 8 {
              candidates.append((event, match, true))
            }
          }
        }
      }
      if let extended = matcher.forwardExtension(
        words: wordsToMatch, script: script, currentIndex: tokenIndex)
      {
        candidates.append((event, extended, false))
      }
      if let onset = matcher.onsetCredit(words: wordsToMatch, script: script, currentIndex: tokenIndex) {
        candidates.append((event, onset, false))
      }
    }
    guard events.contains(where: { $0.generation == generation }) else {
      return .init(status: .staleGeneration, tokenIndex: tokenIndex)
    }
    guard sawFresh else { return .init(status: .duplicateRevision, tokenIndex: tokenIndex) }
    // A cumulative result needs exact evidence to revisit the abandoned stretch. A segment
    // recorded entirely after the re-anchor can follow speech there in the ordinary way.
    if let minimumSeekAudioStart {
      candidates.removeAll {
        !$0.recovery && $0.event.audioStart < minimumSeekAudioStart
          && abs($0.match.tokenIndex - tokenIndex) > 12 && isAbandoned($0.match.tokenIndex)
      }
    }
    candidates.sort {
      if $0.recovery != $1.recovery { return $0.recovery }
      return $0.match.score == $1.match.score
        ? $0.match.tokenIndex > $1.match.tokenIndex : $0.match.score > $1.match.score
    }
    guard let winner = candidates.first else { return .init(status: .held, tokenIndex: tokenIndex) }
    if winner.event.audioEnd > winner.event.audioStart {
      let range = winner.event.audioStart...winner.event.audioEnd
      if acceptedAudio.contains(where: { existing in
        let overlap = max(
          0, min(existing.upperBound, range.upperBound) - max(existing.lowerBound, range.lowerBound)
        )
        let union =
          max(existing.upperBound, range.upperBound) - min(existing.lowerBound, range.lowerBound)
        return union > 0 && overlap / union >= 0.72
      }) {
        return .init(status: .duplicateRevision, tokenIndex: tokenIndex)
      }
      if winner.event.isFinal { acceptedAudio.append(range) }
    }
    if winner.match.tokenIndex != tokenIndex {
      let key = "\(winner.event.localeIdentifier)|\(winner.event.replacementID)"
      if var revision = revisions[key] {
        revision.advanced = true
        revision.rewindBaseline = revision.words
        revision.pending = nil
        if winner.recovery { revision.creditedWords = max(revision.creditedWords, revision.words.count) }
        revisions[key] = revision
      }
      progressAudioEnd = max(progressAudioEnd, winner.event.audioEnd)
      // Speech confirmed near the new anchor: this recogniser has caught up with the reader.
      if !winner.recovery, let hold = recoveryHold, abs(winner.match.tokenIndex - hold.anchor) <= 12 { recoveryHold = nil }
    }
    if winner.recovery, isAbandoned(winner.match.tokenIndex) { recoveryHold = nil }
    tokenIndex = winner.match.tokenIndex
    return .init(status: .advanced, tokenIndex: tokenIndex, recoveredPassage: winner.recovery)
  }

  private func isAbandoned(_ index: Int) -> Bool {
    guard let hold = recoveryHold else { return false }
    return (hold.abandoned...(hold.abandoned + Self.abandonedReach)).contains(index)
  }
}
