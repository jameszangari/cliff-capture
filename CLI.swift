import AppKit

// cliffcap: start, stop and check Cliff Capture from a terminal or script.
// Commands go to the running app as distributed notifications; it launches the app if needed.

let usage = """
usage: cliffcap <command>

  record           start recording
  stop             stop and print the saved file's path
  status           print idle, recording or paused
  toggle           start or stop
  pause, resume    pause or resume the current recording
  toggle-copy      like toggle; copies the file to the clipboard when it's saved
  select-area      choose an area and switch to area capture
  trim-last        open the last recording in the trim window
  open-recordings  open the recordings folder
  show-menu        open the menu bar panel
  open-settings    open the Settings window
  settings         print the saved preferences
"""

let bundleID = "local.jameszangari.CliffCapture"
let commandName = Notification.Name("local.jameszangari.CliffCapture.command")
let replyName = Notification.Name("local.jameszangari.CliffCapture.reply")
let commands = ["record", "start", "stop", "status", "toggle", "toggle-copy", "pause", "resume", "toggle-pause", "open-recordings",
                "show-menu", "open-settings", "select-area", "trim-last", "settings"]

func fail(_ message: String) -> Never {
    FileHandle.standardError.write((message + "\n").data(using: .utf8)!)
    exit(1)
}

let arguments = CommandLine.arguments.dropFirst()
guard arguments.count == 1, let command = arguments.first, commands.contains(command) else {
    fail(usage)
}

func appURL() -> URL? {
    // This tool ships inside the app at Contents/MacOS/cliffcap and may be reached through a symlink.
    let executable = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath()
    let bundle = executable.deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    if bundle.pathExtension == "app" { return bundle }
    return NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleID)
}

let running = !NSRunningApplication.runningApplications(withBundleIdentifier: bundleID).isEmpty
if !running {
    if command == "status" {
        print("idle (app not running)")
        exit(0)
    }
    guard let url = appURL() else { fail("Cliff Capture is not installed.") }
    let configuration = NSWorkspace.OpenConfiguration()
    configuration.activates = false
    NSWorkspace.shared.openApplication(at: url, configuration: configuration) { _, error in
        if let error { fail("Could not open Cliff Capture: \(error.localizedDescription)") }
    }
}

let id = UUID().uuidString
var reply: [String: String]?
let center = DistributedNotificationCenter.default()
center.addObserver(forName: replyName, object: nil, queue: nil) { note in
    guard let info = note.userInfo as? [String: String], info["id"] == id else { return }
    reply = info
}

// A freshly launched app is not listening yet, so the command is resent until it answers;
// the app ignores repeats of an id it has seen. Stopping waits for the movie to finish writing.
let deadline = Date().addingTimeInterval(command == "stop" ? 60 : 15)
var nextSend = Date()
while reply == nil && Date() < deadline {
    if Date() >= nextSend {
        center.postNotificationName(commandName, object: nil, userInfo: ["id": id, "command": command], deliverImmediately: true)
        nextSend = Date().addingTimeInterval(0.5)
    }
    RunLoop.current.run(until: Date().addingTimeInterval(0.05))
}

guard let reply else { fail("Cliff Capture did not respond.") }
if let error = reply["error"] { fail(error) }
switch command {
case "stop":
    print(reply["path"] ?? "idle")
case "status":
    let state = reply["state"] ?? "unknown"
    if state == "recording" || state == "paused", let elapsed = Double(reply["elapsed"] ?? "") {
        print(String(format: "%@ %d:%02d:%02d", state, Int(elapsed) / 3600, Int(elapsed) / 60 % 60, Int(elapsed) % 60))
    } else {
        print(state)
    }
case "settings":
    for (key, value) in reply.sorted(by: { $0.key < $1.key }) where key != "id" {
        print("\(key)=\(value)")
    }
default:
    print(reply["state"] ?? "")
}
