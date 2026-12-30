import Foundation
import Accelerate
import os

// MARK: - Low-Overhead Heap-Pinned Unfair Lock

/// Zero-ObjC-overhead wrapper around `os_unfair_lock` (~6-8 ns uncontended on Apple Silicon).
final class UnfairLock: @unchecked Sendable {
    private let ptr: UnsafeMutablePointer<os_unfair_lock_s>

    init() {
        ptr = .allocate(capacity: 1)
        ptr.initialize(to: os_unfair_lock_s())
    }

    deinit {
        ptr.deinitialize(count: 1)
        ptr.deallocate()
    }

    @inline(__always)
    func lock() {
        os_unfair_lock_lock(ptr)
    }

    @inline(__always)
    func unlock() {
        os_unfair_lock_unlock(ptr)
    }
}

// MARK: - Equalizer Presets

enum EQPreset: String, CaseIterable, Identifiable {
    case flat = "Flat"
    case bassBoost = "Bass Boost"
    case vocal = "Vocal / YouTube"
    case warm = "Warm"
    case electronic = "Electronic"
    case acoustic = "Acoustic"
    case lateNight = "Late Night"
    case custom = "Custom"

    var id: String { rawValue }

    /// Migrates legacy Russian raw values saved in older versions.
    init?(savedRawValue: String) {
        if let exact = EQPreset(rawValue: savedRawValue) {
            self = exact
            return
        }
        switch savedRawValue {
        case "Ровный": self = .flat
        case "Бас+": self = .bassBoost
        case "Вокал / YouTube": self = .vocal
        case "Тёплый": self = .warm
        case "Электроника": self = .electronic
        case "Акустика": self = .acoustic
        case "Ночной": self = .lateNight
        case "Свой": self = .custom
        default: return nil
        }
    }

    /// 10-band gains in dB for [32, 64, 125, 250, 500, 1k, 2k, 4k, 8k, 16k] Hz
    var gains: [Double]? {
        switch self {
        case .flat:       return [0, 0, 0, 0, 0, 0, 0, 0, 0, 0]
        case .bassBoost:  return [6.0, 5.2, 3.2, 1.0, 0.0, 0.0, 0.8, 1.4, 1.0, 0.5]
        case .vocal:      return [-2.5, -1.5, 0.0, 1.5, 3.2, 3.8, 2.8, 1.2, 0.0, -1.0]
        case .warm:       return [3.2, 2.6, 1.6, 0.8, 0.0, -0.5, -1.0, -0.6, 0.4, 1.0]
        case .electronic: return [5.0, 4.0, 1.5, 0.0, -1.5, 1.0, 2.2, 3.5, 4.0, 2.8]
        case .acoustic:   return [2.0, 1.5, 1.0, 0.5, 1.5, 1.2, 2.0, 2.5, 2.0, 1.5]
        case .lateNight:  return [-4.5, -3.0, -1.0, 1.0, 2.2, 2.4, 1.5, 0.5, -1.0, -2.0]
        case .custom:     return nil
        }
    }

    static var selectablePresets: [EQPreset] {
        [.flat, .bassBoost, .vocal, .warm, .electronic, .acoustic, .lateNight]
    }
}

// MARK: - Real-Time 10-Band Stereo Biquad Equalizer (NEON SIMD2<Double>)

/// Hardware-vectorized (ARM64 NEON `SIMD2<Double>` stereo pairs, 64-bit precision for clean 32 Hz bass)
/// 10-band graphic EQ. Runs band-major over ONLY active (non-zero gain) bands with zero heap allocations,
/// skips soft-clipping when peak <= 0.90, and skips VU meter math when the popover is hidden.
final class Equalizer10Band: @unchecked Sendable {
    static let bandFrequencies: [Double] = [32, 64, 125, 250, 500, 1000, 2000, 4000, 8000, 16000]
    static let bandLabels: [String] = ["32", "64", "125", "250", "500", "1k", "2k", "4k", "8k", "16k"]
    static let bandCount = 10

    private struct BiquadCoeffs {
        var b0: Double = 1.0
        var b1: Double = 0.0
        var b2: Double = 0.0
        var a1: Double = 0.0
        var a2: Double = 0.0
    }

    private struct BiquadState {
        var z1: SIMD2<Double> = .zero
        var z2: SIMD2<Double> = .zero
    }

    private let lock = UnfairLock()
    private var sampleRate: Double = 44100.0
    private var enabled: Bool = true
    private let gainsDB: UnsafeMutablePointer<Double>
    private let coeffs: UnsafeMutablePointer<BiquadCoeffs>
    private let states: UnsafeMutablePointer<BiquadState>
    private let activeBands: UnsafeMutablePointer<Int>
    private var activeBandCount: Int = 0

    init(sampleRate: Double = 44100.0) {
        self.sampleRate = sampleRate
        self.gainsDB = .allocate(capacity: Self.bandCount)
        self.coeffs = .allocate(capacity: Self.bandCount)
        self.states = .allocate(capacity: Self.bandCount)
        self.activeBands = .allocate(capacity: Self.bandCount)
        self.gainsDB.initialize(repeating: 0.0, count: Self.bandCount)
        self.coeffs.initialize(repeating: BiquadCoeffs(), count: Self.bandCount)
        self.states.initialize(repeating: BiquadState(), count: Self.bandCount)
        self.activeBands.initialize(repeating: 0, count: Self.bandCount)
        recomputeAllLocked(resetStates: true)
    }

    deinit {
        gainsDB.deallocate()
        coeffs.deallocate()
        states.deallocate()
        activeBands.deallocate()
    }

    func setSampleRate(_ sr: Double) {
        guard sr > 8000 else { return }
        lock.lock()
        if abs(sampleRate - sr) > 1.0 {
            sampleRate = sr
            recomputeAllLocked(resetStates: true)
        }
        lock.unlock()
    }

    func setEnabled(_ isEnabled: Bool) {
        lock.lock()
        if enabled != isEnabled {
            enabled = isEnabled
            if !isEnabled {
                resetStatesLocked()
            }
        }
        lock.unlock()
    }

    func setGains(_ newGains: [Double]) {
        guard newGains.count == Self.bandCount else { return }
        lock.lock()
        var changed = false
        for i in 0..<Self.bandCount {
            let clamped = max(-12.0, min(12.0, newGains[i]))
            if abs(gainsDB[i] - clamped) > 0.001 {
                gainsDB[i] = clamped
                changed = true
            }
        }
        if changed {
            recomputeAllLocked(resetStates: false)
        }
        lock.unlock()
    }

    func setBand(_ index: Int, gainDB: Double) {
        guard index >= 0 && index < Self.bandCount else { return }
        let clamped = max(-12.0, min(12.0, gainDB))
        lock.lock()
        if abs(gainsDB[index] - clamped) > 0.001 {
            gainsDB[index] = clamped
            coeffs[index] = Self.computeBandCoeffs(
                bandIndex: index,
                freq: Self.bandFrequencies[index],
                gainDB: clamped,
                sampleRate: sampleRate
            )
            rebuildActiveListLocked()
        }
        lock.unlock()
    }

    func resetStates() {
        lock.lock()
        resetStatesLocked()
        lock.unlock()
    }

    private func resetStatesLocked() {
        for i in 0..<Self.bandCount {
            states[i] = BiquadState()
        }
    }

    private func recomputeAllLocked(resetStates: Bool) {
        for i in 0..<Self.bandCount {
            coeffs[i] = Self.computeBandCoeffs(
                bandIndex: i,
                freq: Self.bandFrequencies[i],
                gainDB: gainsDB[i],
                sampleRate: sampleRate
            )
        }
        rebuildActiveListLocked()
        if resetStates {
            resetStatesLocked()
        }
    }

    private func rebuildActiveListLocked() {
        var n = 0
        for i in 0..<Self.bandCount {
            if abs(gainsDB[i]) >= 0.05 {
                activeBands[n] = i
                n += 1
            } else {
                states[i] = BiquadState()
            }
        }
        activeBandCount = n
    }

    private static func computeBandCoeffs(
        bandIndex: Int,
        freq: Double,
        gainDB: Double,
        sampleRate: Double
    ) -> BiquadCoeffs {
        if abs(gainDB) < 0.05 {
            return BiquadCoeffs()
        }
        let clampedFreq = min(freq, sampleRate * 0.45)
        let A = pow(10.0, gainDB / 40.0)
        let w0 = 2.0 * Double.pi * clampedFreq / sampleRate
        let cosW0 = cos(w0)
        let sinW0 = sin(w0)

        let b0, b1, b2, a0, a1, a2: Double

        if bandIndex == 0 {
            let S = 0.85
            let alpha = sinW0 / 2.0 * sqrt((A + 1.0 / A) * (1.0 / S - 1.0) + 2.0)
            let twoSqrtAAlpha = 2.0 * sqrt(A) * alpha
            b0 = A * ((A + 1.0) - (A - 1.0) * cosW0 + twoSqrtAAlpha)
            b1 = 2.0 * A * ((A - 1.0) - (A + 1.0) * cosW0)
            b2 = A * ((A + 1.0) - (A - 1.0) * cosW0 - twoSqrtAAlpha)
            a0 = (A + 1.0) + (A - 1.0) * cosW0 + twoSqrtAAlpha
            a1 = -2.0 * ((A - 1.0) + (A + 1.0) * cosW0)
            a2 = (A + 1.0) + (A - 1.0) * cosW0 - twoSqrtAAlpha
        } else if bandIndex == Self.bandCount - 1 {
            let S = 0.85
            let alpha = sinW0 / 2.0 * sqrt((A + 1.0 / A) * (1.0 / S - 1.0) + 2.0)
            let twoSqrtAAlpha = 2.0 * sqrt(A) * alpha
            b0 = A * ((A + 1.0) + (A - 1.0) * cosW0 + twoSqrtAAlpha)
            b1 = -2.0 * A * ((A - 1.0) + (A + 1.0) * cosW0)
            b2 = A * ((A + 1.0) + (A - 1.0) * cosW0 - twoSqrtAAlpha)
            a0 = (A + 1.0) - (A - 1.0) * cosW0 + twoSqrtAAlpha
            a1 = 2.0 * ((A - 1.0) - (A + 1.0) * cosW0)
            a2 = (A + 1.0) - (A - 1.0) * cosW0 - twoSqrtAAlpha
        } else {
            let Q = 1.41421356
            let alpha = sinW0 / (2.0 * Q)
            b0 = 1.0 + alpha * A
            b1 = -2.0 * cosW0
            b2 = 1.0 - alpha * A
            a0 = 1.0 + alpha / A
            a1 = -2.0 * cosW0
            a2 = 1.0 - alpha / A
        }

        return BiquadCoeffs(b0: b0 / a0, b1: b1 / a0, b2: b2 / a0, a1: a1 / a0, a2: a2 / a0)
    }

    /// Processes interleaved stereo Float32 samples in place using NEON `SIMD2<Double>` stereo pairs.
    /// Only computes VU meter levels when `computeMeter == true` (popover visible).
    @discardableResult
    func processInterleaved(
        _ buffer: UnsafeMutablePointer<Float>,
        frameCount: Int,
        masterGain: Float,
        computeMeter: Bool = false
    ) -> (Float, Float) {
        guard frameCount > 0 else { return (0, 0) }
        let totalSamples = frameCount * 2

        if masterGain <= 0.0001 {
            memset(buffer, 0, totalSamples * MemoryLayout<Float>.stride)
            return (0, 0)
        }

        if abs(masterGain - 1.0) > 0.0001 {
            var mg = masterGain
            vDSP_vsmul(buffer, 1, &mg, buffer, 1, vDSP_Length(totalSamples))
        }

        // Band-major NEON SIMD2<Double> loop over ONLY active non-zero bands
        lock.lock()
        if enabled && activeBandCount > 0 {
            let count = activeBandCount
            let ab = activeBands
            let cPtr = coeffs
            let sPtr = states
            for k in 0..<count {
                let b = ab[k]
                let c = cPtr[b]
                let b0 = c.b0, b1 = c.b1, b2 = c.b2, a1 = c.a1, a2 = c.a2
                var z1 = sPtr[b].z1
                var z2 = sPtr[b].z2
                for f in 0..<frameCount {
                    let idx = f &* 2
                    let x = SIMD2<Double>(Double(buffer[idx]), Double(buffer[idx &+ 1]))
                    let y = b0 * x + z1
                    z1 = b1 * x - a1 * y + z2
                    z2 = b2 * x - a2 * y
                    buffer[idx] = Float(y.x)
                    buffer[idx &+ 1] = Float(y.y)
                }
                sPtr[b].z1 = z1
                sPtr[b].z2 = z2
            }
        }
        lock.unlock()

        // Fast NEON peak check: skip soft-clipping tanh loop completely unless any sample exceeds 0.90
        var peak: Float = 0.0
        vDSP_maxmgv(buffer, 1, &peak, vDSP_Length(totalSamples))
        if peak > 0.90 {
            for i in 0..<totalSamples {
                let s = buffer[i]
                if s > 0.90 {
                    buffer[i] = 0.90 + 0.10 * tanhf((s - 0.90) * 10.0)
                } else if s < -0.90 {
                    buffer[i] = -0.90 + 0.10 * tanhf((s + 0.90) * 10.0)
                }
            }
        }

        guard computeMeter else { return (0, 0) }

        var rmsL: Float = 0.0
        var rmsR: Float = 0.0
        vDSP_rmsqv(buffer, 2, &rmsL, vDSP_Length(frameCount))
        vDSP_rmsqv(buffer.advanced(by: 1), 2, &rmsR, vDSP_Length(frameCount))
        let meterL = min(1.0, powf(rmsL * 2.4, 0.65))
        let meterR = min(1.0, powf(rmsR * 2.4, 0.65))
        return (meterL, meterR)
    }
}

// MARK: - Zero-Allocation Raw-Pointer Stereo Resampling Ring Buffer

/// High-performance stereo Float32 FIFO using raw pointers, power-of-2 bitmasking, NEON silence detection,
/// and cubic Hermite resampling with gentle adaptive drift control.
final class StereoResamplingRingBuffer: @unchecked Sendable {
    private let capacityFrames: Int
    private let mask: Int
    private let left: UnsafeMutablePointer<Float>
    private let right: UnsafeMutablePointer<Float>
    private var readPos: Int = 0
    private var writePos: Int = 0
    private var count: Int = 0
    private var fracPos: Double = 0.0
    private var inputSampleRate: Double = 48000.0
    private var totalWritten: UInt64 = 0
    private var totalRead: UInt64 = 0
    private var lastNonZeroFrame: UInt64 = 0
    private let lock = UnfairLock()

    // Last 4 samples per channel for continuous cubic Hermite interpolation across blocks
    private var histL: (Float, Float, Float, Float) = (0, 0, 0, 0)
    private var histR: (Float, Float, Float, Float) = (0, 0, 0, 0)

    init(capacityFrames: Int = 32768) {
        // Ensure power of 2 for zero-division bitmasking
        var cap = 1
        while cap < capacityFrames { cap <<= 1 }
        self.capacityFrames = cap
        self.mask = cap - 1
        self.left = .allocate(capacity: cap)
        self.right = .allocate(capacity: cap)
        self.left.initialize(repeating: 0, count: cap)
        self.right.initialize(repeating: 0, count: cap)
    }

    deinit {
        left.deallocate()
        right.deallocate()
    }

    func setInputSampleRate(_ rate: Double) {
        guard rate > 8000 else { return }
        lock.lock()
        inputSampleRate = rate
        lock.unlock()
    }

    func reset() {
        lock.lock()
        readPos = 0
        writePos = 0
        count = 0
        fracPos = 0.0
        totalWritten = 0
        totalRead = 0
        lastNonZeroFrame = 0
        histL = (0, 0, 0, 0)
        histR = (0, 0, 0, 0)
        lock.unlock()
    }

    /// Writes stereo Float32 samples into the ring buffer. Returns `true` if the block contains non-zero audio.
    @discardableResult
    func write(
        leftSrc: UnsafePointer<Float>,
        leftStride: Int,
        rightSrc: UnsafePointer<Float>,
        rightStride: Int,
        frameCount: Int
    ) -> Bool {
        guard frameCount > 0 else { return false }

        // Hardware NEON silence check (~30 ns for 512 frames)
        var maxL: Float = 0
        var maxR: Float = 0
        vDSP_maxmgv(leftSrc, vDSP_Stride(leftStride), &maxL, vDSP_Length(frameCount))
        if leftSrc != rightSrc || leftStride != rightStride {
            vDSP_maxmgv(rightSrc, vDSP_Stride(rightStride), &maxR, vDSP_Length(frameCount))
        } else {
            maxR = maxL
        }
        let nonZero = (maxL > 1e-7 || maxR > 1e-7)

        let cap = capacityFrames
        let n = min(frameCount, cap)
        let srcOffset = frameCount - n

        lock.lock()

        // Keep max backlog bounded (~220ms) so latency never drifts upwards
        let maxKeep = min(cap - n, Int(inputSampleRate * 0.22))
        if count > maxKeep && maxKeep > 0 {
            let drop = count - maxKeep
            readPos = (readPos + drop) & mask
            totalRead &+= UInt64(drop)
            count -= drop
        }

        let wp = writePos
        if !nonZero {
            // Fast zero-fill (avoids reading source twice when silent)
            let first = min(n, cap - wp)
            let second = n - first
            memset(left.advanced(by: wp), 0, first * MemoryLayout<Float>.stride)
            memset(right.advanced(by: wp), 0, first * MemoryLayout<Float>.stride)
            if second > 0 {
                memset(left, 0, second * MemoryLayout<Float>.stride)
                memset(right, 0, second * MemoryLayout<Float>.stride)
            }
        } else if leftStride == 1 && rightStride == 1 {
            // Contiguous memcpy for non-interleaved stereo
            let first = min(n, cap - wp)
            let second = n - first
            memcpy(left.advanced(by: wp), leftSrc.advanced(by: srcOffset), first * MemoryLayout<Float>.stride)
            memcpy(right.advanced(by: wp), rightSrc.advanced(by: srcOffset), first * MemoryLayout<Float>.stride)
            if second > 0 {
                memcpy(left, leftSrc.advanced(by: srcOffset + first), second * MemoryLayout<Float>.stride)
                memcpy(right, rightSrc.advanced(by: srcOffset + first), second * MemoryLayout<Float>.stride)
            }
        } else {
            // Strided interleaved stereo copy with zero modulo divisions
            let lBase = leftSrc.advanced(by: srcOffset * leftStride)
            let rBase = rightSrc.advanced(by: srcOffset * rightStride)
            let m = mask
            var dst = wp
            let lDst = left
            let rDst = right
            for i in 0..<n {
                lDst[dst] = lBase[i * leftStride]
                rDst[dst] = rBase[i * rightStride]
                dst = (dst + 1) & m
            }
        }

        writePos = (wp + n) & mask
        totalWritten &+= UInt64(n)
        if nonZero {
            lastNonZeroFrame = totalWritten
        }
        if count + n <= cap {
            count += n
        } else {
            let overflow = (count + n) - cap
            readPos = (readPos + overflow) & mask
            totalRead &+= UInt64(overflow)
            count = cap
        }

        lock.unlock()
        return nonZero
    }

    /// Reads and resamples `outFrames` stereo frames into `outInterleaved`, ADDING them scaled by `gain`.
    /// Returns `true` if real non-silent audio was mixed, `false` if buffer is dry or pure digital silence.
    @discardableResult
    func mixInto(
        _ outInterleaved: UnsafeMutablePointer<Float>,
        outFrames: Int,
        outputSampleRate: Double,
        gain: Float,
        targetFillSeconds: Double = 0.070
    ) -> Bool {
        guard outFrames > 0 else { return false }

        lock.lock()

        if count < 4 {
            lock.unlock()
            return false
        }

        let baseRatio = inputSampleRate / max(8000.0, outputSampleRate)
        let targetFill = inputSampleRate * targetFillSeconds
        let fillError = Double(count) - targetFill
        let driftAdjust = max(-0.0008, min(0.0008, fillError / (inputSampleRate * 2.5)))
        let step = baseRatio * (1.0 + driftAdjust)

        // Exact silence fast-path: if every non-zero sample (+ Hermite history tail) was already consumed,
        // advance the ring pointers in O(1) without touching a single audio sample!
        if gain <= 0.0001 || totalRead > lastNonZeroFrame &+ 8 {
            let totalStep = fracPos + Double(outFrames) * step
            let consume = Int(floor(totalStep))
            fracPos = totalStep - Double(consume)
            let adv = min(count, consume)
            readPos = (readPos + adv) & mask
            count -= adv
            totalRead &+= UInt64(adv)
            histL = (0, 0, 0, 0)
            histR = (0, 0, 0, 0)
            lock.unlock()
            return false
        }

        let neededInput = Int(floor(fracPos + Double(outFrames) * step)) + 1
        let m = mask
        let lPtr = left
        let rPtr = right
        var rp = readPos
        var cnt = count
        var fp = fracPos
        var hL = histL
        var hR = histR
        var consumed = 0

        if cnt >= neededInput {
            // Hot branch-free fast path (99.9% of active playback)
            for f in 0..<outFrames {
                while fp >= 1.0 {
                    let sL = lPtr[rp]
                    let sR = rPtr[rp]
                    rp = (rp + 1) & m
                    cnt -= 1
                    consumed += 1
                    hL = (hL.1, hL.2, hL.3, sL)
                    hR = (hR.1, hR.2, hR.3, sR)
                    fp -= 1.0
                }

                let t = Float(fp)
                let sampleL = Self.hermite(hL.0, hL.1, hL.2, hL.3, t: t)
                let sampleR = Self.hermite(hR.0, hR.1, hR.2, hR.3, t: t)

                outInterleaved[f * 2] += sampleL * gain
                outInterleaved[f * 2 + 1] += sampleR * gain
                fp += step
            }
        } else {
            // Underrun-safe fallback path
            for f in 0..<outFrames {
                while fp >= 1.0 {
                    if cnt > 0 {
                        let sL = lPtr[rp]
                        let sR = rPtr[rp]
                        rp = (rp + 1) & m
                        cnt -= 1
                        consumed += 1
                        hL = (hL.1, hL.2, hL.3, sL)
                        hR = (hR.1, hR.2, hR.3, sR)
                    } else {
                        hL = (hL.1, hL.2, hL.3, 0)
                        hR = (hR.1, hR.2, hR.3, 0)
                    }
                    fp -= 1.0
                }

                let t = Float(fp)
                let sampleL = Self.hermite(hL.0, hL.1, hL.2, hL.3, t: t)
                let sampleR = Self.hermite(hR.0, hR.1, hR.2, hR.3, t: t)

                outInterleaved[f * 2] += sampleL * gain
                outInterleaved[f * 2 + 1] += sampleR * gain
                fp += step
            }
        }

        readPos = rp
        count = cnt
        fracPos = fp
        histL = hL
        histR = hR
        totalRead &+= UInt64(consumed)
        lock.unlock()
        return true
    }

    @inline(__always)
    private static func hermite(_ y0: Float, _ y1: Float, _ y2: Float, _ y3: Float, t: Float) -> Float {
        let c0 = y1
        let c1 = 0.5 * (y2 - y0)
        let c2 = y0 - 2.5 * y1 + 2.0 * y2 - 0.5 * y3
        let c3 = 0.5 * (y3 - y0) + 1.5 * (y1 - y2)
        return ((c3 * t + c2) * t + c1) * t + c0
    }
}
