// Array conveniences over the library's double-precision real FFT, for the
// one-shot transforms in measurement analysis and FIR design.
//
// Same conventions as `RealFFT`: the forward transform is unscaled and
// returns bins 0...N/2; the inverse returns the signal scaled by N.

import DSPFFT

extension RealFFT where Scalar == Double {
  mutating func forward(realIn: [Double], specRe: inout [Double], specIm: inout [Double]) {
    var re = specRe.mutableSpan
    var im = specIm.mutableSpan
    forward(realIn.span, real: &re, imag: &im)
  }

  mutating func inverse(specRe: [Double], specIm: [Double], realOut: inout [Double]) {
    var out = realOut.mutableSpan
    inverse(real: specRe.span, imag: specIm.span, into: &out)
  }
}
