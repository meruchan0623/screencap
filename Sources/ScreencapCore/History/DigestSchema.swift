import Foundation

/// The output schemas, in the subset every protocol accepts (plan §8): an object root, every property required,
/// `additionalProperties: false`, no nulls, no length constraints (the validator enforces those), at most five levels.
/// One fixed schema per level whatever the tier: a different schema would break providers' prompt caches, so the
/// lean tier gets empty arrays by the limits in the prompt instead, and `activities` is always present.
public enum DigestSchema {
  static func string() -> JSONValue { .object([("type", .string("string"))]) }

  static func enumeration(_ values: [String]) -> JSONValue {
    .object([("type", .string("string")), ("enum", .array(values.map(JSONValue.string)))])
  }

  static func array(_ items: JSONValue) -> JSONValue { .object([("type", .string("array")), ("items", items)]) }

  static func object(_ properties: [(String, JSONValue)]) -> JSONValue {
    .object([
      ("type", .string("object")),
      ("properties", .object(properties)),
      ("required", .array(properties.map { .string($0.0) })),
      ("additionalProperties", .bool(false)),
    ])
  }

  static let threadStates = ["done", "ongoing", "blocked", "glance"]
  static let outcomeKinds = ["decision", "result", "blocker", "resolved"]
  static let artifactKinds = ["file", "doc", "repo", "ticket", "symbol", "command", "error"]
  static let confidences = ["high", "medium", "low"]

  static let hourSchema = LLMSchema(
    name: "hour_digest",
    json: object([
      (
        "hour",
        object([
          ("title", string()),
          ("summary", string()),
          (
            "threads",
            array(
              object([
                ("ref", string()), ("label", string()), ("did", string()), ("state", enumeration(threadStates)),
                ("left_off", string()),
              ]))
          ),
          ("outcomes", array(object([("kind", enumeration(outcomeKinds)), ("text", string())]))),
          ("open", array(string())),
        ])
      ),
      (
        "leaves",
        array(
          object([
            ("id", string()),
            ("title", string()),
            ("summary", string()),
            (
              "threads",
              array(object([("ref", string()), ("segments", array(string())), ("did", string()), ("left_off", string())]))
            ),
            ("artifacts", array(object([("kind", enumeration(artifactKinds)), ("name", string())]))),
            ("people", array(string())),
            ("activities", array(object([("ref", string()), ("title", string()), ("caption", string())]))),
          ]))
      ),
      ("confidence", enumeration(confidences)),
    ]))

  /// The hour schema. The tier is accepted for symmetry and ignored: the schema is fixed per level.
  public static func hour(tier: DigestTier) -> LLMSchema { hourSchema }

  public static let day = LLMSchema(
    name: "day_digest",
    json: object([
      ("headline", string()),
      ("summary", string()),
      ("threads", array(object([("label", string()), ("arc", string()), ("outcome", string())]))),
      ("open_loops", array(string())),
    ]))
}
