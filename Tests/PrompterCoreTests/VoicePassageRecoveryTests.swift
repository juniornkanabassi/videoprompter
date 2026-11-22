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
}
