// SPDX-License-Identifier: Apache-2.0
import AppKit
let app = NSApplication.shared
app.setActivationPolicy(.accessory)
DispatchQueue.main.asyncAfter(deadline: .now() + 4) { exit(0) }
app.run()
