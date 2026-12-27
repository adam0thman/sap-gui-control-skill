// Drive SAP GUI for Java entirely in the BACKGROUND via the macOS Accessibility
// (AX) API. No screenshots, no coordinates, no keystrokes, no focus stealing —
// the target app never has to come forward.
//
// This exists because coordinate/vision control fails three ways on macOS:
//   1. computer-use refuses input based on which app is frontmost (a browser
//      blocks clicks AND typing; a terminal/IDE blocks typing but allows clicks)
//   2. SAP sessions open full-screen at identical coordinates, so a click lands
//      on whichever window is topmost, not the one you meant
//   3. neither failure is visible on screen, which invites inventing a cause
//
// MEASURED capability map (SAP GUI for Java 8.10rev4). Everything tested:
//   WORKS in the background:
//     - reading the whole UI tree (roles, labels, values) — replaces screenshots
//     - AXFocusedWindow to detect a SAP popup owning input
//     - writing text via AXSelectedTextRange + AXSelectedText
//     - AXPress on buttons, including ones that round-trip to the SAP server
//       (verified: "Create Session" spawned a real new session)
//   DOES NOT WORK:
//     - AXValue is settable nowhere (this is the trap: it silently reports
//       .success and discards the write — use AXSelectedText instead)
//     - AXFocused is accepted and silently discarded; focus is unsteerable
//     - CGEvent.postToPid does not reach the app while it is in the background
//     - AXEnhancedUserInterface / AXManualAccessibility are not implemented
//
//   probe <win>            read-only: command field, buttons, blocking popup
//   type  <win> <text>     write the command field (does NOT execute)
//   run   <win> <text>     write, then press Enter, e.g. run "ECD (2)" "/nSE16"
//   press <win> <button>   AXPress by name, e.g. "Back (F3)"
//
import AppKit
import ApplicationServices

func attr(_ e: AXUIElement, _ a: String) -> CFTypeRef? {
    var v: CFTypeRef?
    return AXUIElementCopyAttributeValue(e, a as CFString, &v) == .success ? v : nil
}
func s(_ e: AXUIElement, _ a: String) -> String? { attr(e, a) as? String }
func kids(_ e: AXUIElement) -> [AXUIElement] { attr(e, kAXChildrenAttribute) as? [AXUIElement] ?? [] }
func role(_ e: AXUIElement) -> String { s(e, kAXRoleAttribute) ?? "?" }
/// SAP labels controls in AXDescription, never AXValue — reading value shows nothing.
func label(_ e: AXUIElement) -> String { s(e, kAXDescriptionAttribute) ?? s(e, kAXTitleAttribute) ?? "" }
func walk(_ e: AXUIElement, _ d: Int = 0, _ f: (AXUIElement) -> Void) {
    if d > 9 { return }
    f(e)
    for c in kids(e) { walk(c, d + 1, f) }
}

var a = CommandLine.arguments
let allowProd = a.contains("--allow-prod")
a.removeAll { $0 == "--allow-prod" }
guard a.count >= 3 else {
    FileHandle.standardError.write("usage: probe|fields|type|run|press|set|check <window-substring> [args]\n".data(using: .utf8)!)
    exit(64)
}
let mode = a[1], want = a[2], arg = a.count > 3 ? a[3] : ""

guard AXIsProcessTrusted() else { print("FAIL: not trusted for Accessibility"); exit(3) }
// SAP_PID targets one SAP GUI process: sap_logon.sh and channel 6 each start their own.
let wantPid = ProcessInfo.processInfo.environment["SAP_PID"]
guard let app = NSWorkspace.shared.runningApplications.first(where: {
    wantPid == nil ? $0.localizedName == "SAPGUI" : String($0.processIdentifier) == wantPid
})
else { print("FAIL: " + (wantPid.map { "no app with SAP_PID=\($0)" } ?? "SAPGUI not running")); exit(3) }
let ax = AXUIElementCreateApplication(app.processIdentifier)

func windows() -> [AXUIElement] { attr(ax, kAXWindowsAttribute) as? [AXUIElement] ?? [] }
let matches = windows().filter { (s($0, kAXTitleAttribute) ?? "").contains(want) }
guard let win = matches.first else {
    print("FAIL: no window matching '\(want)'. Have: " +
          windows().map { s($0, kAXTitleAttribute) ?? "?" }.joined(separator: " | ")); exit(3)
}
// Silently picking among identical titles is how you drive the wrong session.
if matches.count > 1 { print("WARN: '\(want)' matched \(matches.count) windows; be more specific.") }
let title = s(win, kAXTitleAttribute) ?? "?"

/// A window title ("S4Q (1) (300)") carries the SID but NOT the environment, so
/// unlike the RFC path there is no authoritative prod signal available here.
/// This is therefore an explicit opt-in list, not inference:
///     export SAP_PROD_SIDS=S4P,ECP,PRD
/// With SAP_PROD_SIDS unset there is NO protection on the GUI path — say so
/// rather than implying a safety net that does not exist.
func refuseIfProd() {
    let sid = title.split(separator: " ").first.map(String.init) ?? ""
    let prod = (ProcessInfo.processInfo.environment["SAP_PROD_SIDS"] ?? "")
        .split(separator: ",").map { $0.trimmingCharacters(in: .whitespaces).uppercased() }
    guard !sid.isEmpty, prod.contains(sid.uppercased()), !allowProd else { return }
    print("REFUSED: \(sid) is listed in SAP_PROD_SIDS and this action can change state.")
    print("         Confirm with the user, then re-run with --allow-prod.")
    exit(2)
}

/// The command toolbar holds, in order: [0] ✓ Enter, [1] show/hide toggle,
/// [2] the command field, [3] Save, [4] Back … Only [2] and [4]+ are labelled,
/// so Enter is addressed positionally as the toolbar's first button.
func commandToolbar() -> [AXUIElement] {
    var tb: AXUIElement?
    walk(win) { e in
        if tb == nil, role(e) == kAXToolbarRole as String,
           kids(e).contains(where: { role($0) == kAXTextFieldRole as String
                                     && label($0).lowercased().contains("command field") }) { tb = e }
    }
    return tb.map { kids($0) } ?? []
}
func commandField() -> AXUIElement? {
    commandToolbar().first { role($0) == kAXTextFieldRole as String
                             && label($0).lowercased().contains("command") }
}
func enterButton() -> AXUIElement? { commandToolbar().first { role($0) == kAXButtonRole as String } }

/// A SAP dynpro popup is a separate AXWindow with AXModal=false and no attached
/// sheet, so sheet/modal checks report all clear while input is fully blocked.
/// AXFocusedWindow is the signal that actually works.
func blockingPopup() -> String? {
    guard let fw = attr(ax, "AXFocusedWindow") else { return nil }
    let owner = s(fw as! AXUIElement, kAXTitleAttribute) ?? "?"
    if owner == title { return nil }
    // The connection/logon manager is a normal top-level window, not a dynpro
    // popup of a session — it owns input for nothing and blocks nothing.
    if owner == "SAP GUI for Java" { return nil }
    // Another SESSION window ("ECP (1) (310)") having focus is not a popup either:
    // sessions are independent, and refusing here made every action on the
    // unfocused session fail whenever two were open.
    if owner.range(of: #"^[A-Z0-9]+ \(\d+\) \(\d+\)$"#, options: .regularExpression) != nil {
        return nil
    }
    return owner
}

/// AXValue is NOT settable; selected-text replacement is the write channel.
func write(_ text: String) -> Bool {
    guard let f = commandField() else { return false }
    let n = (attr(f, "AXNumberOfCharacters") as? Int) ?? 0
    var r = CFRange(location: 0, length: n)
    if let rv = AXValueCreate(.cfRange, &r) {
        AXUIElementSetAttributeValue(f, "AXSelectedTextRange" as CFString, rv)
    }
    AXUIElementSetAttributeValue(f, "AXSelectedText" as CFString, text as CFTypeRef)
    usleep(400_000)
    return (s(f, kAXValueAttribute) ?? "") == text
}
func screenText() -> String {
    var out: [String] = []; var n = 0
    walk(win) { e in
        if n < 25, role(e) == "AXStaticText", let v = s(e, kAXValueAttribute), v.count > 2 {
            out.append(v); n += 1 }
    }
    return out.joined(separator: " ¦ ")
}

/// Every input field on the screen, paired with the label that identifies it.
///
/// SAP exposes BOTH the label and its input as AXTextField with the SAME
/// AXDescription — on the logon screen "User" appears twice. They are told apart
/// by the label carrying its own text as its value (value == description) while
/// the input does not, and by the input sitting to the right of the label.
func inputFields() -> [(label: String, el: AXUIElement, x: Double)] {
    var out: [(String, AXUIElement, Double)] = []
    walk(win) { e in
        guard role(e) == kAXTextFieldRole as String else { return }
        let d = label(e)
        guard !d.isEmpty else { return }
        let v = s(e, kAXValueAttribute) ?? ""
        if v == d { return }                      // this is the caption, not the input
        var p = CGPoint.zero
        if let pv = attr(e, kAXPositionAttribute) {
            AXValueGetValue(pv as! AXValue, .cgPoint, &p)
        }
        out.append((d, e, Double(p.x)))
    }
    return out
}

/// Resolve a field by label. When several match, take the rightmost — the input
/// sits to the right of its caption.
func field(named wanted: String) -> AXUIElement? {
    let hits = inputFields().filter { $0.label.caseInsensitiveCompare(wanted) == .orderedSame }
    if hits.isEmpty { return nil }
    return hits.max(by: { $0.x < $1.x })!.el
}

/// AXValue is not settable; selected-text replacement is the only write channel.
func writeInto(_ f: AXUIElement, _ text: String) -> Bool {
    let n = (attr(f, "AXNumberOfCharacters") as? Int) ?? 0
    var r = CFRange(location: 0, length: n)
    if let rv = AXValueCreate(.cfRange, &r) {
        AXUIElementSetAttributeValue(f, "AXSelectedTextRange" as CFString, rv)
    }
    AXUIElementSetAttributeValue(f, "AXSelectedText" as CFString, text as CFTypeRef)
    usleep(400_000)
    return (s(f, kAXValueAttribute) ?? "") == text
}

print("window: [\(title)]")

if mode == "fields" {
    let fs = inputFields()
    if fs.isEmpty { print("no writable input fields found on this screen") }
    for f in fs.sorted(by: { $0.x < $1.x }) {
        print("  [\(f.label)] = [\(s(f.el, kAXValueAttribute) ?? "")]")
    }
    exit(0)
}

if mode == "probe" {
    if let p = blockingPopup() { print("BLOCKED: input owned by [\(p)]") }
    print("command field: [\(commandField().flatMap { s($0, kAXValueAttribute) } ?? "<not found>")]")
    print("enter button:  \(enterButton() != nil ? "found" : "MISSING")")
    var n = 0
    walk(win) { e in
        if role(e) == kAXButtonRole as String, !label(e).isEmpty,
           label(e) != "To activate, press the spacebar", n < 10 { n += 1; print("  button: \(label(e))") }
    }
    print("screen: \(screenText().prefix(160))")
    exit(0)
}

if let p = blockingPopup() {
    print("BLOCKED: input is owned by [\(p)], not [\(title)].")
    print("         Dismiss that popup, or target it directly.")
    exit(2)
}

if mode == "set" {
    refuseIfProd()
    let parts = a.count > 4 ? (a[3], a[4]) : (arg, "")
    guard let f = field(named: parts.0) else {
        print("FAIL: no input field labelled '\(parts.0)'. Available:")
        for x in inputFields().sorted(by: { $0.x < $1.x }) { print("  [\(x.label)]") }
        exit(3)
    }
    let before = s(f, kAXValueAttribute) ?? ""
    // Always verify: AXValue writes report success and silently do nothing, so a
    // write that is not read back is a write that did not happen.
    guard writeInto(f, parts.1) else {
        print("FAIL: wrote '\(parts.1)' to [\(parts.0)] but it did not take (still [\(s(f, kAXValueAttribute) ?? "")])")
        exit(1)
    }
    print("set [\(parts.0)]: [\(before)] -> [\(s(f, kAXValueAttribute) ?? "")]")
    exit(0)
}

if mode == "check" {
    refuseIfProd()
    let wantState = a.count > 4 ? a[4].lowercased() : "toggle"
    var cb: AXUIElement?
    walk(win) { e in
        if cb == nil, role(e) == "AXCheckBox" || role(e) == "AXRadioButton", label(e) == arg { cb = e }
    }
    guard let box = cb else {
        print("FAIL: no checkbox/radio labelled '\(arg)'. Available:")
        walk(win) { e in if role(e) == "AXCheckBox" || role(e) == "AXRadioButton", !label(e).isEmpty {
            print("  [\(label(e))]") } }
        exit(3)
    }
    func state() -> Int { (attr(box, kAXValueAttribute) as? Int) ?? -1 }
    let before = state()
    if (wantState == "on" && before == 1) || (wantState == "off" && before == 0) {
        print("check [\(arg)]: already \(wantState) — no action"); exit(0)
    }
    // AXValue is not settable on this app; AXPress is the only toggle channel.
    let r = AXUIElementPerformAction(box, kAXPressAction as CFString)
    usleep(500_000)
    let after = state()
    print("check [\(arg)]: \(before) -> \(after)  (press \(r == .success ? "ok" : "err"))")
    // Verify, because a press that reports success but changes nothing is the
    // exact failure mode that makes an agent invent a blocking dialog.
    if after == before {
        print("FAIL: value did not change — the press was accepted but had no effect."); exit(1)
    }
    if wantState == "on" && after != 1 || wantState == "off" && after != 0 {
        print("FAIL: wanted \(wantState) but value is \(after)"); exit(1)
    }
    exit(0)
}

if mode == "press" {
    refuseIfProd()
    var b: AXUIElement?
    // Checkboxes and radio buttons are AXCheckBox / AXRadioButton, not AXButton.
    // Matching only AXButton is why "tick the checkbox" used to report no such button.
    let pressable: Set<String> = [kAXButtonRole as String, "AXCheckBox", "AXRadioButton"]
    walk(win) { e in if b == nil, pressable.contains(role(e)), label(e) == arg { b = e } }
    guard let btn = b else { print("FAIL: no button/checkbox/radio labelled '\(arg)'"); exit(3) }
    let r = AXUIElementPerformAction(btn, kAXPressAction as CFString)
    print("press [\(arg)] -> \(r == .success ? "success" : "err \(r.rawValue)")")
    exit(r == .success ? 0 : 1)
}

guard write(arg) else { print("FAIL: could not write the command field"); exit(1) }
print("wrote: [\(arg)]")

if mode == "run" {
    guard let b = enterButton() else { print("FAIL: Enter button not found"); exit(3) }
    let before = screenText()
    let r = AXUIElementPerformAction(b, kAXPressAction as CFString)
    usleep(1_500_000)
    let changed = screenText() != before
    print("submit -> \(r == .success ? "ok" : "err")  screenChanged=\(changed)")
    print("screen: \(screenText().prefix(200))")
    if !changed { print("WARN: screen did not change — command may have been rejected."); exit(1) }
}
