// One-time PipeWire library initialization and C string helpers.

import CPipeWire
import Synchronization

private let pwInitLock = Mutex(false)

enum PipeWireRuntime {
  static func ensureInitialized() {
    pwInitLock.withLock { initialized in
      if !initialized {
        dsp_pw_init()
        initialized = true
      }
    }
  }
}

func pipeWireDictValue(_ props: UnsafePointer<spa_dict>?, key: String) -> String? {
  guard let props = unsafe props else { return nil }
  return key.withCString { cKey in
    guard let val = unsafe spa_dict_lookup(props, cKey) else { return nil }
    return unsafe String(cString: val)
  }
}
