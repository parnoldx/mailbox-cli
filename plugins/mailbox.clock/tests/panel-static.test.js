const test = require("node:test")
const assert = require("node:assert/strict")
const fs = require("node:fs")
const path = require("node:path")

const src = fs.readFileSync(path.join(__dirname, "..", "Panel.qml"), "utf8")

function count(ch) {
  return src.split(ch).length - 1
}

test("Panel.qml braces and parens are balanced", () => {
  assert.equal(count("{"), count("}"))
  assert.equal(count("("), count(")"))
  assert.equal(count("["), count("]"))
})

test("entry pane, Esc stack and silent create are wired", () => {
  for (const needle of [
    "entryOpen",
    "openEntry",
    "closeEntry",
    "MailboxService",
    "requestToArgs",
    "askCalendar",
    "commitEntry",
    "parseEventPhrase",
    "Qt.Key_Escape",
    "entryKind",
    "MailboxService {"
  ]) {
    assert.ok(src.indexOf(needle) !== -1, "missing " + needle)
  }
})

test("the panel reads and writes through the daemon socket, not scripts", () => {
  for (const needle of [
    "Model.dateKey(from.getFullYear(), from.getMonth(), from.getDate())",
    "mailbox.call(",
    "calendar.changed",
    "event.changed",
    "todo.changed"
  ]) {
    assert.ok(src.indexOf(needle) !== -1, "missing " + needle)
  }
  for (const gone of [
    "call([\"calendar\", \"list\"], []",
    "sync-calendar",
    "quick-add",
    "quickAddProc",
    "completeProc",
    "quickTodoProc",
    "taskSyncTimer",
    "state/mailbox/"
  ]) {
    assert.ok(src.indexOf(gone) === -1, "still references " + gone)
  }
})

test("the entry pane is the coloured-phrase screen, not the old chip form", () => {
  for (const needle of [
    "component PhraseField",   // plain editor under a painted overlay
    "component SlotEdit",      // click-to-edit title, days and times
    "component KindTab",       // EVENT / TASK
    "component EntryRow",      // one optional part, opened by its pill
    "phraseMarkup",            // Model.phraseHtml feeds the overlay
    "roleCalendarColor",       // /name paints in the calendar's own colour
    "rowOpen(",                // pills and rows are one switch
    "dayLabel(",               // Qt date formatting, not JS options
    "ensureCalendarForKind",   // a list that cannot hold this kind never sticks
    "formLink",                // the meeting link is a part of its own
    "linkProviderLabel",       // the pill names the service
    "readonly property bool formAllDay",  // all-day is derived, not a switch
    "component NotesField",    // notes get a five-line box, not a line
    "nlApplied",               // hand-typed parts survive an edit to the phrase
    "Model.mergeEntryDraft",   // and the rules for that live in Model, tested
    "suggest-address",         // the location row answers with whole addresses
    "handleLocationKey",       // and the list owns Enter/Esc while it is up
    "takeAddressSuggestion",
    "closeAddressSuggestions",
    "location-suggest.json"
  ]) {
    assert.ok(src.indexOf(needle) !== -1, "missing " + needle)
  }
  assert.ok(!/component HeroChip/.test(src), "the hero chips are still there")
  assert.ok(!/ToggleSwitch/.test(src), "the all-day switch is back")
  assert.ok(!/width: gridColumn\.width/.test(src.slice(src.indexOf("id: entryColumn"))),
    "entry rows still take their width off the month grid")
})

test("right-click opens the entry pane, not Thunderbird", () => {
  assert.match(src, /RightButton.*openEntry|openEntry\(modelData\.key\)/)
  assert.ok(!/RightButton.*newEventOn/.test(src), "right-click still calls newEventOn")
})

// The chip is seeded once when the edit opens, opens on a default when the part
// has no value, and commits what was typed when the edit ends. Writing every
// keystroke through is what made one pressed digit into two o'clock before the
// second one arrived, and binding the field to the value it edits is what
// rewrote the line under the caret.
test("a chip opens on a default and commits when the edit ends", () => {
  for (const needle of [
    "onTextEdited: slot.commitText(text, false)",
    "slot.commitText(text, true)",
    "function seedForSlot",
    "seedForSlot(slot.slotName, slot.editValue)",
    "root.openSlot.commitNow()",
    "function commitNow",
    "Model.defaultStartTime",
    "Model.defaultEndTime(start, root.formDuration)"
  ]) {
    assert.ok(src.indexOf(needle) !== -1, "missing " + needle)
  }
  assert.ok(src.indexOf("text: slot.editValue") === -1,
    "the field is bound to the value it edits again")
  assert.ok(src.indexOf("slotEdit.text = slot.editValue") === -1,
    "a click rewrites the field again")
})

test("the Teams toggle and the invite row are wired to the daemon and the roster", () => {
  for (const needle of [
    "pickedCalendarTeams",           // the roster's teams flag gates the rows
    "pickedCalendarOwner",           // suggestions rank by the owner's domain
    "teamsToggle",                   // the toggle itself
    "Teams can't be taken off a meeting",
    "rankInviteeSuggestions",
    '["contact", "search"]',         // the two searches, the composer's order
    '["correspondent", "search"]',
    "requestInviteeSuggestions",
    "handleInviteeKey",              // the list owns Enter/Esc while it is up
    "takeInviteeSuggestion",
    "removeInvitee",
    "inviteeAnswerMark",             // ✓ ? ✗ · on the pills
    "formOriginalInvitees"           // the edit diff needs what event view said
  ]) {
    assert.ok(src.indexOf(needle) !== -1, "missing " + needle)
  }
})

// The meet button is a standing errand on the bucket header: gated on any
// Microsoft 365 calendar in the roster, minted by one bare daemon call, with
// the copying and the notification left to the daemon (--copy). Success stays
// silent in the panel, the notification is the feedback, so meetStatus is
// error-only.
test("the meet button mints and lets the daemon copy", () => {
  for (const needle of [
    "meetButton",
    "hasTeamsCalendar",               // absent rather than an error to click
    "SOMETIME THIS WEEK",             // it sits left of the bucket label
    'mailbox.call(["meet"]',          // the one call, no Model plumbing
    "copy: true",
    "meetStatus",                     // error-only surface outside the pane
    'meetStatusTimer'
  ]) {
    assert.ok(src.indexOf(needle) !== -1, "missing " + needle)
  }
  assert.ok(!src.includes('meetStatus = "Minting'), "the minting label is back")
  assert.ok(!src.includes('"✓  link copied"'), "the copied label is back")
})

// Shift-clicking the meet button asks who the meeting is with: the org
// directory is searched beside the address books and the correspondents, a
// pick writes a Teams event that invites that person, and the join link the
// write answers with is what opens. A plain click keeps minting a bare link.
test("the meet button shift-click invites a colleague", () => {
  for (const needle of [
    "MeetButton",                     // the modifier-aware button
    "onMinted: root.mintMeetLink()",  // plain click unchanged
    "onInvited: root.openColleaguePicker()",
    "Qt.ShiftModifier",               // read off the mouse, not the keyboard
    "colleaguePickerOpen",
    "meetCalendar",                   // the Microsoft 365 calendar it writes to
    '["people", "search"]',           // the org directory search
    "requestColleagueSuggestions",
    "takeColleagueSuggestion",
    "handleColleagueKey",
    "inviteColleague",
    "durationMinutes: 30",            // next quarter hour, half an hour
    "NEW MEETING WITH",
    "Enter invites and opens the Teams link"
  ]) {
    assert.ok(src.indexOf(needle) !== -1, "missing " + needle)
  }
  // The invitation is one event add with teams and the invite, and it is the
  // daemon's answer that carries the join link.
  assert.ok(src.includes("teams: true"), "the pick does not ask for a Teams meeting")
  assert.ok(src.includes("data.url"), "the join link is not opened")
})

// The meeting title comes from whoever sent the invitation, so it is argv
// or it is command injection: $() and backticks execute inside double quotes,
// and stripping the double quotes is what the old sh -c line did.
test("voxtype is launched with an argv list, never a shell string", () => {
  const hit = src.match(/execDetached\(\["voxtype", "meeting", "start", "--title"/)
  assert.ok(hit, "the recording start must be one argv array")
  assert.equal(
    src.indexOf('execDetached(["sh", "-c"'), -1,
    "a shell string with an invitation's title in it is command injection"
  )
})

// A Process starts only when `running` says so, and the join button hangs off
// one: a probe that never ran left teamBrowserFound false, so every meeting
// opened in the default browser, which has no Teams session, and the join
// landed in the lobby as a guest.
test("every Process that reads stdout is actually started", () => {
  var at = src.indexOf("Process {")
  var blocks = 0
  while (at !== -1) {
    var depth = 0
    var end = at + "Process {".length - 1
    for (var i = end; i < src.length; i++) {
      if (src[i] === "{") depth++
      else if (src[i] === "}" && --depth === 0) { end = i; break }
    }
    var block = src.slice(at, end)
    if (block.indexOf("StdioCollector") !== -1) {
      blocks++
      assert.match(block, /running: true/, "a collector nobody starts never fires")
    }
    at = src.indexOf("Process {", end)
  }
  assert.ok(blocks > 0, "no Process with a collector found to check")
})

test("Tab carries the event form from the start time to the end time", () => {
  // The usual flow: type the start, Tab, type the end.
  const slot = name => {
    const at = src.indexOf('slotName: "' + name + '"')
    assert.notEqual(at, -1, "no " + name + " slot")
    return src.slice(at, at + 800)
  }
  assert.match(slot("startTime"), /nextSlot: "endTime"/)
  assert.match(slot("endTime"), /prevSlot: "startTime"/)
  assert.ok(src.indexOf("Qt.Key_Backtab") !== -1, "Shift+Tab has to come back")
  // A field whose editing starts from code has to take the focus too, and it
  // is seeded before it does.
  const hookAt = src.indexOf("onEditingChanged: {")
  assert.notEqual(hookAt, -1, "no onEditingChanged hook")
  const hook = src.slice(hookAt, hookAt + 600)
  assert.match(hook, /if \(editing\)/)
  assert.match(hook, /slotEdit\.text = root\.seedForSlot/)
  assert.match(hook, /forceActiveFocus/)
})

test("WallClock and resync are wired on BarWidget and Panel", () => {
  const barSrc = fs.readFileSync(path.join(__dirname, "..", "BarWidget.qml"), "utf8")
  assert.ok(src.indexOf("SystemClock {") === -1, "Panel.qml still uses SystemClock")
  assert.ok(barSrc.indexOf("SystemClock {") === -1, "BarWidget.qml still uses SystemClock")
  assert.ok(src.indexOf("WallClock {") !== -1, "Panel.qml missing WallClock")
  assert.ok(barSrc.indexOf("WallClock {") !== -1, "BarWidget.qml missing WallClock")
  assert.ok(src.indexOf("function resync()") !== -1, "Panel.qml missing resync()")
  assert.ok(barSrc.indexOf("function resync()") !== -1, "BarWidget.qml missing resync()")
  const ipcMatches = barSrc.match(/function resync\(\): void \{ root\.broadcast\("resync"\) \}/g) || []
  assert.equal(ipcMatches.length, 2, "expected resync() IPC handler on both omarchy.clock and mailbox.clock")
})

if (require.main === module || process.argv[1] && process.argv[1].endsWith("panel-static.test.js")) {
  // node --test prints its own summary; this token is for the gate.
}

process.on("exit", code => {
  if (code === 0) process.stdout.write("PANEL-STATIC-OK\n")
})
