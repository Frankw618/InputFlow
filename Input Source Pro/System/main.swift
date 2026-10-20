import Cocoa

let delegate = AppDelegate()
NSApplication.shared.delegate = delegate
if !AppDelegate.isRunningTests {
    NSApplication.shared.mainMenu = AppMenu()
}

_ = NSApplicationMain(CommandLine.argc, CommandLine.unsafeArgv)
