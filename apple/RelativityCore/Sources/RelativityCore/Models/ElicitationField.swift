import Foundation

public struct ElicitationField: Identifiable {
  public struct Choice: Identifiable {
    public var id: String { value }
    public let value: String
    public let title: String
    public let detail: String?
  }

  public let id: String
  public let title: String
  public let detail: String?
  public let multiple: Bool
  public let choices: [Choice]

  public static func fields(_ schema: JSONValue) -> [Self] {
    let fields = schema["properties"]?.objectValue ?? [:]
    return fields.keys.sorted { $0.localizedStandardCompare($1) == .orderedAscending }.map { key in
      let field = fields[key] ?? .null
      let multiple = field["type"]?.stringValue == "array"
      let item = multiple ? (field["items"] ?? .null) : field
      var options =
        item["oneOf"]?.arrayValue ?? item["anyOf"]?.arrayValue ?? item["enum"]?.arrayValue ?? []
      if field["type"]?.stringValue == "boolean" { options = [.string("true"), .string("false")] }
      let choices = options.compactMap { option -> Choice? in
        guard let value = option["const"]?.stringValue ?? option.stringValue else { return nil }
        return Choice(
          value: value, title: option["title"]?.stringValue ?? value,
          detail: option["description"]?.stringValue)
      }
      return Self(
        id: key, title: field["title"]?.stringValue ?? key,
        detail: field["description"]?.stringValue, multiple: multiple, choices: choices)
    }
  }
}
