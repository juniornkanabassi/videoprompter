import Foundation

public enum ControlCLI {
  public struct Invocation: Sendable {
    public var action: String
    public var params: [String: String]
    public var json: Bool
    public var dataDirectory: String?
    public var readsStandardInput = false
  }
  public struct UsageError: Error, CustomStringConvertible { public let description: String }
  /// `--text-size` and `--textSize` both name the `textSize` parameter.
  static func parameterName(flag: String) -> String {
    let parts = flag.dropFirst(2).split(separator: "-", omittingEmptySubsequences: false)
    guard let first = parts.first else { return "" }
    return String(first) + parts.dropFirst().map { String($0.prefix(1)).uppercased() + String($0.dropFirst()) }.joined()
  }
  /// Parameters that may stand alone as `--yes`, without a value.
  private static let booleanNames = Set(ControlProtocol.commands.flatMap(\.params).filter { $0.kind == "boolean" }.map(\.name))
  public static func parse(_ argv: [String]) throws -> Invocation {
    var words: [String] = []; var flags: [String: String] = [:]
    var json = false; var directory: String?; var show = false
    var readsStandardInput = false; var version = false
    var i = 0
    while i < argv.count {
      let word = argv[i]; i += 1
      switch word {
      case "--json": json = true
      case "--show": show = true
      case "--help", "-h": return Invocation(action: "help", params: [:], json: json, dataDirectory: directory)
      case "--version": version = true
      default:
        if word.hasPrefix("--") {
          let parts = word.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
          let flag = String(parts[0])
          let name = parameterName(flag: flag)
          let value: String
          if parts.count == 2 { value = String(parts[1]) }
          else if booleanNames.contains(name), !(i < argv.count && ["true", "false", "1", "0"].contains(argv[i])) { value = "true" }
          else {
            guard i < argv.count, !argv[i].hasPrefix("--") else { throw UsageError(description: "Missing value for \(word)") }
            value = argv[i]; i += 1
          }
          if flag == "--text", parts.count == 1, value == "-" { readsStandardInput = true }
          if flag == "--data-directory" { directory = value }
          else {
            guard flags[name] == nil else { throw UsageError(description: "Repeated flag \(flag)") }
            flags[name] = value
          }
        } else { words.append(word) }
      }
    }
    if version { return Invocation(action: "version", params: [:], json: json, dataDirectory: directory) }
    if words == ["mcp-manifest"], flags.isEmpty, !show { return Invocation(action: "mcp-manifest", params: [:], json: true, dataDirectory: directory) }
    guard let command = ControlProtocol.commands.first(where: { words.starts(with: $0.words) }) else { throw UsageError(description: "Unknown command. Use videoprompter --help.") }
    if !Features.recording && command.action.hasPrefix("record_") {
      throw UsageError(description: "Recording is not available in this build")
    }
    let values = Array(words.dropFirst(command.words.count)); let positional = command.params.filter(\.positional)
    guard values.count <= positional.count else { throw UsageError(description: "Too many arguments for \(command.words.joined(separator: " "))") }
    for (param, value) in zip(positional, values) {
      guard flags[param.name] == nil else { throw UsageError(description: "Supply \(param.name) once") }
      flags[param.name] = value
    }
    if show {
      guard command.params.contains(where: { $0.name == "show" }) else { throw UsageError(description: "--show is supported by script open and present") }
      flags["show"] = "true"
    }
    guard flags.keys.allSatisfy({ name in command.params.contains { $0.name == name } }) else { throw UsageError(description: "Unknown flag for \(command.words.joined(separator: " ")). Use videoprompter --help.") }
    for p in command.params {
      guard let value = flags[p.name] else {
        if p.required { throw UsageError(description: "Missing \(p.flag). Example: \(command.example)") }; continue
      }
      guard p.accepts(value) else { throw UsageError(description: "Invalid \(p.flag). Valid values: \(p.validValues)") }
    }
    return Invocation(action: command.action, params: flags, json: json, dataDirectory: directory, readsStandardInput: readsStandardInput)
  }
  private static func usage(_ p: ControlParam) -> String {
    var line = "  \(p.flag)\(p.kind == "boolean" ? "" : " <value>")\(p.required ? " required" : " optional")\(p.positional ? " or positional" : "")"
    if !p.choices.isEmpty { line += "; " + p.choices.joined(separator: "|") }
    else if p.range != nil { line += "; " + p.validValues }
    if !p.help.isEmpty { line += ". " + p.help }
    return line
  }
  public static func help() -> String {
    "Usage: videoprompter <command> [options]\nOptions: --json --show (script open/present only) --data-directory <dir> --help\nFlags can be written --text-size or --textSize, with a space or =. Use --text - for stdin; --text=- is a literal dash. Text, including stdin, must fit in a 64 KB JSON request; use script import for larger files.\nExit: 0 success, 1 action/connection error, 2 usage error.\n" + ControlProtocol.commands.map { "\n\($0.words.joined(separator: " ")): \($0.summary)\n  \($0.example)\n" + $0.params.map(usage).joined(separator: "\n") }.joined(separator: "\n") + "\nmcp-manifest: print MCP tools JSON from this command table.\n  videoprompter mcp-manifest\n"
  }
  /// Report and change nothing.
  static let readOnly: Set<String> = ["status", "script_list", "script_read", "script_trash", "folder_list", "settings_get", "preset_list", "camera_list", "microphone_list"]
  /// Writes that only add (a script, folder, preset or take) or pause, resume, select or close without losing
  /// anything. Every other write may overwrite or discard existing state (text, tags, settings, reading position,
  /// a file, another caller's take), so it is marked destructive, the safer value.
  static let nonDestructiveWrites: Set<String> = ["script_create", "script_import", "script_duplicate", "script_restore", "folder_create", "preset_save", "record_start", "script_open", "pause", "resume", "presenter_close"]
  /// Repeating the call may act again. A requestId makes create, import, duplicate, folder create, preset save,
  /// passage steps and record start safe to retry, but the hint describes a call without one.
  static let notIdempotent: Set<String> = ["script_create", "script_import", "script_duplicate", "folder_create", "preset_save", "next_passage", "previous_passage", "record_start", "record_stop", "ipad_send", "ipad"]
  /// May reach another device or the network: the iPad link; speech assets macOS or the recogniser can download
  /// when Voice starts or its language or engine changes; and library or file writes, which iCloud Drive syncs when
  /// the library (or an export path) is kept there.
  static let openWorld: Set<String> = ["settings_set", "set_mode", "preset_apply", "preset_save", "present", "resume",
    "script_create", "script_import", "script_rename", "script_tag", "script_move", "script_duplicate", "script_export",
    "script_delete", "script_restore", "folder_create", "folder_rename"]
  /// MCP title and annotations per tool, kept beside the legacy tool list so its entries stay unchanged.
  public static func about(_ command: ControlCommand) -> [String: Any] {
    let title = command.words.joined(separator: " ").replacingOccurrences(of: "-", with: " ")
    let readOnly = readOnly.contains(command.action)
    return ["title": (title.prefix(1).uppercased() + title.dropFirst()).replacingOccurrences(of: "Ipad", with: "iPad"),
            "annotations": ["readOnlyHint": readOnly, "destructiveHint": !readOnly && !nonDestructiveWrites.contains(command.action),
                            "idempotentHint": !notIdempotent.contains(command.action),
                            "openWorldHint": command.action.hasPrefix("ipad") || openWorld.contains(command.action)]]
  }
  public static func manifest(version: String = "dev") -> [String: Any] {
    ["serverInfo": ["name": "videoprompter", "version": version],
     "about": Dictionary(uniqueKeysWithValues: ControlProtocol.commands.map { ($0.action, about($0)) }),
     "tools": ControlProtocol.commands.map { command -> [String: Any] in
      var properties: [String: Any] = [:]
      for p in command.params {
        let type = p.kind == "integer" ? "integer" : p.kind == "number" ? "number" : p.kind == "boolean" ? "boolean" : "string"
        var spec: [String: Any] = ["type": type, "description": p.help.isEmpty ? p.name : p.help]
        if !p.choices.isEmpty { spec["enum"] = p.kind == "integer" ? p.choices.compactMap(Int.init) as Any : p.choices }
        if let range = p.range {
          spec["minimum"] = p.kind == "integer" ? Int(range.lowerBound) as Any : range.lowerBound
          spec["maximum"] = p.kind == "integer" ? Int(range.upperBound) as Any : range.upperBound
        }
        properties[p.name] = spec
      }
      return ["name": command.action, "description": command.summary, "command": command.words, "inputSchema": ["type": "object", "properties": properties, "required": command.params.filter(\.required).map(\.name), "additionalProperties": false]]
    }]
  }
}
