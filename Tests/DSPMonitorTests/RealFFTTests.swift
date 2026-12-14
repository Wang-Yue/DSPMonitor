// RealFFT: agreement with a direct DFT, round trips, and supported lengths.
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

private func forward(_ fft: RealFFT, _ x: [Double]) -> (real: [Double], imag: [Double]) {
  var real = [Double](repeating: .nan, count: fft.spectrumLength)
  var imag = real
  var r = real.mutableSpan
  var i = imag.mutableSpan
  fft.forward(x.span, real: &r, imag: &i)
  return (real, imag)
}

private func inverse(_ fft: RealFFT, _ real: [Double], _ imag: [Double]) -> [Double] {
  var out = [Double](repeating: .nan, count: fft.length)
  var span = out.mutableSpan
  fft.inverse(real: real.span, imag: imag.span, into: &span)
  return out
}

/// Lengths every backend supports.
private let lengths = [16, 32, 48, 80, 240, 1024, 1920, 4096]

@Suite struct RealFFTTests {
  @Test func reportsTheBackend() {
    #expect(["vDSP", "FFTW"].contains(RealFFT.backendName))
  }

  @Test(arguments: lengths)
  func forwardMatchesADirectDFT(n: Int) throws {
    let fft = try RealFFT(length: n)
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
    let fft = try RealFFT(length: n)
    let x = randomSignal(n)
    let (real, imag) = forward(fft, x)
    let back = inverse(fft, real, imag)
    for t in 0..<n { #expect(abs(back[t] - Double(n) * x[t]) < 1e-9 * Double(n)) }
  }

  @Test func impulseAndDC() throws {
    let fft = try RealFFT(length: 64)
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
    let fft = try RealFFT(length: 32)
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
      #expect(throws: RealFFTError.unsupportedLength(n)) { try RealFFT(length: n) }
      #expect(!RealFFT.isSupported(length: n))
    }
  }

  @Test(arguments: [1, 2, 15, 17, 100, 441, 882, 1000, 4097])
  func goodLengthIsSupportedAndNotSmaller(n: Int) throws {
    let good = RealFFT.goodLength(atLeast: n)
    #expect(good >= n)
    #expect(RealFFT.isSupported(length: good))
    _ = try RealFFT(length: good)
  }

  @Test func backendSpecificLengths() {
    if RealFFT.backendName == "vDSP" {
      #expect(RealFFT.isSupported(length: 15 * 64))
      #expect(!RealFFT.isSupported(length: 882))
      #expect(!RealFFT.isSupported(length: 8))
      #expect(RealFFT.goodLength(atLeast: 882) == 960)
    } else {
      #expect(RealFFT.isSupported(length: 882))
      #expect(RealFFT.goodLength(atLeast: 882) == 882)
      #expect(RealFFT.goodLength(atLeast: 22) == 24)
    }
  }

  @Test func instancesWorkOnSeveralThreads() async throws {
    try await withThrowingTaskGroup(of: Bool.self) { group in
      for _ in 0..<8 {
        group.addTask {
          let fft = try RealFFT(length: 512)
          let x = randomSignal(512)
          let (real, imag) = forward(fft, x)
          let back = inverse(fft, real, imag)
          return zip(back, x).allSatisfy { abs($0 - 512 * $1) < 1e-6 }
        }
      }
      for try await ok in group { #expect(ok) }
    }
  }
}
