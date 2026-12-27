import AppKit
import Foundation
import HeyDiveCapsuleUI
import HeyDiveCore

if CommandLine.arguments.contains("--probe-screen") {
    HeyDivePermissionManager.runScreenProbeAndExit()
}
if CommandLine.arguments.contains("--doctor") {
    HeyDiveConfigStore.runDoctorAndExit()
}
if CommandLine.arguments.contains("--logs") {
    HeyDiveLogger.printRecentLogsAndExit()
}

let app = NSApplication.shared
let delegate = HeyDiveAppDelegate()
app.delegate = delegate
app.run()
