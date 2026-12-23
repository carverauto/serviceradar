import Foundation
import ServiceRadarAppModel
import ServiceRadarCore

/// Why a scenario cannot be played.
struct ScenarioError: Error, CustomStringConvertible {
    let description: String
    init(_ description: String) { self.description = description }
}

/// A file of `contracts/mobile/scenarios`. The README there describes the format.
struct Scenario {
    enum Step {
        case answers([String: JSONValue])
        case action(String, [String: JSONValue])
        case expect([String: JSONValue])
    }

    let steps: [Step]

    /// The scenarios of every feature this app has, also of the unreleased ones.
    static func listed() throws -> [String] {
        let list = try object(try json(URL(filePath: try variable("FEATURES"))))
        let features = try array(list["features"]).map(object).filter {
            Feature(rawValue: try text($0["id"])) != nil
        }
        let names = try features.flatMap { try array($0["scenarios"]).map(text) }
        guard !names.isEmpty else { throw ScenarioError("the features of this app name no scenario") }
        return Set(names).sorted()
    }

    init(_ name: String) throws {
        let file = try object(try json(try contract("scenarios/" + name)))
        let before = try file["after"].map { try Scenario(text($0)).steps } ?? []
        steps = before + (try array(file["steps"]).map { try Self.step(try object($0)) })
    }

    private static func step(_ fields: [String: JSONValue]) throws -> Step {
        if fields.count == 1, let answers = fields["answers"] { return .answers(try object(answers)) }
        if fields.count == 1, let expected = fields["expect"] { return .expect(try object(expected)) }
        guard let action = fields["do"] else { throw ScenarioError("unknown step \(fields.keys.sorted())") }
        return .action(try text(action), fields.filter { $0.key != "do" })
    }
}

/// A file of `contracts/mobile`.
func contract(_ path: String) throws -> URL {
    URL(filePath: try variable("CONTRACTS_BUILD_FILE")).deletingLastPathComponent().appending(path: path)
}

func json(_ file: URL) throws -> JSONValue { try JSONDecoder().decode(JSONValue.self, from: Data(contentsOf: file)) }

func object(_ value: JSONValue?) throws -> [String: JSONValue] {
    guard case .object(let fields) = value else { throw ScenarioError("not an object: \(String(describing: value))") }
    return fields
}

func array(_ value: JSONValue?) throws -> [JSONValue] {
    guard case .array(let items) = value else { throw ScenarioError("not a list: \(String(describing: value))") }
    return items
}

func text(_ value: JSONValue?) throws -> String {
    guard case .string(let text) = value else { throw ScenarioError("not a text: \(String(describing: value))") }
    return text
}

private func variable(_ name: String) throws -> String {
    guard let value = ProcessInfo.processInfo.environment[name] else { throw ScenarioError("\(name) is not set") }
    return value
}
