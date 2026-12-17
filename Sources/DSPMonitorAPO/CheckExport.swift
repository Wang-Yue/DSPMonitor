// `dspmonitor_check_config`, for packaging/windows/check.ps1 (Check.cmd):
// the configuration check of `dspmonitor --check` on Linux, exported from
// the APO's DLL so that the package needs no second executable. The audio
// engine never calls it.

import DSPConfig
import DSPPipeline
#if canImport(FoundationEssentials)
  // Not Foundation: it would pull ICU into the Windows APO.
  import FoundationEssentials
#else
  import Foundation
#endif

/// Checks the file at `path` (NUL-terminated UTF-16) at each of the
/// `rateCount` rates in `rates`, with `channels` channels, and writes the
/// report to `report` as NUL-terminated UTF-16, cut to `capacity` units.
///
/// Returns 0 if the configuration is valid at every rate, 1 if it is not
/// (or the file cannot be read), and -1 for bad arguments.
@_cdecl("dspmonitor_check_config")
func checkConfig(
  _ path: UnsafePointer<UInt16>?, _ rates: UnsafePointer<Int32>?, _ rateCount: Int32,
  _ channels: Int32, _ report: UnsafeMutablePointer<UInt16>?, _ capacity: Int32
) -> Int32 {
  guard let path = unsafe path, let rates = unsafe rates, let report = unsafe report,
    rateCount > 0, channels > 0, capacity > 0
  else { return -1 }
  let file = unsafe String(decodingCString: path, as: UTF16.self)
  let formats = unsafe UnsafeBufferPointer(start: rates, count: Int(rateCount)).map {
    StreamFormat(sampleRate: Int($0), channels: Int(channels))
  }
  guard formats.allSatisfy(\.isValid) else { return -1 }

  let (text, passed): (String, Bool)
  if let data = try? Data(contentsOf: URL(fileURLWithPath: file)) {
    let check = ConfigCheck(json: String(decoding: data, as: UTF8.self), formats: formats)
    (text, passed) = ("\(check)", check.passed)
  } else {
    (text, passed) = ("Cannot read \(file)", false)
  }

  let units = Array(text.utf16.prefix(Int(capacity) - 1))
  let output = unsafe UnsafeMutableBufferPointer(start: report, count: Int(capacity))
  for (i, unit) in units.enumerated() { unsafe output[i] = unit }
  unsafe output[units.count] = 0
  return passed ? 0 : 1
}
