const test = require("node:test")
const assert = require("node:assert/strict")
const fs = require("node:fs")
const path = require("node:path")

const Model = require("../Model.js")
const { todoAddArgv } = require("../Capture.js")

// 2026-08-23 is a Sunday; fixed now so "friday" etc. are deterministic.
const now = Date.parse("2026-08-23T10:00:00+02:00")
const argv = text => todoAddArgv(text, now, Model)

test("a bare line is still just a title, no due date", () => {
  assert.deepEqual(argv("call the plumber"), ["todo", "add", "--", "call the plumber"])
  assert.equal(argv("   "), null)
})

test("a title starting with a dash stays positional after --", () => {
  assert.deepEqual(argv("--priority high call bank"), ["todo", "add", "--", "--priority high call bank"])
  assert.deepEqual(argv("- call bank"), ["todo", "add", "--", "- call bank"])
})

test("a trailing ! sets priority but keeps the todo loose", () => {
  assert.deepEqual(argv("call the plumber !"),
    ["todo", "add", "--priority", "low", "--", "call the plumber"])
  assert.deepEqual(argv("ship the release !!!"),
    ["todo", "add", "--priority", "high", "--", "ship the release"])
})

test("a named day rides along as a date-only --due", () => {
  assert.deepEqual(argv("buy milk friday !"),
    ["todo", "add", "--due", "2026-08-28", "--priority", "low", "--", "buy milk"])
  assert.deepEqual(argv("Rechnung zahlen morgen"),
    ["todo", "add", "--due", "2026-08-24", "--", "Rechnung zahlen"])
})

test("a time on the day makes the due a datetime", () => {
  assert.deepEqual(argv("call mom tuesday 18:00"),
    ["todo", "add", "--due", "2026-08-25 18:00", "--", "call mom"])
})

test("a /list in the phrase becomes --list", () => {
  assert.deepEqual(argv("einkaufen morgen /Arbeit"),
    ["todo", "add", "--due", "2026-08-24", "--list", "Arbeit", "--", "einkaufen"])
})

// Model.js is a slice of the calendar widget's, and every line of it has to stay
// that widget's own: two phrase parsers that drift mean Super+N understands
// other words than the entry pane does. Re-copy the functions named in the
// failure from ../mailbox.clock/Model.js.
test("every line of Model.js is the calendar widget's own", () => {
  const lines = p => fs.readFileSync(path.join(__dirname, "..", p), "utf8").split("\n")
  const clock = new Set(lines("../mailbox.clock/Model.js").map(l => l.trim()))
  const ours = lines("Model.js").map(l => l.trim())
  const exportsAt = ours.findIndex(l => l.includes("typeof module"))
  const body = ours.slice(0, exportsAt).filter(l => l && !l.startsWith("//"))
  assert.deepEqual(body.filter(l => !clock.has(l)), [],
    "these lines are not in ../mailbox.clock/Model.js")
})
