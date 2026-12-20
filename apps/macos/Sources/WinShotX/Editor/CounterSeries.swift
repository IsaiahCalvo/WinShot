import Foundation

enum CounterFormat: String, CaseIterable {
    case numeric = "1, 2, 3"
    case uppercase = "A, B, C"
    case lowercase = "a, b, c"

    init(mark: Mark) {
        self = (mark.fields["macCounterFormat"] as? String).flatMap(Self.init(rawValue:))
            ?? (mark.fields["macLetters"] as? Bool == true ? .uppercase : .numeric)
    }

    func label(_ number: Int) -> String {
        guard self != .numeric else { return String(number) }
        let letters = EditorGeometry.stepLabel(number, letters: true)
        return self == .lowercase ? letters.lowercased() : letters
    }
}

struct CounterSeries {
    var id = "series-" + UUID().uuidString.lowercased()
    var start = 1
    var format = CounterFormat.numeric

    static func matches(_ mark: Mark, id: String) -> Bool {
        mark.kind == "step" && mark.fields["seriesId"] as? String == id
    }

    static func existing(in marks: [Mark]) -> [CounterSeries] {
        var seen = Set<String>()
        return ordered(marks).compactMap { index in
            let mark = marks[index]
            guard let id = mark.fields["seriesId"] as? String, !id.isEmpty, seen.insert(id).inserted else { return nil }
            let start = Int(mark.number("seriesStart", default: mark.number("number", default: 1)))
            return CounterSeries(id: id, start: max(1, start), format: CounterFormat(mark: mark))
        }
    }

    static func ordered(_ marks: [Mark]) -> [Int] {
        marks.indices.filter { marks[$0].kind == "step" }.sorted {
            let left = timestamp(marks[$0])
            let right = timestamp(marks[$1])
            return left == right ? $0 < $1 : left < right
        }
    }

    private static func timestamp(_ mark: Mark) -> Int64 {
        let stamp = (mark.fields["createdAt"] as? NSNumber)?.int64Value ?? 0
        // Wave 2 used microseconds. Windows and current macOS files use milliseconds.
        return stamp >= 100_000_000_000_000 ? stamp / 1_000 : stamp
    }

    func apply(to fields: inout [String: Any], index: Int) {
        fields["seriesId"] = id
        fields["seriesStart"] = start
        fields["number"] = start + index
        fields["macCounterFormat"] = format.rawValue
        fields["macLetters"] = format != .numeric ? true : nil
    }

    func renumber(_ marks: inout [Mark]) {
        let pins = Self.ordered(marks).filter { Self.matches(marks[$0], id: id) }
        for (offset, index) in pins.enumerated() { apply(to: &marks[index].fields, index: offset) }
    }
}
