import Foundation
import Testing
@testable import TowerCore

private func scratch() throws -> String {
    let dir = FileManager.default.temporaryDirectory.appending(path: "tower-action-log-\(UUID().uuidString)").path
    try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
    return dir
}

private func lines(_ path: String) -> [String] {
    ((try? String(contentsOfFile: path, encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
}

@Test func anActionIsOneAppendedLineOfTimeScreenAndAction() throws {
    let file = try scratch() + "/not/made/yet/v1.log"
    recordAction(.boardOpened, at: Date(timeIntervalSince1970: 0), to: .file(file))
    recordAction(.terminalFocused, at: Date(timeIntervalSince1970: 61), to: .file(file))
    #expect(lines(file) == ["1970-01-01T00:00:00Z\tboard\topen", "1970-01-01T00:01:01Z\tterminal\tfocus"])
}

@Test func everyActionLineHoldsOnlyNamesFromTheFixedLists() throws {
    let file = try scratch() + "/v1.log"
    for event in ActionEvent.allCases { recordAction(event, at: Date(timeIntervalSince1970: 0), to: .file(file)) }
    let screens = Set(ActionScreen.allCases.map(\.rawValue)), actions = Set(ActionName.allCases.map(\.rawValue))
    let written = lines(file).map { $0.split(separator: "\t", omittingEmptySubsequences: false).map(String.init) }
    #expect(written.count == ActionEvent.allCases.count)
    for fields in written {
        #expect(fields.count == 3)
        #expect(fields[0] == "1970-01-01T00:00:00Z")
        #expect(screens.contains(fields[1]) && actions.contains(fields[2]))
    }
    #expect(Set(written) .count == written.count, "two events never share a screen and action")
}

@Test func theTestInstanceWritesItsActionsToTheDryRunFileNotTheHome() throws {
    let dir = try scratch()
    let place = actionLogPlace(["HOME": dir, "TOWER_DRY_RUN": dir + "/dry.log"])
    #expect(place == .dryRun(dir + "/dry.log"))
    recordAction(.diffOpened, at: Date(timeIntervalSince1970: 0), to: place)
    #expect(lines(dir + "/dry.log") == ["action-log: 1970-01-01T00:00:00Z\tdiff\topen"])
    #expect(!FileManager.default.fileExists(atPath: dir + "/Library"))

    #expect(actionLogPlace(["HOME": dir]) == .file(dir + "/Library/Application Support/ControlTower/actions/v1.log"))
}

@Test func aLogThatCannotBeWrittenIsLeftWithoutAnError() throws {
    let dir = try scratch()
    try "".write(toFile: dir + "/blocker", atomically: true, encoding: .utf8)
    recordAction(.boardOpened, to: .file(dir + "/blocker/v1.log"))
    #expect(!FileManager.default.fileExists(atPath: dir + "/blocker/v1.log"))
}
