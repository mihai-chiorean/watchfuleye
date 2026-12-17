import Foundation
import Testing

@testable import DetectorCore

private let defaultLabels = [
    "covered_motorcycle", "uncovered_motorcycle", "garbage_bin", "person", "bicycle",
    "car", "fire_hydrant", "truck", "bus", "dog", "cat",
]

// The first classes of COCO-80, padded to 80 lines.
private let cocoLabels: [String] =
    ["person", "bicycle", "car", "motorcycle", "airplane", "bus", "train", "truck"]
    + (8..<80).map { "coco_\($0)" }

@Test(arguments: [
    // (CLASS_PERSON, labels, expected id)
    (nil, nil, 3),  // nothing configured: the id the detector always used
    (nil, defaultLabels, 3),  // the shipped label file resolves to the same id
    (nil, cocoLabels, 0),  // a COCO label file needs no setting
    ("", nil, 3),  // compose passes an empty value for "unset"
    ("person", defaultLabels, 3),
    ("person", cocoLabels, 0),
    ("0", nil, 0),  // COCO by id, no label file
    (" 0 ", cocoLabels, 0),
    ("10", defaultLabels, 10),
    ("dog", defaultLabels, 9),
] as [(String?, [String]?, Int)])
func classMappingResolvesPerson(value: String?, labels: [String]?, expected: Int) throws {
    var environment: [String: String] = [:]
    if let value { environment["CLASS_PERSON"] = value }
    #expect(try DetectorClassMapping(environment: environment, labels: labels).person == expected)
}

@Test(arguments: [
    // (CLASS_PERSON, labels, substring of the error)
    ("pedestrian", defaultLabels, "CLASS_PERSON=pedestrian: no such name in the label file"),
    ("Person", defaultLabels, "CLASS_PERSON=Person: no such name"),
    ("person", nil, "CLASS_PERSON=person: a label name needs a label file"),
    ("11", defaultLabels, "CLASS_PERSON=11: class id out of range, the label file has 11 classes (0-10)"),
    ("80", cocoLabels, "80 classes (0-79)"),
    ("-1", nil, "CLASS_PERSON=-1: a class id cannot be negative"),
    ("person", ["person", "car", "person"], "this name at class ids 0 and 2"),
    (nil, ["bike", "car"], "CLASS_PERSON default \"person\": no such name"),
] as [(String?, [String]?, String)])
func classMappingRejectsInvalidPerson(value: String?, labels: [String]?, message: String) {
    var environment: [String: String] = [:]
    if let value { environment["CLASS_PERSON"] = value }
    do {
        let mapping = try DetectorClassMapping(environment: environment, labels: labels)
        Issue.record("resolved to \(mapping.person); expected an error containing \(message)")
    } catch let error as ClassMappingError {
        #expect(error.description.contains(message), "\(error.description)")
    } catch {
        Issue.record("unexpected error type: \(error)")
    }
}

@Test
func classLabelsParseKeepsLineNumbersAsIds() {
    #expect(ClassLabels.parse("a\nb\nc\n") == ["a", "b", "c"])
    // CRLF, surrounding spaces and trailing blank lines do not add or shift ids.
    #expect(ClassLabels.parse("a\r\n b \r\n\r\n\r\n") == ["a", "b"])
    // A blank line in the middle still occupies its id.
    #expect(ClassLabels.parse("a\n\nc") == ["a", "", "c"])
    #expect(ClassLabels.parse("\n\n").isEmpty)
}

@Test
func classLabelsLoadFromFile() throws {
    let dir = FileManager.default.temporaryDirectory
        .appendingPathComponent("class-labels-\(UUID().uuidString)")
    try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: dir) }
    let coco = dir.appendingPathComponent("coco.txt").path
    try cocoLabels.joined(separator: "\n").appending("\n").write(
        toFile: coco, atomically: true, encoding: .utf8)
    let empty = dir.appendingPathComponent("empty.txt").path
    try "\n".write(toFile: empty, atomically: true, encoding: .utf8)
    let missing = dir.appendingPathComponent("missing.txt").path

    // LABELS_PATH wins over the default path.
    let loaded = try ClassLabels.load(environment: ["LABELS_PATH": coco], defaultPath: missing)
    #expect(loaded == cocoLabels)
    #expect(try DetectorClassMapping(environment: [:], labels: loaded).person == 0)
    // Unset: the default path, and no labels when that file does not exist.
    #expect(try ClassLabels.load(environment: [:], defaultPath: coco) == cocoLabels)
    #expect(try ClassLabels.load(environment: [:], defaultPath: missing) == nil)
    // An explicit path that cannot be read, or an empty file, is an error.
    #expect(throws: ClassMappingError.self) {
        try ClassLabels.load(environment: ["LABELS_PATH": missing], defaultPath: coco)
    }
    #expect(throws: ClassMappingError.self) {
        try ClassLabels.load(environment: ["LABELS_PATH": empty], defaultPath: missing)
    }
}
