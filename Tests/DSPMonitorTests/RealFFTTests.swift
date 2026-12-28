// RealFFT: agreement with a direct DFT, round trips, and supported lengths,
// in double precision (convolution) and single precision (spectrum).
// Run with `--traits FFTW` to test the FFTW backend on a Mac.

import Foundation
import Testing

@testable import DSPFFT

private func randomSignal(_ n: Int) -> [Double] {
  var generator = SystemRandomNumberGenerator()
  return (0..<n).map { _ in Double.random(in: -1...1, using: &generator) }
}

/// Direct O(N²) DFT, bins 0...N/2.
private func directDFT(_ x: [Double]) -> (real: [Double], imag: [Double]) {
  let n = x.count
  var real = [Double](repeating: 0, count: n / 2 + 1)
  var imag = real
  for k in 0...n / 2 {
    for (t, v) in x.enumerated() {
      let angle = -2 * Double.pi * Double(k * t % n) / Double(n)
      real[k] += v * cos(angle)
      imag[k] += v * sin(angle)
    }
  }
  return (real, imag)
}

private func forward<T: FFTScalar>(_ fft: RealFFT<T>, _ x: [T]) -> (real: [T], imag: [T]) {
  var fft = fft
  var real = [T](repeating: .nan, count: fft.spectrumLength)
  var imag = real
  var r = real.mutableSpan
  var i = imag.mutableSpan
  fft.forward(x.span, real: &r, imag: &i)
  return (real, imag)
}

private func inverse<T: FFTScalar>(_ fft: RealFFT<T>, _ real: [T], _ imag: [T]) -> [T] {
  var fft = fft
  var out = [T](repeating: .nan, count: fft.length)
  var span = out.mutableSpan
  fft.inverse(real: real.span, imag: imag.span, into: &span)
  return out
}

/// Lengths every backend supports.
private let lengths = [16, 32, 48, 80, 240, 1024, 1920, 4096]

@Suite struct RealFFTTests {
  @Test func reportsTheBackend() {
    #expect(["vDSP", "FFTW"].contains(RealFFT<Double>.backendName))
  }

  @Test(arguments: lengths)
  func forwardMatchesADirectDFT(n: Int) throws {
    let fft = try RealFFT<Double>(length: n)
    #expect(fft.spectrumLength == n / 2 + 1)
    let x = randomSignal(n)
    let (real, imag) = forward(fft, x)
    let expected = directDFT(x)
    let tolerance = 1e-9 * Double(n)
    for k in 0...n / 2 {
      #expect(abs(real[k] - expected.real[k]) < tolerance, "bin \(k) real")
      #expect(abs(imag[k] - expected.imag[k]) < tolerance, "bin \(k) imag")
    }
    #expect(imag[0] == 0 && imag[n / 2] == 0)
  }

  @Test(arguments: lengths)
  func inverseScalesByTheLength(n: Int) throws {
    let fft = try RealFFT<Double>(length: n)
    let x = randomSignal(n)
    let (real, imag) = forward(fft, x)
    let back = inverse(fft, real, imag)
    for t in 0..<n { #expect(abs(back[t] - Double(n) * x[t]) < 1e-9 * Double(n)) }
  }

  @Test func impulseAndDC() throws {
    let fft = try RealFFT<Double>(length: 64)
    var impulse = [Double](repeating: 0, count: 64)
    impulse[0] = 1
    let flat = forward(fft, impulse)
    #expect(flat.real.allSatisfy { abs($0 - 1) < 1e-12 })
    #expect(flat.imag.allSatisfy { abs($0) < 1e-12 })

    let dc = forward(fft, [Double](repeating: 0.5, count: 64))
    #expect(abs(dc.real[0] - 32) < 1e-12)
    #expect(dc.real.dropFirst().allSatisfy { abs($0) < 1e-12 })
  }

  @Test func inverseIgnoresTheEdgeImaginaryParts() throws {
    let fft = try RealFFT<Double>(length: 32)
    let x = randomSignal(32)
    let (real, imag0) = forward(fft, x)
    var imag = imag0
    let clean = inverse(fft, real, imag)
    imag[0] = 5
    imag[16] = -3
    #expect(inverse(fft, real, imag) == clean)
  }

  @Test func rejectsOddAndTinyLengths() {
    for n in [-2, 0, 1, 7, 33] {
      #expect(throws: RealFFTError.unsupportedLength(n)) { try RealFFT<Double>(length: n) }
      #expect(throws: RealFFTError.unsupportedLength(n)) { try RealFFT<Float>(length: n) }
      #expect(!RealFFT<Double>.isSupported(length: n))
    }
  }

  @Test(arguments: [1, 2, 15, 17, 100, 441, 882, 1000, 4097])
  func goodLengthIsSupportedAndNotSmaller(n: Int) throws {
    let good = RealFFT<Double>.goodLength(atLeast: n)
    #expect(good >= n)
    #expect(RealFFT<Double>.isSupported(length: good))
    _ = try RealFFT<Double>(length: good)
  }

  @Test func backendSpecificLengths() {
    if RealFFT<Double>.backendName == "vDSP" {
      #expect(RealFFT<Double>.isSupported(length: 15 * 64))
      #expect(!RealFFT<Double>.isSupported(length: 882))
      #expect(!RealFFT<Double>.isSupported(length: 8))
      #expect(RealFFT<Double>.goodLength(atLeast: 882) == 960)
    } else {
      #expect(RealFFT<Double>.isSupported(length: 882))
      #expect(RealFFT<Double>.goodLength(atLeast: 882) == 882)
      #expect(RealFFT<Double>.goodLength(atLeast: 22) == 24)
    }
  }

  @Test func instancesWorkOnSeveralThreads() async throws {
    try await withThrowingTaskGroup(of: Bool.self) { group in
      for _ in 0..<8 {
        group.addTask {
          let fft = try RealFFT<Double>(length: 512)
          let x = randomSignal(512)
          let (real, imag) = forward(fft, x)
          let back = inverse(fft, real, imag)
          return zip(back, x).allSatisfy { abs($0 - 512 * $1) < 1e-6 }
        }
      }
      for try await ok in group { #expect(ok) }
    }
  }

  // Single precision: same layout and scaling, looser tolerance.

  @Test(arguments: lengths)
  func floatForwardMatchesADirectDFT(n: Int) throws {
    let fft = try RealFFT<Float>(length: n)
    #expect(fft.spectrumLength == n / 2 + 1)
    let x = randomSignal(n)
    let (real, imag) = forward(fft, x.map { Float($0) })
    let expected = directDFT(x)
    let tolerance = 1e-5 * Double(n)
    for k in 0...n / 2 {
      #expect(abs(Double(real[k]) - expected.real[k]) < tolerance, "bin \(k) real")
      #expect(abs(Double(imag[k]) - expected.imag[k]) < tolerance, "bin \(k) imag")
    }
    #expect(imag[0] == 0 && imag[n / 2] == 0)
  }

  @Test(arguments: lengths)
  func floatInverseScalesByTheLength(n: Int) throws {
    let fft = try RealFFT<Float>(length: n)
    let x = randomSignal(n).map { Float($0) }
    let (real, imag) = forward(fft, x)
    let back = inverse(fft, real, imag)
    for t in 0..<n { #expect(abs(back[t] - Float(n) * x[t]) < 1e-5 * Float(n)) }
  }

  @Test func floatInverseIgnoresTheEdgeImaginaryParts() throws {
    let fft = try RealFFT<Float>(length: 32)
    let x = randomSignal(32).map { Float($0) }
    let (real, imag0) = forward(fft, x)
    var imag = imag0
    let clean = inverse(fft, real, imag)
    imag[0] = 5
    imag[16] = -3
    #expect(inverse(fft, real, imag) == clean)
  }

  @Test func bothPrecisionsShareLengthRules() {
    for n in [16, 882, 960, 1000, 4096] {
      #expect(RealFFT<Float>.isSupported(length: n) == RealFFT<Double>.isSupported(length: n))
      #expect(RealFFT<Float>.goodLength(atLeast: n) == RealFFT<Double>.goodLength(atLeast: n))
    }
  }
}
