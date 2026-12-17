import Foundation

/// Class roles. The detector gives meaning to one of the model's class ids,
/// the person class, and which id that is depends on the model:
///
///     CLASS_PERSON   the person class: a class id, or a label name
///     LABELS_PATH    the model's label file (one name per line, in class-id
///                    order); default /app/labels.txt when that file exists
///
/// Unset, `CLASS_PERSON` is the label `person` when a label file is loaded and
/// id 3 (the default 11-class label set) otherwise. A value that does not
/// resolve is a startup error rather than a metric counting the wrong class.
public struct DetectorClassMapping: Sendable, Equatable {
    public static let defaultLabelsPath = "/app/labels.txt"

    public let person: Int

    public init(environment: [String: String], labels: [String]?) throws {
        person = try ClassLabels.resolve(
            variable: "CLASS_PERSON",
            value: environment["CLASS_PERSON"],
            defaultName: "person",
            legacyID: 3,
            labels: labels
        )
    }
}

public struct ClassMappingError: Error, Sendable, Equatable, CustomStringConvertible {
    public let description: String

    public init(_ description: String) {
        self.description = description
    }
}

public enum ClassLabels {
    /// Reads the label file named by `LABELS_PATH`, or `defaultPath` when the
    /// variable is unset. An explicit path must be readable; a missing default
    /// file means "no labels" (nil), so class ids are then the only option.
    public static func load(
        environment: [String: String],
        defaultPath: String = DetectorClassMapping.defaultLabelsPath
    ) throws -> [String]? {
        let explicit = (environment["LABELS_PATH"] ?? "").trimmingCharacters(in: .whitespaces)
        let path = explicit.isEmpty ? defaultPath : explicit
        guard let data = FileManager.default.contents(atPath: path) else {
            if explicit.isEmpty { return nil }
            throw ClassMappingError("LABELS_PATH=\(path): cannot read the label file")
        }
        let labels = parse(String(decoding: data, as: UTF8.self))
        guard !labels.isEmpty else {
            throw ClassMappingError("label file \(path) contains no labels")
        }
        return labels
    }

    /// One class name per line, line N-1 naming class id N. Blank lines keep
    /// their id, as they do in nvinfer; only trailing ones are dropped.
    public static func parse(_ contents: String) -> [String] {
        // isNewline, not "\n": CRLF is a single Character in Swift.
        var labels = contents.split(omittingEmptySubsequences: false, whereSeparator: \.isNewline)
            .map { $0.trimmingCharacters(in: .whitespaces) }
        while labels.last == "" { labels.removeLast() }
        return labels
    }

    /// Resolves one role value to a class id. A nil or empty value takes the
    /// default: `defaultName` when labels are loaded, `legacyID` otherwise.
    public static func resolve(
        variable: String,
        value: String?,
        defaultName: String,
        legacyID: Int,
        labels: [String]?
    ) throws -> Int {
        var raw = (value ?? "").trimmingCharacters(in: .whitespaces)
        var source = "\(variable)=\(raw)"
        if raw.isEmpty {
            guard labels != nil else { return legacyID }
            raw = defaultName
            source = "\(variable) default \"\(raw)\""
        }
        if let id = Int(raw) {
            guard id >= 0 else {
                throw ClassMappingError("\(source): a class id cannot be negative")
            }
            if let labels, id >= labels.count {
                throw ClassMappingError(
                    "\(source): class id out of range, the label file has \(labels.count) classes (0-\(labels.count - 1))"
                )
            }
            return id
        }
        guard let labels else {
            throw ClassMappingError(
                "\(source): a label name needs a label file; set LABELS_PATH or use a class id"
            )
        }
        let matches = labels.indices.filter { labels[$0] == raw }
        guard let id = matches.first else {
            throw ClassMappingError(
                "\(source): no such name in the label file; set \(variable) to a label name or a class id"
            )
        }
        guard matches.count == 1 else {
            throw ClassMappingError(
                "\(source): the label file has this name at class ids \(matches[0]) and \(matches[1]); use a class id"
            )
        }
        return id
    }
}
