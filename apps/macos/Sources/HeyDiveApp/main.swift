import AppKit
import Foundation
import HeyDiveCapsuleUI
import HeyDiveCore

if CommandLine.arguments.contains("--doctor") {
    HeyDiveConfigStore.runDoctorAndExit()
}

let app = NSApplication.shared
let delegate = HeyDiveAppDelegate()
app.delegate = delegate
app.run()
