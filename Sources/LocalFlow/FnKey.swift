import AppKit

@MainActor
enum FnKey {
    static func reserve(_ enabled: Bool) {
        let defaults = UserDefaults.standard
        let backup = "previousFnAction"
        let previous = defaults.dictionary(forKey: backup) as? [String: Int]
        guard enabled != (previous != nil) else { return }

        let domain = "com.apple.HIToolbox" as CFString
        let key = "AppleFnUsageType" as CFString
        // The active action can differ from the stored preference, including on a fresh Mac.
        guard let kit = dlopen("/System/Library/Frameworks/Carbon.framework/Frameworks/HIToolbox.framework/HIToolbox", RTLD_LAZY) else { return }
        defer { dlclose(kit) }
        guard let read = dlsym(kit, "TISGetFnUsageType"), let write = dlsym(kit, "TISUpdateFnUsageType") else { return }
        let current = unsafeBitCast(read, to: (@convention(c) () -> Int32).self)()
        let update = unsafeBitCast(write, to: (@convention(c) (Int32) -> Void).self)
        let stored = CFPreferencesCopyAppValue(key, domain) as? Int

        if let previous {
            if current == 0, stored == 0, let action = previous["active"] {
                update(Int32(action))
                CFPreferencesSetAppValue(key, previous["stored"] as CFNumber?, domain)
                CFPreferencesAppSynchronize(domain)
            }
            defaults.removeObject(forKey: backup)
        } else if current != 0 {
            var record = ["active": Int(current)]
            record["stored"] = stored
            defaults.set(record, forKey: backup)
            CFPreferencesSetAppValue(key, 0 as CFNumber, domain)
            CFPreferencesAppSynchronize(domain)
            update(0)
        }
    }
}
