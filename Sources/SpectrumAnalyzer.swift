import Accelerate
import CoreGraphics
import Foundation

/// FFT-based analyzer that turns the latest audio into log-spaced frequency bands (in dBFS).
final class SpectrumAnalyzer {
    static let fftSize = 8192
    static let minFrequency: Float = 20
    static let maxFrequency: Float = 20_000
    static let floorDB: Float = -90

    let bandCount: Int

    private let log2n = vDSP_Length(13)
    private let half = SpectrumAnalyzer.fftSize / 2
    private let setup: FFTSetup
    private let window, input, real, imag, mags: UnsafeMutablePointer<Float>

    init(bandCount: Int) {
        self.bandCount = bandCount
        let n = Self.fftSize
        setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2))!
        window = .allocate(capacity: n)
        input = .allocate(capacity: n)
        real = .allocate(capacity: n / 2)
        imag = .allocate(capacity: n / 2)
        mags = .allocate(capacity: n / 2)
        vDSP_hann_window(window, vDSP_Length(n), Int32(vDSP_HANN_DENORM))
    }

    deinit {
        vDSP_destroy_fftsetup(setup)
        window.deallocate(); input.deallocate()
        real.deallocate(); imag.deallocate(); mags.deallocate()
    }

    /// Position of a frequency on a 0...1 log axis from 20 Hz to 20 kHz.
    static func position(of frequency: Float) -> CGFloat {
        CGFloat(log(frequency / minFrequency) / log(maxFrequency / minFrequency))
    }

    /// `samples` must hold `fftSize` mono samples.
    func analyze(_ samples: UnsafePointer<Float>, sampleRate: Double) -> [Float] {
        let n = Self.fftSize
        vDSP_vmul(samples, 1, window, 1, input, 1, vDSP_Length(n))

        var split = DSPSplitComplex(realp: real, imagp: imag)
        input.withMemoryRebound(to: DSPComplex.self, capacity: half) { packed in
            vDSP_ctoz(packed, 2, &split, 1, vDSP_Length(half))
        }
        vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(FFT_FORWARD))
        imag[0] = 0 // packed Nyquist value, not needed
        vDSP_zvmags(&split, 1, mags, 1, vDSP_Length(half))

        // Full-scale sine ≈ 0 dB: amplitude = sqrt(mag) * 2 / n (zrip ×2, Hann mean 0.5)
        let offset = 20 * log10(Float(2) / Float(n))
        let binWidth = Float(sampleRate) / Float(n)
        let ratio = Self.maxFrequency / Self.minFrequency
        var result = [Float](repeating: Self.floorDB, count: bandCount)
        for band in 0..<bandCount {
            let f0 = Self.minFrequency * pow(ratio, Float(band) / Float(bandCount))
            let f1 = Self.minFrequency * pow(ratio, Float(band + 1) / Float(bandCount))
            let lo = max(1, min(Int(f0 / binWidth), half - 1))
            let hi = max(lo, min(Int(f1 / binWidth), half - 1))
            var peak: Float = 0
            for k in lo...hi { peak = max(peak, mags[k]) }
            let db = 10 * log10(max(peak, 1e-20)) + offset
            result[band] = max(Self.floorDB, min(6, db))
        }
        return result
    }
}
