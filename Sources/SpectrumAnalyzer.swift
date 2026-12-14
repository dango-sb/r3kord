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

/// Builds the scrolling spectrogram image (time → x, frequency → y).
final class SpectrogramRenderer {
    let width: Int
    let height: Int
    private var columns: [[Float]] = []
    private let palette: [(UInt8, UInt8, UInt8)]

    init(width: Int, height: Int) {
        self.width = width
        self.height = height
        // black → deep green → matrix green → pale green-white
        let stops: [(Float, Float, Float, Float)] = [
            (0.00, 0, 0, 0),
            (0.30, 0, 45, 12),
            (0.60, 0, 150, 40),
            (0.85, 0, 255, 65),
            (1.00, 200, 255, 210),
        ]
        var lut: [(UInt8, UInt8, UInt8)] = []
        for i in 0..<256 {
            let t = Float(i) / 255
            var j = 0
            while j < stops.count - 2 && t > stops[j + 1].0 { j += 1 }
            let a = stops[j], b = stops[j + 1]
            let k = (t - a.0) / (b.0 - a.0)
            lut.append((UInt8(a.1 + (b.1 - a.1) * k),
                        UInt8(a.2 + (b.2 - a.2) * k),
                        UInt8(a.3 + (b.3 - a.3) * k)))
        }
        palette = lut
    }

    func append(_ bands: [Float]) {
        columns.append(bands)
        if columns.count > width { columns.removeFirst(columns.count - width) }
    }

    func clear() { columns.removeAll() }

    func makeImage() -> CGImage? {
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        for i in 0..<(width * height) {
            pixels[i * 4] = palette[0].0
            pixels[i * 4 + 1] = palette[0].1
            pixels[i * 4 + 2] = palette[0].2
            pixels[i * 4 + 3] = 255
        }
        let startX = width - columns.count
        for (c, column) in columns.enumerated() {
            let x = startX + c
            for band in 0..<min(height, column.count) {
                // -80 dB → 0, 0 dB → 1
                let t = max(0, min(1, (column[band] + 80) / 80))
                let color = palette[Int(t * 255)]
                let y = height - 1 - band
                let p = (y * width + x) * 4
                pixels[p] = color.0
                pixels[p + 1] = color.1
                pixels[p + 2] = color.2
            }
        }
        guard let provider = CGDataProvider(data: Data(pixels) as CFData) else { return nil }
        return CGImage(width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 32,
                       bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                       bitmapInfo: CGBitmapInfo(rawValue: CGImageAlphaInfo.noneSkipLast.rawValue),
                       provider: provider, decode: nil, shouldInterpolate: true, intent: .defaultIntent)
    }
}
