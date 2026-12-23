import ServiceRadarCore
import Testing

/// Plays the scenarios both apps share. The Android app plays the same files.
@MainActor @Suite struct ScenarioTests {
    @Test(arguments: try Scenario.listed())
    func appAnswersAsTheScenarioSays(name: String) async throws {
        let phone = ScenarioPhone()
        for (number, step) in try Scenario(name).steps.enumerated() {
            switch step {
            case .answers(let answers): phone.server.change(answers)
            case .action(let action, let parameters): try await phone.perform(action, parameters)
            case .expect(let expected):
                // Read also when it is not expected, so that the next step starts from here.
                let sent = try phone.value(of: "sent")
                for (key, value) in expected {
                    let actual = key == "sent" ? sent : try phone.value(of: key)
                    let isExpected =
                        switch key {
                        case "sent": hasSameItems(actual, value)
                        case "stills": hasStills(actual, value)
                        default: actual == value
                        }
                    #expect(isExpected, "\(name), step \(number): \(key) is \(actual), not \(value)")
                }
            }
            #expect(phone.server.problems == [], "\(name), step \(number)")
        }
    }

    /// The older scenarios do not name the age of a still.
    private func hasStills(_ actual: JSONValue, _ expected: JSONValue) -> Bool {
        guard case .object(let stills) = actual, case .object(let wanted) = expected, stills.count == wanted.count
        else { return false }
        return wanted.allSatisfy { title, value in
            guard case .object(let still)? = stills[title], case .object(let fields) = value else { return false }
            return still.filter { $0.key != "age" || fields["age"] != nil } == fields
        }
    }

    /// Compares two lists without their order.
    private func hasSameItems(_ actual: JSONValue, _ expected: JSONValue) -> Bool {
        guard case .array(var left) = actual, case .array(let items) = expected else { return false }
        for item in items {
            guard let index = left.firstIndex(of: item) else { return false }
            left.remove(at: index)
        }
        return left.isEmpty
    }
}
