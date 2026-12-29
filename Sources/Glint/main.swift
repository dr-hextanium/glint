import AppKit

// Otherwise AppKit looks for passwords and codes to offer each time an input gets the keyboard, and makes windows for
// them, on the main thread while the first letter is typed. Nothing here asks for either.
UserDefaults.standard.register(defaults: ["NSAutoFillHeuristicsEnabled": false, "NSAutoFillPanelEnabled": false])

if CommandLine.arguments.contains("--bench") {
    exit(Bench.run(CommandLine.arguments))
}

let app = NSApplication.shared
do {
    try OldName.moveData()
} catch {
    app.setActivationPolicy(.accessory)
    app.activate()
    let alert = NSAlert()
    alert.messageText = "Glint did not start"
    alert.informativeText = error.text
    alert.runModal()
    exit(1)
}

let delegate = AppDelegate()
app.delegate = delegate
app.mainMenu = MainMenu.make()
app.setActivationPolicy(.accessory)
app.run()
