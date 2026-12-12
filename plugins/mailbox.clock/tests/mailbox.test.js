const test = require("node:test")
const assert = require("node:assert/strict")
const Model = require("../Model.js")

// Instants are built as wall clock in the machine's own zone, which is what the
// pane reads and writes. Offset or epoch fixtures would pin the suite to one
// zone; the CI runner is UTC.
const at = (day, time) => {
  const [y, m, d] = day.split("-").map(Number)
  const [hh, mm] = (time || "00:00").split(":").map(Number)
  return new Date(y, m - 1, d, hh, mm, 0, 0).getTime()
}

const ROSTER = [
  { count: 1344, kind: "events", name: "Kalender", color: "#CEE7FFFF" },
  { color: "#6600cc", count: 301, kind: "events", name: "Work" },
  { count: 2, kind: "cards", name: "Gesammelte Adressen" },
  { count: 1, internal: true, kind: "events", name: "mailbox-habits" },
  { color: "#FF9500FF", count: 6, kind: "tasks", name: "Aufgaben" }
]

const AGENDA = [
  { all_day: true, calendar: "Work", date: "2026-08-31",
    end: "2026-09-01T00:00:00", id: 1469, recurring: false,
    start: "2026-08-31T00:00:00", summary: "Urlaub",
    time: "all day", uid: "all-day-1" },
  { all_day: false, calendar: "Work", date: "2026-08-31",
    end: "2026-08-31T09:00:00", id: 1488, location: "IILS",
    recurring: false, start: "2026-08-31T08:10:00",
    summary: "Standup https://meet.google.com/abc-defg-hij",
    time: "08:10–09:00", uid: "standup" }
]

const TODOS = [
  { done: false, id: 1796, list: "Aufgaben", summary: "read book", uid: "open-1" },
  { done: false, due: "2026-09-01", id: 1797, list: "Aufgaben",
    summary: "Wäsche", uid: "due-1" },
  { done: false, due: "2026-09-01 17:00", id: 1798, list: "Aufgaben",
    priority: "high", summary: "Abgabe", uid: "deadline-1" },
  { done: true, due: "2026-01-06", id: 1791, list: "Aufgaben",
    status: "COMPLETED", summary: "Pizza", uid: "done-1" }
]

test("the roster keeps event and task collections, never address books or internal ones", () => {
  const roster = Model.mailboxRoster(ROSTER)
  assert.deepEqual(roster.map(c => c.name), ["Kalender", "Work", "Aufgaben"])
  const work = roster.find(c => c.name === "Work")
  assert.equal(work.events, true)
  assert.equal(work.tasks, false)
})

test("the chooser offers calendars for an event and task lists for a todo", () => {
  const roster = Model.mailboxRoster(ROSTER)
  assert.deepEqual(Model.calendarOptions(roster, "event").map(o => o.value),
                   ["Kalender", "Work"])
  assert.deepEqual(Model.calendarOptions(roster, "task").map(o => o.value),
                   ["Aufgaben"])
})

test("an eight-digit colour loses its alpha, or QML paints orange violet", () => {
  const doc = Model.mailboxDocument(Model.mailboxRoster(ROSTER), AGENDA, [], 0)
  assert.equal(doc.events[0].color, "#6600cc")
})

test("agenda rows land on their day, with the time the day shows", () => {
  const doc = Model.mailboxDocument(Model.mailboxRoster(ROSTER), AGENDA, [], 0)
  const byUid = Object.fromEntries(doc.events.map(e => [e.id, e]))
  assert.equal(byUid["all-day-1"].dateKey, "2026-08-31")
  assert.equal(byUid["all-day-1"].start, "2026-08-31")
  assert.equal(byUid["all-day-1"].end, "2026-09-01")
  assert.equal(byUid["all-day-1"].time, "")
  assert.equal(byUid["standup"].time, "08:10")
  assert.equal(byUid["standup"].meetingUrl, "https://meet.google.com/abc-defg-hij")
})

test("tasks keep their day, their hour and their rank, and finished ones are gone", () => {
  const doc = Model.mailboxDocument(Model.mailboxRoster(ROSTER), [], TODOS, 0)
  assert.equal(doc.tasks.length, 3)
  const byUid = Object.fromEntries(doc.tasks.map(t => [t.uid, t]))
  assert.equal(byUid["due-1"].dueKey, "2026-09-01")
  // A due date is a day: no hour to show, so nothing is invented.
  assert.equal(byUid["due-1"].time, "")
  assert.equal(byUid["due-1"].allDay, true)
  assert.equal(byUid["due-1"].priority, "")
  // A deadline keeps the hour it was given, and the rank sorts the bucket.
  assert.equal(byUid["deadline-1"].dueKey, "2026-09-01")
  assert.equal(byUid["deadline-1"].time, "17:00")
  assert.equal(byUid["deadline-1"].allDay, false)
  assert.equal(byUid["deadline-1"].priority, "high")
  assert.equal(byUid["open-1"].dueKey, "")
  assert.ok(doc.tasks.every(t => !t.done))
})

test("agenda rows carry the mirror's numeric id, for edit and delete", () => {
  const doc = Model.mailboxDocument(Model.mailboxRoster(ROSTER), AGENDA, [], 0)
  const byUid = Object.fromEntries(doc.events.map(e => [e.id, e]))
  assert.equal(byUid["all-day-1"].objectId, 1469)
  assert.equal(byUid["standup"].objectId, 1488)
  assert.equal(byUid["standup"].recurring, false)
})

test("clicking a day-list row prefills the entry pane from what the agenda already knows", () => {
  const doc = Model.mailboxDocument(Model.mailboxRoster(ROSTER), AGENDA, [], 0)
  const standup = doc.events.find(e => e.id === "standup")
  const draft = Model.draftFromAgendaEvent(standup)
  assert.equal(draft.title, "Standup https://meet.google.com/abc-defg-hij")
  assert.equal(draft.dateKey, "2026-08-31")
  assert.equal(draft.startTime, "08:10")
  assert.equal(draft.endTime, "09:00")
  assert.equal(draft.endDateKey, null)
  assert.equal(draft.location, "IILS")
  assert.equal(draft.calendarName, "Work")
  assert.equal(draft.allDay, false)

  const urlaub = doc.events.find(e => e.id === "all-day-1")
  const allDayDraft = Model.draftFromAgendaEvent(urlaub)
  assert.equal(allDayDraft.allDay, true)
  // The wire end (2026-09-01) is exclusive; a one-day event has no separate
  // end day to show.
  assert.equal(allDayDraft.endDateKey, null)

  const retreat = Object.assign({}, urlaub, { end: "2026-09-03" })
  const retreatDraft = Model.draftFromAgendaEvent(retreat)
  assert.equal(retreatDraft.endDateKey, "2026-09-02")
})

test("a timed event spanning midnight round-trips to the same end, not a day further", () => {
  const overnight = {
    id: "shift", dateKey: "2026-08-31", allDay: false, calendarName: "Work",
    time: "21:00", start: "2026-08-31T21:00:00", end: "2026-09-01T02:00:00",
    title: "Night shift", location: ""
  }
  const draft = Model.draftFromAgendaEvent(overnight)
  assert.equal(draft.startTime, "21:00")
  assert.equal(draft.endTime, "02:00")
  assert.equal(draft.endDateKey, "2026-09-01")
  // endNextDay is buildQuickAddRequest's own shorthand for the case where
  // there is no explicit end date; the draft already names one, so it must
  // stay false or the built end lands a day past the real one.
  assert.equal(draft.endNextDay, false)

  const built = Model.buildQuickAddRequest(draft, Date.parse("2026-08-31T00:00:00"))
  assert.equal(built.ok, true)
  assert.equal(built.request.endMs, Date.parse("2026-09-01T02:00:00"))
})

test("the rest of the picture arrives from event view: notes, link, alarm, repeat", () => {
  const detail = {
    id: 1488, summary: "Standup", description: "daily sync",
    url: "https://meet.google.com/abc-defg-hij", alarms: [10],
    repeat: "FREQ=WEEKLY;INTERVAL=2"
  }
  const draft = Model.draftFromEventDetail(detail, "2026-08-31")
  assert.equal(draft.description, "daily sync")
  assert.equal(draft.link, "https://meet.google.com/abc-defg-hij")
  assert.equal(draft.alertMinutes, 10)
  assert.deepEqual(draft.recurrence, { freq: "weekly", interval: 2 })

  const bare = Model.draftFromEventDetail({ id: 1488, summary: "Standup" }, "2026-08-31")
  assert.equal(bare.description, null)
  assert.equal(bare.recurrence, null)
})

test("an edit names the object by id and leaves the calendar alone", () => {
  const edit = Model.requestToArgs({
    kind: "event", id: 1488, title: "Standup", startMs: at("2025-08-31", "12:00"),
    endMs: at("2025-08-31", "13:00"), allDay: false, calendarName: "Work", location: "IILS" })
  assert.deepEqual(edit, {
    cmd: ["event", "edit"],
    args: { positional: "1488", title: "Standup",
      start: "2025-08-31 12:00", end: "2025-08-31 13:00", location: "IILS" }
  })
})

test("a delete names only the id", () => {
  assert.deepEqual(
    Model.requestToArgs({ kind: "event", action: "delete", id: 1488 }),
    { cmd: ["event", "delete"], args: { positional: "1488" } })
  assert.equal(Model.requestToArgs({ kind: "event", action: "delete" }), null)
})

test("the link on an agenda row is the one the entry carries", () => {
  const rows = [Object.assign({}, AGENDA[1], {
    summary: "Standup", url: "https://meet.example.org/r?a=1,2" })]
  const doc = Model.mailboxDocument(Model.mailboxRoster(ROSTER), rows, [], 0)
  assert.equal(doc.events[0].meetingUrl, "https://meet.example.org/r?a=1,2")
})

test("meeting links come from the title and the location, hosts first", () => {
  assert.equal(
    Model.meetingUrlIn("Standup https://meet.google.com/abc-defg-hij"),
    "https://meet.google.com/abc-defg-hij")
  assert.equal(
    Model.meetingUrlIn("join https://zoom.us/j/9", "see https://example.com/doc"),
    "https://zoom.us/j/9")
  assert.equal(Model.meetingUrlIn("read https://github.com/meet.the-team/notes"), "")
  assert.equal(
    Model.meetingUrlIn("join https://us02web.zoom.us/meeting/abc/ics?icsToken=tok"),
    "")
})

test("a wire request becomes the daemon's command", () => {
  assert.deepEqual(
    Model.requestToArgs({ kind: "task", title: "Wäsche", calendarName: "Aufgaben", dueMs: null }),
    { cmd: ["todo", "add"], args: { positional: "Wäsche", list: "Aufgaben" } })
  assert.deepEqual(
    Model.requestToArgs({ kind: "complete", id: 1796, done: false }),
    { cmd: ["todo", "undone"], args: { positional: "1796" } })
  const event = Model.requestToArgs({
    kind: "event", title: "Lunch", startMs: at("2025-08-31", "12:00"),
    endMs: at("2025-08-31", "13:00"), allDay: false, calendarName: "Work",
    location: "Cafe", description: "with Ana", link: "https://meet.google.com/abc" })
  assert.deepEqual(event, {
    cmd: ["event", "add"],
    args: {
      positional: "Lunch", start: "2025-08-31 12:00", end: "2025-08-31 13:00",
      calendar: "Work", location: "Cafe", notes: "with Ana",
      // A link is a link, not a line of the description.
      url: "https://meet.google.com/abc"
    }
  })
  const allDay = Model.requestToArgs({
    kind: "event", title: "Urlaub", startMs: at("2025-08-31"),
    endMs: at("2025-09-02"), allDay: true })
  assert.equal(allDay.args.start, "2025-08-31")
  assert.equal(allDay.args.end, "2025-09-02")
  assert.equal(allDay.args.all_day, true)
})

test("the rule, the reminder and the rank reach the daemon", () => {
  const repeating = Model.requestToArgs({
    kind: "event", title: "Standup", startMs: at("2025-08-31", "12:00"),
    endMs: at("2025-08-31", "13:00"),
    alertMinutes: 15, recurrence: { freq: "weekly", interval: 2 } })
  assert.equal(repeating.args.repeat, "FREQ=WEEKLY;INTERVAL=2")
  assert.equal(repeating.args.alarm, "15")

  // Every week is a rule without an interval, and a frequency nothing can read
  // back is no rule at all.
  assert.equal(Model.repeatRule({ freq: "daily", interval: 1 }), "FREQ=DAILY")
  assert.equal(Model.repeatRule({ freq: "fortnightly", interval: 1 }), "")
  assert.equal(Model.repeatRule(null), "")

  const timed = Model.requestToArgs({
    kind: "task", title: "Abgabe", dueMs: at("2025-08-31", "17:30"), dueHasTime: true, priority: 1 })
  assert.deepEqual(timed.args,
    { positional: "Abgabe", due: "2025-08-31 17:30", priority: "high" })

  // A due date without an hour stays a date: "by Friday" is not a promise
  // about midnight.
  const dated = Model.requestToArgs({ kind: "task", title: "Rechnung", dueMs: at("2025-08-31") })
  assert.equal(dated.args.due, "2025-08-31")
  assert.equal(dated.args.priority, undefined)
  assert.deepEqual([1, 5, 9, null].map(Model.priorityWord), ["high", "medium", "low", ""])
})

test("a tick names the todo by id, and an untick undoes it", () => {
  assert.deepEqual(
    Model.requestToArgs({ kind: "complete", id: 1796, done: true }),
    { cmd: ["todo", "done"], args: { positional: "1796" } })
  assert.deepEqual(
    Model.requestToArgs({ kind: "complete", id: 1796, done: false }),
    { cmd: ["todo", "undone"], args: { positional: "1796" } })
  assert.equal(Model.requestToArgs({ kind: "complete", done: true }), null)
})

test("a todo edit names the id and sends every field the pane can hold", () => {
  const full = Model.requestToArgs({
    kind: "task", id: 1796, title: "Abgabe", dueMs: at("2025-08-31", "17:30"),
    dueHasTime: true, priority: 1, description: "letzte Fassung",
    link: "https://example.com/doc" })
  assert.deepEqual(full, {
    cmd: ["todo", "edit"],
    args: {
      positional: "1796", title: "Abgabe", due: "2025-08-31 17:30",
      priority: "high", notes: "letzte Fassung", url: "https://example.com/doc"
    }
  })

  // Blank priority and link go out as "none" so a cleared field clears; an
  // untouched due is simply not named.
  const cleared = Model.requestToArgs({
    kind: "task", id: 1796, title: "Abgabe", dueMs: null, priority: null, link: null })
  assert.deepEqual(cleared.args, { positional: "1796", title: "Abgabe", priority: "none", url: "none" })

  assert.deepEqual(
    Model.requestToArgs({ kind: "task", action: "delete", id: 1796 }),
    { cmd: ["todo", "drop"], args: { positional: "1796" } })
})

test("draftFromTask fills the pane from a chip, timed and undated", () => {
  const timed = Model.draftFromTask({
    id: 1796, title: "Abgabe", calendarName: "Aufgaben", priority: "high",
    dueKey: "2026-09-01", time: "17:00" })
  assert.equal(timed.title, "Abgabe")
  assert.equal(timed.dateKey, "2026-09-01")
  assert.equal(timed.startTime, "17:00")
  assert.equal(timed.priority, "high")
  assert.equal(timed.editingId, "1796")

  const undated = Model.draftFromTask({ id: 5, title: "Someday", dueKey: "", time: "" })
  assert.equal(undated.startTime, null)
  assert.equal(undated.allDay, true)

  const detail = Model.draftFromTaskDetail({ description: "notes", url: "https://example.com" })
  assert.equal(detail.description, "notes")
  assert.equal(detail.link, "https://example.com")
})
