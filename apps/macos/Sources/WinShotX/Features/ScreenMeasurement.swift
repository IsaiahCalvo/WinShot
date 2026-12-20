import Foundation

struct ScreenMeasurement {
    let width: Int
    let height: Int

    var readout: String {
        let diagonal = hypot(Double(width), Double(height))
        return "\(width) × \(height) px · diagonal \(diagonal.formatted(.number.precision(.fractionLength(0...2)))) px"
    }
}
