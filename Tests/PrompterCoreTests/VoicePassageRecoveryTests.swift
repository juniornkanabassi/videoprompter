import CoreMedia
import XCTest

@testable import PrompterCore
@testable import VideoPrompter

final class VoicePassageRecoveryTests: XCTestCase {
  private func fixture() throws -> String {
    let url = try XCTUnwrap(Bundle.module.url(forResource: "short-200-script", withExtension: "md", subdirectory: "Fixtures"))
    return try String(contentsOf: url, encoding: .utf8)
  }

  private func script() throws -> [DocumentToken] {
    PrompterDocument(markdown: try fixture()).spokenTokens
  }

  private func event(_ text: String, at end: Double, id: String = "cumulative") -> RecognitionEvent {
    .init(replacementID: id, generation: 1, text: text, isFinal: false,
      timestamp: end, localeIdentifier: "en_GB", audioStart: 0, audioEnd: end)
  }

  func testCumulativeRereadReturnsToTheOpeningSentence() throws {
    let tokens = try script()
    let initial = "a short while ago I made a video asking what is stopping Barcelona"
    let opening = "what would stop PSG from playing their B team in La Liga and winning it"
    let start = try XCTUnwrap(tokens.firstIndex { $0.normalised == "short" }) - 1
    var tracker = RecognitionTracker(generation: 1, tokenIndex: start)
    let advanced = tracker.consume(event(initial, at: 4), script: tokens)
    XCTAssertGreaterThan(advanced.tokenIndex, start)

    for count in 1...opening.split(separator: " ").count {
      let reread = opening.split(separator: " ").prefix(count).joined(separator: " ")
      _ = tracker.consume(event(initial + " " + reread, at: 4 + Double(count) / 3), script: tokens)
    }

    XCTAssertEqual(tokens[tracker.tokenIndex].normalised, "it")
    XCTAssertLessThan(tracker.tokenIndex, start)
  }

  func testDistinctiveSentenceFindsALandingBeyondTheForwardWindow() throws {
    let tokens = try script()
    let passage = "but do Barca really need Raphinha Pedri Yamal and Rodri all starting to beat Elche Levante and Osasuna"
    let landing = try XCTUnwrap(tokens.firstIndex { $0.normalised == "osasuna" })
    XCTAssertGreaterThan(landing, PhraseMatcher().forwardWindow)
    var tracker = RecognitionTracker(generation: 1, tokenIndex: 4)
    let update = tracker.consume(event(passage, at: 6), script: tokens)
    XCTAssertEqual(update.tokenIndex, landing)
  }

  func testAdLibAndRepeatedClubAndLeagueNamesHoldTheCurrentPassage() throws {
    let tokens = try script()
    let position = try XCTUnwrap(tokens.firstIndex { $0.normalised == "counterarguments" })
    var tracker = RecognitionTracker(generation: 1, tokenIndex: position)
    let utterances = ["well let me think about how to say this",
      "PSG", "La Liga", "PSG La Liga PSG La Liga", "the PSG team in La Liga"]
    for (index, utterance) in utterances.enumerated() {
      let update = tracker.consume(event(utterance, at: Double(index + 1), id: "\(index)"), script: tokens)
      XCTAssertEqual(update.tokenIndex, position, utterance)
    }
  }

  func testRewritingTheSameAudioCannotUndoAConfirmedSkip() throws {
    let tokens = try script()
    let passage = "Raphinha Pedri Yamal and Rodri all starting to beat Elche Levante and Osasuna"
    var tracker = RecognitionTracker(generation: 1, tokenIndex: 4)
    let landing = tracker.consume(event(passage, at: 5), script: tokens).tokenIndex
    XCTAssertEqual(tokens[landing].normalised, "osasuna")
    let correction = "what would stop PSG from playing their B team in La Liga and winning it"
    let updated = tracker.consume(event(correction, at: 5.1), script: tokens)
    XCTAssertEqual(updated.tokenIndex, landing)
  }

  @MainActor
  func testPrimaryParakeetFollowsClearRereadWithNoSecondVote() throws {
    let name = "Short200Passage.\(UUID())"
    let defaults = try XCTUnwrap(TestDefaults.suite(named: name))
    defer { TestDefaults.remove(name) }
    let session = SessionStore(defaults: defaults)
    var settings = PrompterSettings()
    settings.speechEngine = "parakeet"
    settings.allowsBackwardVoiceTracking = true
    session.present(record: .init(metadata: .init(title: "Short 200", fileName: "short-200.md"),
      markdown: try fixture()), settings: settings)
    let tokens = try script()
    let paragraph = try XCTUnwrap(tokens.firstIndex { $0.normalised == "short" }) - 1
    session.seek(to: paragraph)
    session.play(captureAudio: false)
    defer { session.pause() }

    func deliver(_ text: String, end: Double, source: String = "parakeet") {
      session.acceptSpeechCandidate(.init(replacementID: source, generation: 1,
        locale: .init(identifier: "en_GB"), text: text,
        range: .init(start: .zero, end: CMTime(seconds: end, preferredTimescale: 100)),
        isFinal: false, source: source))
    }
    let first = "a short while ago I made a video asking what is stopping Barcelona"
    deliver(first, end: 4)
    deliver(first, end: 4, source: "unified")
    XCTAssertGreaterThan(session.lastConfirmedTokenIndex ?? 0, paragraph)
    let repeated = "what would stop PSG from playing their B team in La Liga and winning it"
    for count in 1...repeated.split(separator: " ").count {
      deliver(first + " " + repeated.split(separator: " ").prefix(count).joined(separator: " "),
        end: 4 + Double(count) / 3)
    }
    XCTAssertEqual(session.lastConfirmedTokenIndex, paragraph - 1)

    deliver(first + " from rotating in La Liga in the same way", end: 9.2, source: "unified")
    XCTAssertEqual(session.lastConfirmedTokenIndex, paragraph - 1, "A late hypothesis cannot undo the reread")
    deliver(first + " " + repeated + " a short while ago", end: 10)
    XCTAssertEqual(session.lastConfirmedTokenIndex, paragraph + 3)
  }

  func testRereadRespectsFollowRepeatsBeingOff() throws {
    let tokens = try script()
    let position = try XCTUnwrap(tokens.firstIndex { $0.normalised == "barcelona" })
    var tracker = RecognitionTracker(generation: 1, tokenIndex: position)
    let update = tracker.consume(
      event("what would stop PSG from playing their B team in La Liga and winning it", at: 5),
      script: tokens, allowsBackward: false)
    XCTAssertEqual(update.tokenIndex, position)
  }

  private func event(_ text: String, from start: Double, to end: Double, id: String) -> RecognitionEvent {
    .init(replacementID: id, generation: 1, text: text, isFinal: false,
      timestamp: end, localeIdentifier: "en_GB", audioStart: start, audioEnd: end)
  }

  func testCorrectionOfTheSameAudioCannotJumpAcrossTheScript() throws {
    let tokens = try script()
    var tracker = RecognitionTracker(generation: 1, tokenIndex: 10)
    let heard = "a short while ago I made a video asking"
    let start = tracker.consume(event(heard, from: 0, to: 4, id: "p"), script: tokens).tokenIndex
    // The recogniser rewrites the same audio as a distant passage, then corrects itself back.
    let rewrite = "a short while ago Raphinha Pedri Yamal and Rodri all starting to beat Elche"
    XCTAssertEqual(tracker.consume(event(rewrite, from: 0, to: 4, id: "p"), script: tokens).tokenIndex, start)
    _ = tracker.consume(event(heard + " what is", from: 0, to: 4, id: "p"), script: tokens)
    XCTAssertLessThan(tracker.tokenIndex, 40, "only local movement")
  }

  func testRewrittenTailJumpsOnlyOnceTheNextRevisionKeepsIt() throws {
    let tokens = try script()
    var tracker = RecognitionTracker(generation: 1, tokenIndex: 10)
    let heard = "a short while ago I made a video asking"
    let start = tracker.consume(event(heard, at: 4), script: tokens).tokenIndex
    let rewrite = "a short while ago Raphinha Pedri Yamal and Rodri all starting to beat Elche"
    XCTAssertEqual(tracker.consume(event(rewrite, at: 5), script: tokens).tokenIndex, start, "an unstable tail waits")
    let elche = try XCTUnwrap(tokens.firstIndex { $0.normalised == "elche" })
    let kept = tracker.consume(event(rewrite + " Levante", at: 5.4), script: tokens)
    XCTAssertEqual(kept.tokenIndex, elche + 1)
    XCTAssertTrue(kept.recoveredPassage)
  }

  func testWordByWordReachesTheSameDistantPassageAsOneUpdate() throws {
    let tokens = try script()
    let phrase = "and win 6 0 comfortably with their B team then surely Barça"
    let surely = try XCTUnwrap(tokens.firstIndex { $0.normalised == "surely" })
    var whole = RecognitionTracker(generation: 1, tokenIndex: 135)
    let landing = whole.consume(event(phrase, at: 4), script: tokens).tokenIndex
    XCTAssertEqual(landing, surely + 1)
    var stepped = RecognitionTracker(generation: 1, tokenIndex: 135)
    let words = phrase.split(separator: " ")
    for count in 1...words.count {
      _ = stepped.consume(event(words.prefix(count).joined(separator: " "), at: Double(count) / 3), script: tokens)
    }
    XCTAssertEqual(stepped.tokenIndex, landing)
  }

  func testSpelledAndWrittenNumbersFindTheSamePassage() throws {
    let tokens = try script()
    let third = try XCTUnwrap(tokens.firstIndex { $0.normalised == "3rd" })
    var tracker = RecognitionTracker(generation: 1, tokenIndex: 4)
    let update = tracker.consume(event("as Villarreal finished third in La Liga last season", at: 4), script: tokens)
    XCTAssertEqual(update.tokenIndex, third + 5)
    XCTAssertTrue(update.recoveredPassage)
  }

  @MainActor
  func testPairedRewindTheSessionRejectsLeavesThatRecogniserInPlace() throws {
    let name = "Short200Paired.\(UUID())"
    let defaults = try XCTUnwrap(TestDefaults.suite(named: name))
    defer { TestDefaults.remove(name) }
    let session = SessionStore(defaults: defaults)
    var settings = PrompterSettings()
    settings.speechEngine = "parakeet"
    settings.allowsBackwardVoiceTracking = true
    session.present(record: .init(metadata: .init(title: "Short 200", fileName: "short-200.md"),
      markdown: try fixture()), settings: settings)
    let tokens = try script()
    let paragraph = try XCTUnwrap(tokens.firstIndex { $0.normalised == "short" }) - 1
    session.seek(to: paragraph)
    session.play(captureAudio: false)
    defer { session.pause() }
    func deliver(_ text: String, id: String = "parakeet", end: Double, source: String = "parakeet") {
      session.acceptSpeechCandidate(.init(replacementID: id, generation: 1,
        locale: .init(identifier: "en_GB"), text: text,
        range: .init(start: .zero, end: CMTime(seconds: end, preferredTimescale: 100)),
        isFinal: false, source: source))
    }
    deliver("a short while ago I made a video asking what is stopping Barcelona", end: 8)
    let reader = try XCTUnwrap(session.lastConfirmedTokenIndex)
    let own = try XCTUnwrap(session.pairedTrackers["parakeet"]?.tokenIndex)
    // Older audio than the accepted frontier: the session refuses the rewind, so must the tracker.
    deliver("what would stop PSG from playing their B team in La Liga", id: "late", end: 7)
    XCTAssertEqual(session.lastConfirmedTokenIndex, reader)
    XCTAssertEqual(session.pairedTrackers["parakeet"]?.tokenIndex, own)
  }

  func testReanchoredTrackerCannotJumpBackToTheAbandonedPassage() throws {
    let tokens = try script()
    let osasuna = try XCTUnwrap(tokens.firstIndex { $0.normalised == "osasuna" })
    var lagging = RecognitionTracker(generation: 1, tokenIndex: osasuna - 12)
    _ = lagging.consume(event("but do Barca really need", at: 9), script: tokens)
    // The other recogniser took the reader back to the opening at 10 s.
    lagging.reanchor(to: 14, minimumAudioStart: 10)
    _ = lagging.consume(event("but do Barca really need Raphinha", at: 10.5), script: tokens)
    let late = lagging.consume(event(
      "but do Barca really need Raphinha Pedri Yamal and Rodri all starting to beat Elche", at: 11.5), script: tokens)
    XCTAssertEqual(late.tokenIndex, 14, "a lagging recogniser stays at the new anchor")
    XCTAssertFalse(late.recoveredPassage)
  }

  // Round 2 (Sol): pending exact matches, the abandoned-passage hold, recent-tail stability.

  private func phrase(_ tokens: [DocumentToken], _ first: Int, _ last: Int) -> String {
    tokens[first...last].map(\.text).joined(separator: " ")
  }

  func testPendingPassageIsTakenWhenTheNextRevisionRepeatsItOrAddsAnAdLib() throws {
    let tokens = try script()
    let raphinha = try XCTUnwrap(tokens.firstIndex { $0.normalised == "raphinha" })
    let osasuna = try XCTUnwrap(tokens.firstIndex { $0.normalised == "osasuna" })
    for follow in ["", " sorry"] {
      var tracker = RecognitionTracker(generation: 1, tokenIndex: 10)
      let start = tracker.consume(event(phrase(tokens, 15, 23), at: 4), script: tokens).tokenIndex
      let distant = phrase(tokens, raphinha, osasuna)
      XCTAssertEqual(tracker.consume(event(distant, at: 7), script: tokens).tokenIndex, start, "a rewritten tail waits")
      let kept = tracker.consume(event(distant + follow, at: 7.5), script: tokens)
      XCTAssertEqual(kept.tokenIndex, osasuna, "kept with\(follow.isEmpty ? " no change" : follow)")
      XCTAssertTrue(kept.recoveredPassage)
    }
  }

  func testSameAudioDistantRewriteStaysPendingAfterABaseline() throws {
    let tokens = try script()
    let raphinha = try XCTUnwrap(tokens.firstIndex { $0.normalised == "raphinha" })
    let abandoned = phrase(tokens, raphinha - 5, raphinha - 1)
    var tracker = RecognitionTracker(generation: 1, tokenIndex: raphinha - 5)
    _ = tracker.consume(event(abandoned, at: 9.5), script: tokens)
    tracker.reanchor(to: 200, minimumAudioStart: 10)
    _ = tracker.consume(event(abandoned + " so", at: 10.3), script: tokens)
    let reread = abandoned + " so " + phrase(tokens, 0, 14)
    XCTAssertEqual(tracker.consume(event(reread, at: 10.3), script: tokens).tokenIndex, 200,
      "the baseline keeps its audio time, so the same audio cannot jump")
    XCTAssertEqual(tokens[tracker.consume(event(reread, at: 11), script: tokens).tokenIndex].normalised, "it")
  }

  func testLateTailOfTheAbandonedPassageStaysAtTheAnchorPastFourSeconds() throws {
    let tokens = try script()
    let raphinha = try XCTUnwrap(tokens.firstIndex { $0.normalised == "raphinha" })
    let osasuna = try XCTUnwrap(tokens.firstIndex { $0.normalised == "osasuna" })
    let abandoned = phrase(tokens, raphinha - 5, raphinha - 1)
    var lagging = RecognitionTracker(generation: 1, tokenIndex: raphinha - 5)
    _ = lagging.consume(event(abandoned, at: 9.5), script: tokens)
    lagging.reanchor(to: 14, minimumAudioStart: 10)
    _ = lagging.consume(event(abandoned + " " + phrase(tokens, raphinha, raphinha + 1), at: 10.3), script: tokens)
    let late = lagging.consume(event(abandoned + " " + phrase(tokens, raphinha, osasuna), at: 14.1), script: tokens)
    XCTAssertEqual(late.tokenIndex, 14)
    XCTAssertFalse(late.recoveredPassage)
  }

  func testManualSeekDoesNotHoldAJumpToAnotherPassage() throws {
    let tokens = try script()
    let raphinha = try XCTUnwrap(tokens.firstIndex { $0.normalised == "raphinha" })
    let osasuna = try XCTUnwrap(tokens.firstIndex { $0.normalised == "osasuna" })
    // Apple Speech: one tracker, the reader scrolled by hand from word 100 back to word 10.
    var tracker = RecognitionTracker(generation: 1, tokenIndex: 100)
    tracker.reanchor(to: 10, minimumAudioStart: 10)
    let update = tracker.consume(event(phrase(tokens, raphinha, osasuna), from: 10.1, to: 11.5, id: "apple"), script: tokens)
    XCTAssertEqual(update.tokenIndex, osasuna, "1.5 s after a manual seek")
    XCTAssertTrue(update.recoveredPassage)
  }

  func testAnEarlyNumberRewriteDoesNotHoldAJump() throws {
    let tokens = try script()
    let raphinha = try XCTUnwrap(tokens.firstIndex { $0.normalised == "raphinha" })
    let osasuna = try XCTUnwrap(tokens.firstIndex { $0.normalised == "osasuna" })
    var tracker = RecognitionTracker(generation: 1, tokenIndex: 0)
    _ = tracker.consume(event("twenty five " + phrase(tokens, 0, 20), at: 6), script: tokens)
    let update = tracker.consume(
      event("25 " + phrase(tokens, 0, 20) + " " + phrase(tokens, raphinha, osasuna), at: 10), script: tokens)
    XCTAssertEqual(update.tokenIndex, osasuna)
    XCTAssertTrue(update.recoveredPassage)
  }

  func testAFinalThatOnlyRewritesEarlyWordsDoesNotJumpBack() throws {
    let tokens = try script()
    var tracker = RecognitionTracker(generation: 1, tokenIndex: 14)
    let partial = phrase(tokens, 15, 32)
    XCTAssertEqual(tracker.consume(event(partial, at: 6, id: "fr"), script: tokens).tokenIndex, 32)
    // The other locale carries the reader on.
    let ahead = tracker.consume(event(phrase(tokens, 33, 52), at: 9, id: "en"), script: tokens).tokenIndex
    XCTAssertEqual(ahead, 52)
    // The first locale's final: its first word corrected, the same tail, nothing new.
    let final = "Quite " + partial.split(separator: " ").dropFirst().joined(separator: " ") + "."
    let update = tracker.consume(.init(replacementID: "fr", generation: 1, text: final, isFinal: true,
      timestamp: 10, localeIdentifier: "en_GB", audioStart: 0, audioEnd: 10), script: tokens)
    XCTAssertEqual(update.tokenIndex, ahead)
    XCTAssertFalse(update.recoveredPassage)
  }

  func testRereadOfTheAbandonedPassageSurvivesTheHold() throws {
    let tokens = try script()
    let old = phrase(tokens, 286, 290)
    let baseline = phrase(tokens, 286, 292)
    let reread = baseline + " " + phrase(tokens, 291, 303)
    var tracker = RecognitionTracker(generation: 1, tokenIndex: 285)
    XCTAssertEqual(tracker.consume(event(old, at: 9.5), script: tokens).tokenIndex, 290)
    tracker.reanchor(to: 14, minimumAudioStart: 10)
    _ = tracker.consume(event(baseline, at: 10.3), script: tokens)
    _ = tracker.consume(event(reread, at: 13.8), script: tokens)
    XCTAssertEqual(tracker.consume(event(reread, at: 15.2), script: tokens).tokenIndex, 303)
    var final = event(reread, at: 15.3)
    final.isFinal = true
    XCTAssertEqual(tracker.consume(final, script: tokens).tokenIndex, 303)
    XCTAssertEqual(tracker.consume(event(reread + " scratch that", at: 16), script: tokens).tokenIndex, 303)
  }

  func testAbandonedTranscriptCannotJumpJustBecauseTheHoldExpired() throws {
    let tokens = try script()
    let old = phrase(tokens, 286, 290)
    for start in [291, 293] {
      var tracker = RecognitionTracker(generation: 1, tokenIndex: 285)
      _ = tracker.consume(event(old, at: 9.5), script: tokens)
      tracker.reanchor(to: 14, minimumAudioStart: 10)
      let baseline = phrase(tokens, 286, 292)
      _ = tracker.consume(event(baseline, at: 10.3), script: tokens)
      let prefix = start == 291 ? old : baseline
      XCTAssertEqual(tracker.consume(event(prefix + " " + phrase(tokens, start, 303), at: 14.1), script: tokens).tokenIndex, 14)
      XCTAssertEqual(tracker.consume(event(prefix + " " + phrase(tokens, start, 304), at: 15.1), script: tokens).tokenIndex, 14)
    }
  }

  func testPostAnchorAudioCanReturnToTheAbandonedPassage() throws {
    let tokens = try script()
    var tracker = RecognitionTracker(generation: 1, tokenIndex: 285)
    _ = tracker.consume(event(phrase(tokens, 286, 290), at: 9.5), script: tokens)
    tracker.reanchor(to: 14, minimumAudioStart: 10)
    let reread = phrase(tokens, 291, 303)
    XCTAssertEqual(tracker.consume(event(reread, from: 10.1, to: 13.8, id: "fresh"), script: tokens).tokenIndex, 303)
    var final = event(reread, from: 10.1, to: 15.2, id: "fresh")
    final.isFinal = true
    XCTAssertEqual(tracker.consume(final, script: tokens).tokenIndex, 303)
  }

  func testAdLibDoesNotConfirmAPendingRewriteOfTheSameAudio() throws {
    let tokens = try script()
    var tracker = RecognitionTracker(generation: 1, tokenIndex: 10)
    XCTAssertEqual(tracker.consume(event(phrase(tokens, 15, 23), at: 4), script: tokens).tokenIndex, 23)
    let rewrite = phrase(tokens, 291, 303)
    XCTAssertEqual(tracker.consume(event(rewrite, at: 4), script: tokens).tokenIndex, 23)
    XCTAssertEqual(tracker.consume(event(rewrite + " uh", at: 4.32), script: tokens).tokenIndex, 23)
    XCTAssertEqual(tracker.consume(event(phrase(tokens, 291, 304), at: 5), script: tokens).tokenIndex, 23)
    XCTAssertEqual(tracker.consume(event(phrase(tokens, 291, 309), at: 7), script: tokens).tokenIndex, 309)
  }

  @MainActor
  func testAppleFinalWithOneAlreadyReadWordCannotRewind() throws {
    for correction in ["Quite", "Yes so here is what I meant quite"] {
      let name = "Short200Apple.\(UUID())"
      let defaults = try XCTUnwrap(TestDefaults.suite(named: name))
      defer { TestDefaults.remove(name) }
      let session = try pairedSession(defaults, engine: "apple", start: 14)
      defer { session.pause() }
      let tokens = try script()
      let opening = phrase(tokens, 15, 32)
      say(session, opening, end: 6, source: "fr-FR", locale: "fr-FR")
      XCTAssertEqual(session.lastConfirmedTokenIndex, 32)
      say(session, phrase(tokens, 33, 52), end: 9, source: "en-GB", start: 5.8, locale: "en-GB")
      XCTAssertEqual(session.lastConfirmedTokenIndex, 52)
      let changed = correction + " " + opening.split(separator: " ").dropFirst().joined(separator: " ")
      say(session, changed + " " + phrase(tokens, 33, 33), end: 10, source: "fr-FR", locale: "fr-FR", final: true)
      XCTAssertEqual(session.lastConfirmedTokenIndex, 52)
      say(session, phrase(tokens, 0, 14), end: 14, source: "new-en", start: 10.1, locale: "en-GB")
      XCTAssertEqual(session.lastConfirmedTokenIndex, 14, "A new utterance can still rewind")
    }
  }

  @MainActor
  func testPairedRereadHeldAfterAJumpIsPublishedWhenReconsidered() throws {
    let name = "Short200HeldReread.\(UUID())"
    let defaults = try XCTUnwrap(TestDefaults.suite(named: name))
    defer { TestDefaults.remove(name) }
    let session = try pairedSession(defaults)
    defer { session.pause() }
    let tokens = try script()
    say(session, phrase(tokens, 15, 23), end: 4, source: "unified")
    say(session, phrase(tokens, 291, 303), end: 10, source: "parakeet")
    XCTAssertEqual(session.lastConfirmedTokenIndex, 303)
    let baseline = phrase(tokens, 15, 24)
    say(session, baseline, end: 10.2, source: "unified")
    let reread = baseline + " " + phrase(tokens, 20, 35)
    say(session, reread, end: 13.7, source: "unified")
    XCTAssertEqual(session.lastConfirmedTokenIndex, 303)
    say(session, reread, end: 15.2, source: "unified", final: true)
    XCTAssertEqual(session.lastConfirmedTokenIndex, 35)
    say(session, reread + " scratch that", end: 16, source: "unified")
    XCTAssertEqual(session.lastConfirmedTokenIndex, 35)
  }

  @MainActor
  private func pairedSession(_ defaults: UserDefaults, engine: String = "parakeet", start: Int = 10) throws -> SessionStore {
    let session = SessionStore(defaults: defaults)
    var settings = PrompterSettings()
    settings.speechEngine = engine
    settings.allowsBackwardVoiceTracking = true
    session.present(record: .init(metadata: .init(title: "Short 200", fileName: "short-200.md"),
      markdown: try fixture()), settings: settings)
    session.seek(to: start)
    session.play(captureAudio: false)
    return session
  }

  @MainActor
  private func say(_ session: SessionStore, _ text: String, end: Double, source: String, publish: Bool = true,
    start: Double = 0, locale: String = "en_GB", final: Bool = false)
  {
    session.acceptSpeechCandidate(.init(replacementID: source, generation: 1,
      locale: .init(identifier: locale), text: text,
      range: .init(start: CMTime(seconds: start, preferredTimescale: 100), end: CMTime(seconds: end, preferredTimescale: 100)),
      isFinal: final, source: source, publishesPosition: publish, requiresRewindAgreement: true))
  }

  @MainActor
  func testRereadSoonAfterACompetingJumpTakesTheReaderBack() throws {
    let name = "Short200Reread.\(UUID())"
    let defaults = try XCTUnwrap(TestDefaults.suite(named: name))
    defer { TestDefaults.remove(name) }
    let session = try pairedSession(defaults)
    defer { session.pause() }
    let tokens = try script()
    let raphinha = try XCTUnwrap(tokens.firstIndex { $0.normalised == "raphinha" })
    let osasuna = try XCTUnwrap(tokens.firstIndex { $0.normalised == "osasuna" })
    say(session, phrase(tokens, 15, 23), end: 4, source: "unified")
    say(session, phrase(tokens, raphinha, osasuna), end: 10, source: "parakeet")
    XCTAssertEqual(session.lastConfirmedTokenIndex, osasuna)
    say(session, phrase(tokens, 15, 24), end: 10.2, source: "unified")
    let reread = phrase(tokens, 15, 24) + " " + phrase(tokens, 0, 14)
    say(session, reread, end: 13.7, source: "unified")
    XCTAssertEqual(session.lastConfirmedTokenIndex, 14, "the whole opening was heard by 13.7 s")
    say(session, reread, end: 14.5, source: "unified")
    say(session, reread + " sorry", end: 14.7, source: "unified")
    XCTAssertEqual(session.lastConfirmedTokenIndex, 14)
  }

  @MainActor
  func testPublishedBackupUpdateMovesItsOwnTrackerWithTheReader() throws {
    let name = "Short200Backup.\(UUID())"
    let defaults = try XCTUnwrap(TestDefaults.suite(named: name))
    defer { TestDefaults.remove(name) }
    let session = try pairedSession(defaults)
    defer { session.pause() }
    let tokens = try script()
    let raphinha = try XCTUnwrap(tokens.firstIndex { $0.normalised == "raphinha" })
    let osasuna = try XCTUnwrap(tokens.firstIndex { $0.normalised == "osasuna" })
    let tenet = try XCTUnwrap(tokens.firstIndex { $0.normalised == "tenet" })
    say(session, phrase(tokens, 15, 23), end: 4, source: "parakeet")
    say(session, phrase(tokens, raphinha, osasuna), end: 5, source: "unified", publish: false)
    XCTAssertEqual(session.lastConfirmedTokenIndex, 23)
    say(session, phrase(tokens, raphinha, osasuna) + " " + phrase(tokens, tenet, tenet + 12), end: 10, source: "unified")
    let reader = try XCTUnwrap(session.lastConfirmedTokenIndex)
    XCTAssertGreaterThan(reader, 23)
    XCTAssertEqual(session.pairedTrackers["unified"]?.tokenIndex, reader)
    say(session, phrase(tokens, raphinha, osasuna) + " " + phrase(tokens, tenet, tenet + 15), end: 11, source: "unified")
    XCTAssertEqual(session.pairedTrackers["unified"]?.tokenIndex, session.lastConfirmedTokenIndex)
    XCTAssertEqual(session.lastConfirmedTokenIndex, tenet + 15)
  }
}
