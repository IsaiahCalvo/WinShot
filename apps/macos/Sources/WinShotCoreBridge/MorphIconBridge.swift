import Foundation
import WinShotCore

/// Reusable flat buffers for zero-allocation per-frame evaluation of Rust MorphIcons.
public struct RustMorphBuffers {
    public var pointsXY: [Float] = []
    public var strokeCounts: [UInt32] = []
    public var strokeClosed: [UInt8] = []
    public var strokeAlphas: [Float] = []
    public internal(set) var activeStrokeCount: Int = 0
    public internal(set) var samplesPerStroke: Int = 24

    public init(initialStrokeCapacity: Int = 0, samplesPerStroke: Int = 24) {
        self.samplesPerStroke = max(2, samplesPerStroke)
        if initialStrokeCapacity > 0 {
            ensureCapacity(strokes: initialStrokeCapacity, samplesPerStroke: self.samplesPerStroke)
        }
    }

    public mutating func ensureCapacity(strokes: Int, samplesPerStroke: Int) {
        self.samplesPerStroke = samplesPerStroke
        let neededPoints = max(0, strokes) * samplesPerStroke * 2
        if pointsXY.count < neededPoints {
            pointsXY = Array(repeating: 0, count: neededPoints)
        }
        if strokeCounts.count < strokes {
            strokeCounts = Array(repeating: 0, count: strokes)
        }
        if strokeClosed.count < strokes {
            strokeClosed = Array(repeating: 0, count: strokes)
        }
        if strokeAlphas.count < strokes {
            strokeAlphas = Array(repeating: 0, count: strokes)
        }
    }
}

/// Safe Swift wrapper around the stateful Rust `WinshotMorphAnimation` handle.
public final class RustMorphAnimation {
    public enum StepResult: Equatable {
        case moving
        case settled
        case invalid
    }

    private let handle: OpaquePointer
    public let samplesPerStroke: Int
    public private(set) var strokeCount: Int

    public init?(fromSVG: String, toSVG: String, samplesPerStroke: UInt32 = 24, reducedMotion: Bool = false) {
        let resolvedSamples = samplesPerStroke == 0 ? 24 : Int(samplesPerStroke)
        guard let created = fromSVG.withCString({ fromPtr in
            toSVG.withCString { toPtr in
                winshot_morph_animation_create(fromPtr, toPtr, samplesPerStroke, reducedMotion ? 1 : 0)
            }
        }) else {
            return nil
        }
        self.handle = created
        self.samplesPerStroke = resolvedSamples
        self.strokeCount = Int(winshot_morph_animation_stroke_count(created))
    }

    deinit {
        winshot_morph_animation_destroy(handle)
    }

    @discardableResult
    public func retarget(toSVG: String) -> Bool {
        let ok = toSVG.withCString { toPtr in
            winshot_morph_animation_retarget(handle, toPtr) == Int32(WINSHOT_OK.rawValue)
        }
        if ok {
            strokeCount = Int(winshot_morph_animation_stroke_count(handle))
        }
        return ok
    }

    public func step(dtSeconds: Float) -> StepResult {
        switch winshot_morph_animation_step(handle, dtSeconds) {
        case 0: return .moving
        case 1: return .settled
        default: return .invalid
        }
    }

    /// Evaluates the current animation frame directly into `buffers` without allocating
    /// once `buffers` has enough capacity for `strokeCount`.
    @discardableResult
    public func eval(into buffers: inout RustMorphBuffers) -> Bool {
        let count = strokeCount
        buffers.ensureCapacity(strokes: count, samplesPerStroke: samplesPerStroke)
        buffers.activeStrokeCount = count
        if count == 0 {
            return winshot_morph_animation_eval(handle, nil, 0, nil, nil, nil, 0) == Int32(WINSHOT_OK.rawValue)
        }
        let pointsCap = buffers.pointsXY.count
        let strokeCap = buffers.strokeCounts.count
        return buffers.pointsXY.withUnsafeMutableBufferPointer { pts in
            buffers.strokeCounts.withUnsafeMutableBufferPointer { counts in
                buffers.strokeClosed.withUnsafeMutableBufferPointer { closed in
                    buffers.strokeAlphas.withUnsafeMutableBufferPointer { alphas in
                        winshot_morph_animation_eval(
                            handle,
                            pts.baseAddress,
                            pointsCap,
                            counts.baseAddress,
                            closed.baseAddress,
                            alphas.baseAddress,
                            strokeCap
                        ) == Int32(WINSHOT_OK.rawValue)
                    }
                }
            }
        }
    }
}

/// Stateless morph plan wrapper for direct progress evaluation.
public final class RustMorphPlan {
    private let handle: OpaquePointer
    public let samplesPerStroke: Int
    public let strokeCount: Int

    public init?(fromSVG: String, toSVG: String, samplesPerStroke: UInt32 = 24) {
        let resolvedSamples = samplesPerStroke == 0 ? 24 : Int(samplesPerStroke)
        guard let created = fromSVG.withCString({ fromPtr in
            toSVG.withCString { toPtr in
                winshot_morph_plan_create(fromPtr, toPtr, samplesPerStroke)
            }
        }) else {
            return nil
        }
        self.handle = created
        self.samplesPerStroke = resolvedSamples
        self.strokeCount = Int(winshot_morph_plan_stroke_count(created))
    }

    deinit {
        winshot_morph_plan_destroy(handle)
    }

    @discardableResult
    public func eval(progress: Float, into buffers: inout RustMorphBuffers) -> Bool {
        let count = strokeCount
        buffers.ensureCapacity(strokes: count, samplesPerStroke: samplesPerStroke)
        buffers.activeStrokeCount = count
        if count == 0 {
            return winshot_morph_plan_eval(handle, progress, nil, 0, nil, nil, nil, 0) == Int32(WINSHOT_OK.rawValue)
        }
        let pointsCap = buffers.pointsXY.count
        let strokeCap = buffers.strokeCounts.count
        return buffers.pointsXY.withUnsafeMutableBufferPointer { pts in
            buffers.strokeCounts.withUnsafeMutableBufferPointer { counts in
                buffers.strokeClosed.withUnsafeMutableBufferPointer { closed in
                    buffers.strokeAlphas.withUnsafeMutableBufferPointer { alphas in
                        winshot_morph_plan_eval(
                            handle,
                            progress,
                            pts.baseAddress,
                            pointsCap,
                            counts.baseAddress,
                            closed.baseAddress,
                            alphas.baseAddress,
                            strokeCap
                        ) == Int32(WINSHOT_OK.rawValue)
                    }
                }
            }
        }
    }
}
