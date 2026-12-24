import Foundation
import ServiceRadarDashboards
import Testing

@Suite struct ChoicesTests {
    private func variable(_ type: String, _ options: String, _ value: String) throws -> DashboardVariable {
        let text = #"{"name":"region","label":"Region","type":"\#(type)","options":\#(options),"default":"\#(value)"}"#
        return try JSONDecoder().decode(DashboardVariable.self, from: Data(text.utf8))
    }

    @Test func theUserCanGoBackToAnEmptyDefault() throws {
        let choices = try variable("string", #"["east","west"]"#, "").choices
        #expect(choices.map(DashboardVariable.label(ofChoice:)) == ["All", "east", "west"])
        #expect(choices.first == "")
        #expect(try variable("string", #"["east"]"#, "east").choices == ["east"])
    }

    @Test func onlyATruthValueHasChoicesWithoutOptions() throws {
        #expect(try variable("boolean", "[]", "true").choices == ["true", "false"])
        #expect(try variable("string", "[]", "").choices.isEmpty)
    }

    @Test func aTruthValueWithAnEmptyDefaultCanGoBackToAll() throws {
        let choices = try variable("boolean", "[]", "").choices
        #expect(choices.map(DashboardVariable.label(ofChoice:)) == ["All", "true", "false"])
    }
}
