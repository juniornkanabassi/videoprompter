import Foundation

public enum MarkdownBlockKind: String, Codable, Hashable, Sendable {
  case paragraph, heading, listItem, quote, code, thematicBreak
  /// An Obsidian callout (`> [!info] Title`): production notes, never read aloud.
  case callout
}
public struct DocumentToken: Codable, Hashable, Sendable {
  public var text: String
  public var normalised: String
  public var sourceRange: UTF16SourceRange
  public var blockID: UUID
}
public struct StageDirection: Codable, Hashable, Sendable {
  public var text: String
  public var sourceRange: UTF16SourceRange
}
public struct MarkdownBlock: Codable, Hashable, Identifiable, Sendable {
  public var id: UUID
  public var kind: MarkdownBlockKind
  public var sourceRange: UTF16SourceRange
  public var rawMarkdown: String
  public var spokenTokens: [DocumentToken]
  public var stageDirections: [StageDirection]
}

public struct PrompterDocument: Codable, Hashable, Sendable {
  private static let tokenRegex = try! NSRegularExpression(
    pattern: #"[\p{L}\p{N}][\p{L}\p{N}\p{M}]*(?:['’][\p{L}\p{N}][\p{L}\p{N}\p{M}]*)*"#)
  private static let linkRegex = try! NSRegularExpression(pattern: #"!?\[[^\]\n]+\]\([^\)\n]+\)"#)
  private static let urlRegex = try! NSRegularExpression(pattern: #"https?://[^\s]+"#)
  private static let inlineCodeRegex = try! NSRegularExpression(pattern: #"`[^`\n]*`"#)
  private static let stageDirectionRegex = try! NSRegularExpression(
    pattern: #"(?<!\\)\[([^\]\n]+)\](?!\s*\()"#)
  /// The first line of an Obsidian callout: `> [!type]`, optionally folded with `+`/`-`.
  public static let calloutPattern = #"^[ \t]*>[ \t]*\[!\w+\][+-]?"#
  public var markdown: String
  public var blocks: [MarkdownBlock]
  public var spokenTokens: [DocumentToken] { blocks.flatMap(\.spokenTokens) }
  public init(markdown: String, previous: PrompterDocument? = nil, language: ScriptLanguage = .english) {
    self.markdown = markdown
    let drafts = Self.blockDrafts(markdown)
    let ids = Self.reusedIDs(drafts: drafts, previous: previous?.blocks ?? [])
    blocks = zip(drafts, ids).map { draft, id in
      // A callout is a note for the edit, not script: no words to track and no cues.
      let excluded = draft.kind == .callout
        ? (ranges: [NSRange(location: 0, length: (draft.text as NSString).length)], cues: [])
        : Self.excludedRanges(in: draft.text, base: draft.range.location)
      return MarkdownBlock(
        id: id, kind: draft.kind, sourceRange: draft.range, rawMarkdown: draft.text,
        spokenTokens: Self.tokens(
          in: draft.text, base: draft.range.location, excluding: excluded.ranges, blockID: id, language: language),
        stageDirections: excluded.cues.map { StageDirection(text: $0.text, sourceRange: $0.range) })
    }
  }
  public static func normalise(_ value: String) -> String {
    // NFC first: decomposed script text (PDF imports) and composed recogniser output fold alike.
    value.precomposedStringWithCanonicalMapping.folding(
      options: [.caseInsensitive, .diacriticInsensitive, .widthInsensitive],
      locale: Locale(identifier: "en_GB")
    ).replacingOccurrences(of: "’", with: "'").lowercased()
  }
  private struct Draft {
    var kind: MarkdownBlockKind
    var range: UTF16SourceRange
    var text: String
  }
  /// The marker at the start of a fence line, including its full length.
  public static func fenceMarker(in line: String) -> String? {
    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let first = trimmed.first, first == "`" || first == "~" else { return nil }
    let marker = trimmed.prefix { $0 == first }
    return marker.count >= 3 ? String(marker) : nil
  }

  public static func closesFence(_ marker: String, line: String) -> Bool {
    let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
    guard let character = marker.first else { return false }
    return trimmed.hasPrefix(marker) && trimmed.allSatisfy { $0 == character }
  }

  private static func blockDrafts(_ markdown: String) -> [Draft] {
    let ns = markdown as NSString
    var result: [Draft] = []
    var start: Int?
    var end = 0
    var fence: String?
    var inCallout = false
    // Split on UTF-16 line feeds: a Swift String treats "\r\n" as one character, so a Windows file
    // would otherwise be one line. Each line keeps its "\r", so offsets stay those of the file.
    let lines = ns.components(separatedBy: "\n")
    var cursor = 0
    func append(_ lower: Int, _ upper: Int, isCode: Bool = false) {
      guard upper > lower else { return }
      let range = NSRange(location: lower, length: upper - lower)
      let text = ns.substring(with: range)
      let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
      let kind: MarkdownBlockKind
      if isCode {
        kind = .code
      } else if trimmed.range(of: #"^#{1,6}\s"#, options: .regularExpression) != nil {
        kind = .heading
      } else if trimmed.range(of: #"^(?:[-+*]|\d+[.)])\s"#, options: .regularExpression) != nil {
        kind = .listItem
      } else if trimmed.range(of: calloutPattern, options: .regularExpression) != nil {
        kind = .callout
      } else if trimmed.hasPrefix(">") {
        kind = .quote
      } else if trimmed.range(of: #"^(?:-{3,}|\*{3,}|_{3,})$"#, options: .regularExpression) != nil {
        kind = .thematicBreak
      } else {
        kind = .paragraph
      }
      result.append(Draft(kind: kind, range: UTF16SourceRange(location: lower, length: upper - lower), text: text))
    }
    for (i, line) in lines.enumerated() {
      let length = (line as NSString).length
      let content = line.hasSuffix("\r") ? length - 1 : length
      let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
      if let marker = fence {
        end = cursor + content
        if closesFence(marker, line: line), let s = start {
          append(s, end, isCode: true)
          start = nil
          fence = nil
        }
      } else if let opening = fenceMarker(in: line) {
        if let s = start { append(s, end) }
        start = cursor
        end = cursor + content
        fence = opening
      } else if trimmed.isEmpty {
        if let s = start { append(s, end) }
        start = nil
      } else {
        // A callout is only its own `>` lines: a callout line starts a block and any other line
        // ends one, so script text beside a callout is never swallowed into it and silenced.
        let opensCallout = line.range(of: calloutPattern, options: .regularExpression) != nil
        if let s = start, opensCallout || (inCallout && !trimmed.hasPrefix(">")) {
          append(s, end)
          start = nil
        }
        if start == nil {
          start = cursor
          inCallout = opensCallout
        }
        end = cursor + content
      }
      cursor += length + (i < lines.count - 1 ? 1 : 0)
    }
    if let s = start { append(s, end, isCode: fence != nil) }
    return result
  }
  private static func reusedIDs(drafts: [Draft], previous: [MarkdownBlock]) -> [UUID] {
    var result = drafts.map { _ in UUID() }
    var used = Set<Int>()
    for i in drafts.indices {
      let exact = previous.indices.filter {
        !used.contains($0) && previous[$0].rawMarkdown == drafts[i].text
      }
      if let j = exact.min(by: { abs($0 - i) < abs($1 - i) }) {
        result[i] = previous[j].id
        used.insert(j)
        continue
      }
      let words = Set(similarityTokens(drafts[i].text))
      var candidates: [(Int, Double)] = []
      for j in previous.indices where !used.contains(j) {
        let old = Set(similarityTokens(previous[j].rawMarkdown))
        let unionCount = words.union(old).count
        let overlap = words.intersection(old).count
        let score = unionCount == 0 ? 0.0 : Double(overlap) / Double(unionCount)
        if score >= 0.5 { candidates.append((j, score)) }
      }
      candidates.sort { $0.1 == $1.1 ? abs($0.0 - i) < abs($1.0 - i) : $0.1 > $1.1 }
      if let best = candidates.first,
        candidates.dropFirst().first.map({ best.1 - $0.1 > 0.1 }) ?? true
      {
        result[i] = previous[best.0].id
        used.insert(best.0)
      }
    }
    return result
  }
  private static func similarityTokens(_ text: String) -> [String] {
    tokenMatches(text).map { normalise($0.0.substring(with: $0.1)) }
  }
  private static func tokenMatches(_ text: String) -> [(NSString, NSRange)] {
    let ns = text as NSString
    return tokenRegex.matches(in: text, range: NSRange(location: 0, length: ns.length)).map {
      (ns, $0.range)
    }
  }
  private static func tokens(in text: String, base: Int, excluding: [NSRange], blockID: UUID,
    language: ScriptLanguage) -> [DocumentToken] {
    var matches = tokenMatches(text)
    if language != .english {
      let separator = language == .french ? "[ \u{00a0}\u{202f}]" : "[. \u{00a0}\u{202f}]"
      let grouped = try! NSRegularExpression(pattern: "(?<![\\p{L}\\p{N}])[0-9]{1,3}(?:" + separator + "[0-9]{3})+(?![0-9])")
      let ns = text as NSString
      for group in grouped.matches(in: text, range: NSRange(location: 0, length: ns.length)).reversed() {
        let indices = matches.indices.filter { NSIntersectionRange(matches[$0].1, group.range).length > 0 }
        if let first = indices.first, let last = indices.last { matches.replaceSubrange(first...last, with: [(ns, group.range)]) }
      }
    }
    let tokens = matches.flatMap { ns, range -> [DocumentToken] in
      guard !excluding.contains(where: { NSIntersectionRange($0, range).length > 0 }) else { return [] }
      let value = ns.substring(with: range)
      if language == .english {
        return [DocumentToken(text: value, normalised: normalise(value),
          sourceRange: .init(location: base + range.location, length: range.length), blockID: blockID)]
      }
      // A written number can represent several spoken words, all highlighting the same source.
      if let spelled = language.spellOut(value.filter { !". \u{00a0}\u{202f}".contains($0) }) {
        return tokenMatches(spelled).map { source, wordRange in
          DocumentToken(text: value, normalised: language.normaliseWord(source.substring(with: wordRange)),
            sourceRange: .init(location: base + range.location, length: range.length), blockID: blockID)
        }
      }
      return [DocumentToken(text: value, normalised: language.normaliseWord(value),
        sourceRange: .init(location: base + range.location, length: range.length), blockID: blockID)]
    }
    guard language == .french || language == .italian else { return tokens }
    // Dictation may separate an elided prefix. Keep written apostrophes and word indices intact.
    let prefixes: Set<String> = language == .french ? ["c", "d", "j", "l", "m", "n", "qu", "s", "t"] : ["l", "d"]
    var result: [DocumentToken] = []
    var index = 0
    while index < tokens.count {
      let token = tokens[index]
      if prefixes.contains(token.normalised), index + 1 < tokens.count {
        let next = tokens[index + 1]
        let end = token.sourceRange.location + token.sourceRange.length
        let gap = NSRange(location: end - base, length: max(0, next.sourceRange.location - end))
        if gap.length > 0, (text as NSString).substring(with: gap).allSatisfy({ $0 == " " || $0 == "\t" }) {
          let range = UTF16SourceRange(location: token.sourceRange.location,
            length: next.sourceRange.location + next.sourceRange.length - token.sourceRange.location)
          result.append(DocumentToken(text: (text as NSString).substring(with: NSRange(location: range.location - base, length: range.length)),
            normalised: token.normalised + "'" + next.normalised, sourceRange: range, blockID: blockID))
          index += 2
          continue
        }
      }
      result.append(token)
      index += 1
    }
    return result
  }
  private static func excludedRanges(in text: String, base: Int) -> (
    ranges: [NSRange], cues: [(text: String, range: UTF16SourceRange)]
  ) {
    let ns = text as NSString
    let full = NSRange(location: 0, length: ns.length)
    let linkMatches = linkRegex.matches(in: text, range: full)
    let links = linkMatches.map(\.range)
    let code = inlineCodeRegex.matches(in: text, range: full).map(\.range)
    var ranges = code + urlRegex.matches(in: text, range: full).map(\.range)
    var cues: [(String, UTF16SourceRange)] = []
    for match in linkMatches {
      let raw = ns.substring(with: match.range) as NSString
      let marker = raw.range(of: "](")
      if marker.location != NSNotFound {
        let start = match.range.location + marker.location + 1
        ranges.append(NSRange(location: start, length: NSMaxRange(match.range) - start))
      }
    }
    for match in stageDirectionRegex.matches(in: text, range: full)
    where !links.contains(where: { NSIntersectionRange($0, match.range).length > 0 }) {
      ranges.append(match.range)
      cues.append((ns.substring(with: match.range(at: 1)), .init(location: base + match.range.location, length: match.range.length)))
    }
    return (ranges, cues)
  }
}
