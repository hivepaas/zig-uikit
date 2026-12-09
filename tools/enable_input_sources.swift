// Enables the input sources `window_demo` types through on macOS, for a
// machine that is thrown away afterwards -- the CI runner, which starts with
// only U.S. On your own Mac, add them in System Settings > Keyboard > Input
// Sources instead; this changes the same setting, for the logged-in user.
//
//   swift tools/enable_input_sources.swift \
//       com.apple.keylayout.ABC \
//       com.apple.inputmethod.VietnameseIM.VietnameseSimpleTelex
//
// An input mode (Simple Telex) belongs to an input method (VietnameseIM),
// and the mode is enabled only once the method is, so a mode's method is
// enabled first. Prints what each one was and is; exits 1 if any is not
// installed or would not enable.

import Carbon
import Foundation

func source(_ id: String) -> TISInputSource? {
    let props = [kTISPropertyInputSourceID as String: id] as CFDictionary
    let list = TISCreateInputSourceList(props, true)?.takeRetainedValue() as? [TISInputSource]
    return list?.first
}

func enabled(_ s: TISInputSource) -> Bool {
    guard let p = TISGetInputSourceProperty(s, kTISPropertyInputSourceIsEnabled) else { return false }
    return CFBooleanGetValue(Unmanaged<CFBoolean>.fromOpaque(p).takeUnretainedValue())
}

func enable(_ id: String) -> Bool {
    guard let s = source(id) else {
        print("\(id): not installed")
        return false
    }
    if enabled(s) {
        print("\(id): already enabled")
        return true
    }
    let status = TISEnableInputSource(s)
    let now = source(id).map(enabled) ?? false
    print("\(id): enabled (status \(status)), now \(now ? "on" : "still off")")
    return status == noErr && now
}

var ok = true
for id in CommandLine.arguments.dropFirst() {
    // com.apple.inputmethod.VietnameseIM.VietnameseSimpleTelex belongs to
    // com.apple.inputmethod.VietnameseIM.
    let parts = id.split(separator: ".")
    if id.hasPrefix("com.apple.inputmethod."), parts.count > 4 {
        let method = parts.prefix(4).joined(separator: ".")
        ok = enable(method) && ok
    }
    ok = enable(id) && ok
}
exit(ok ? 0 : 1)
