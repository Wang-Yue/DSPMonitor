// FFTSpectra: the product rule (native spectra multiply to a circular
// convolution once scaled by productScale), zero padding, accumulation and
// copying, in both precisions. The layout itself is the backend's, so the
// tests only look at signals. Run with `--traits FFTW` for the FFTW backend.

import Testing

@testable import DSPFFT

private func randomSignal(_ n: Int, seed: UInt64) -> [Double] {
  var state = seed &* 0x9E37_79B9_7F4A_7C15 | 1
  return (0..<n).map { _ in
    state ^= state << 13
    state ^= state >> 7
    state ^= state << 17
    return Double(state % 2_000_001) / 1_000_000 - 1
  }
}

/// `a ⊛ b` over `n` samples, both zero-padded to `n`.
private func circularConvolution(_ a: [Double], _ b: [Double], _ n: Int) -> [Double] {
  var out = [Double](repeating: 0, count: n)
  for (i, x) in a.enumerated() {
    for (j, y) in b.enumerated() { out[(i + j) % n] += x * y }
  }
  return out
}

private func maxError<T: FFTScalar>(_ a: [T], _ b: [Double]) -> Double {
  zip(a, b).map { abs(Double($0) - $1) }.max() ?? 0
}

/// `inverse(forward(a) · forward(b) · productScale)` through the native API.
private func convolve<T: FFTScalar>(
  _ fft: inout RealFFT<T>, _ a: [T], _ b: [T], accumulateOnto c: [T]? = nil
) -> [T] {
  var spectra = fft.makeSpectra(count: 3)
  let scaled = b.map { $0 * fft.productScale }
  fft.forward(a.span, into: &spectra, at: 0)
  fft.forward(scaled.span, into: &spectra, at: 1)
  var product = fft.makeSpectra(count: 1)
  if let c {
    // Start from c ⊛ δ, i.e. c itself, then add a ⊛ b.
    var delta = [T](repeating: 0, count: 1)
    delta[0] = fft.productScale
    fft.forward(c.span, into: &spectra, at: 2)
    var unit = fft.makeSpectra(count: 1)
    fft.forward(delta.span, into: &unit, at: 0)
    fft.multiply(spectra, 2, by: unit, 0, into: &product, 0)
    fft.multiplyAdd(spectra, 0, by: spectra, 1, into: &product, 0)
  } else {
    fft.multiply(spectra, 0, by: spectra, 1, into: &product, 0)
  }
  var out = [T](repeating: .nan, count: fft.length)
  var span = out.mutableSpan
  fft.inverse(&product, at: 0, into: &span)
  return out
}

private let lengths = [16, 32, 48, 80, 240, 1024, 1920, 4096]

@Suite struct FFTSpectraTests {
  @Test(arguments: lengths)
  func productIsACircularConvolution(n: Int) throws {
    var fft = try RealFFT<Double>(length: n)
    let a = randomSignal(n, seed: 1)
    let b = randomSignal(n, seed: 2)
    let out = convolve(&fft, a, b)
    #expect(maxError(out, circularConvolution(a, b, n)) < 1e-12 * Double(n))
  }

  @Test(arguments: lengths)
  func floatProductIsACircularConvolution(n: Int) throws {
    var fft = try RealFFT<Float>(length: n)
    let a = randomSignal(n, seed: 3)
    let b = randomSignal(n, seed: 4)
    let out = convolve(&fft, a.map { Float($0) }, b.map { Float($0) })
    #expect(maxError(out, circularConvolution(a, b, n)) < 1e-5 * Double(n))
  }

  /// Short inputs, odd lengths included, are zero-padded to N; zero-padded
  /// to 2N, the product is a linear convolution.
  @Test(arguments: [0, 1, 7, 8, 31, 32])
  func shortInputsAreZeroPadded(count: Int) throws {
    let n = 64
    var fft = try RealFFT<Double>(length: n)
    let a = randomSignal(count, seed: 5)
    let b = randomSignal(32 - count, seed: 6)
    // Leftovers from a full-length transform must not leak into the next.
    _ = convolve(&fft, randomSignal(n, seed: 7), randomSignal(n, seed: 8))
    let out = convolve(&fft, a, b)
    #expect(maxError(out, circularConvolution(a, b, n)) < 1e-12 * Double(n))
  }

  @Test func multiplyAddAccumulates() throws {
    let n = 240
    var fft = try RealFFT<Double>(length: n)
    let a = randomSignal(n, seed: 9)
    let b = randomSignal(n, seed: 10)
    let c = randomSignal(n, seed: 11)
    let expected = zip(circularConvolution(a, b, n), c).map { $0 + $1 }
    let out = convolve(&fft, a, b, accumulateOnto: c)
    #expect(maxError(out, expected) < 1e-12 * Double(n))
  }

  @Test func floatMultiplyAddAccumulates() throws {
    let n = 240
    var fft = try RealFFT<Float>(length: n)
    let (a, b, c) = (randomSignal(n, seed: 12), randomSignal(n, seed: 13), randomSignal(n, seed: 14))
    let expected = zip(circularConvolution(a, b, n), c).map { $0 + $1 }
    let out = convolve(
      &fft, a.map { Float($0) }, b.map { Float($0) }, accumulateOnto: c.map { Float($0) })
    #expect(maxError(out, expected) < 1e-5 * Double(n))
  }

  /// Output that is not aligned like FFTW's own buffers takes the copying
  /// path, with the same result.
  @Test func misalignedOutputMatches() throws {
    let n = 256
    var fft = try RealFFT<Double>(length: n)
    let a = randomSignal(n, seed: 15)
    var spectra = fft.makeSpectra(count: 1)
    fft.forward(a.span, into: &spectra, at: 0)
    var copy = spectra
    copy.copy(from: spectra)

    var aligned = [Double](repeating: 0, count: n)
    var span = aligned.mutableSpan
    fft.inverse(&spectra, at: 0, into: &span)

    var shifted = [Double](repeating: 0, count: n + 1)
    var all = shifted.mutableSpan
    var offset = all._mutatingExtracting(1...)
    fft.inverse(&copy, at: 0, into: &offset)
    #expect(Array(shifted[1...]) == aligned)
  }

  /// The ring sum equals one multiply per term, walking back from `newest`.
  @Test(arguments: [(1, 1, 0), (5, 5, 0), (5, 5, 3), (6, 4, 1), (6, 4, 5)])
  func multiplySumWalksTheRingBackwards(ring: Int, terms: Int, newest: Int) throws {
    let n = 96
    var fft = try RealFFT<Double>(length: n)
    var x = fft.makeSpectra(count: ring)
    var y = fft.makeSpectra(count: terms)
    for i in 0..<ring {
      fft.forward(randomSignal(n / 2, seed: 100 + UInt64(i)).span, into: &x, at: i)
    }
    for s in 0..<terms {
      fft.forward(randomSignal(n / 2, seed: 200 + UInt64(s)).span, into: &y, at: s)
    }
    var expected = fft.makeSpectra(count: 1)
    for s in 0..<terms {
      let h = ((newest - s) % ring + ring) % ring
      if s == 0 {
        fft.multiply(x, h, by: y, s, into: &expected, 0)
      } else {
        fft.multiplyAdd(x, h, by: y, s, into: &expected, 0)
      }
    }
    var sum = fft.makeSpectra(count: 1)
    fft.multiplySum(ring: x, newest: newest, by: y, into: &sum, 0)

    var a = [Double](repeating: 0, count: n)
    var b = a
    var sa = a.mutableSpan
    var sb = b.mutableSpan
    fft.inverse(&expected, at: 0, into: &sa)
    fft.inverse(&sum, at: 0, into: &sb)
    #expect(maxError(b, a) <= 1e-9 * (a.map(abs).max() ?? 1))
  }

  @Test func spectraCopyAndClear() throws {
    var fft = try RealFFT<Double>(length: 32)
    var a = fft.makeSpectra(count: 2)
    fft.forward(randomSignal(32, seed: 16).span, into: &a, at: 0)
    fft.forward(randomSignal(32, seed: 17).span, into: &a, at: 1)
    var b = fft.makeSpectra(count: 2)
    b.copy(from: a)
    #expect(b.storage == a.storage)
    b.clear(1)
    #expect(b.storage[b.bounds(0)] == a.storage[a.bounds(0)])
    #expect(b.storage[b.bounds(1)].allSatisfy { $0 == 0 })
  }

  @Test func spectrumStrideKeepsAlignment() throws {
    for n in [16, 18, 30, 1000] where RealFFT<Float>.isSupported(length: n) {
      let float = try RealFFT<Float>(length: n)
      let double = try RealFFT<Double>(length: n)
      #expect(float.engine.spectrumStride * MemoryLayout<Float>.stride % 16 == 0)
      #expect(double.engine.spectrumStride * MemoryLayout<Double>.stride % 16 == 0)
      #expect(float.engine.spectrumStride >= n)
    }
  }
}
