#!/usr/bin/env node
// Small regression harness for the project-local OpenCode bridge. It extracts
// the generated plugin from the Swift source and runs it with a mock client.
// No PaperDesk process, database, model request, or user data is touched.

import assert from "node:assert/strict"
import fs from "node:fs"
import path from "node:path"
import { fileURLToPath } from "node:url"

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), "..")
const swift = fs.readFileSync(path.join(root, "Sources/PaperDeskApp/ReadingGoalTurnBridge.swift"), "utf8")
const declaration = '    private static let openCodePlugin = #"""'
const declarationStart = swift.indexOf(declaration)
assert.notEqual(declarationStart, -1, "OpenCode plugin declaration is missing")
const bodyStart = swift.indexOf("\n", declarationStart) + 1
const bodyEnd = swift.indexOf("\n\"\"\"#", bodyStart)
assert.notEqual(bodyEnd, -1, "OpenCode plugin body is not terminated")
const raw = swift.slice(bodyStart, bodyEnd)
const start = raw.indexOf("function textOf")
const end = raw.indexOf("async function latestAssistantAnswer")
assert.ok(start >= 0 && end > start, "bridge helpers are missing")

globalThis.SCRIPT = "paperdesk-reading-goal-turn.py"
globalThis.join = (...parts) => parts.join("/")
let bridgeStarts = 0
globalThis.spawn = () => {
  bridgeStarts += 1
  const listeners = new Map()
  return {
    stdin: { on() {}, end() {} },
    stdout: {
      setEncoding() {},
      on(name, callback) {
        if (name === "data") queueMicrotask(() => callback('{"snapshot_id":"project-turn-test"}'))
      },
    },
    on(name, callback) {
      listeners.set(name, callback)
      if (name === "close") queueMicrotask(callback)
    },
    unref() {},
  }
}
eval(`${raw.slice(start, end)}\nglobalThis.makeTestEmitter = makeEmitter`)

const client = {
  session: {
    get: async ({ sessionID }) => ({
      data: sessionID === "child" ? { id: "child", parentID: "root" } : { id: sessionID },
    }),
  },
}
const emitter = globalThis.makeTestEmitter(root, client)
await emitter.handle({ type: "session.created", properties: { session: { id: "child", parentID: "root" } } })
await emitter.handle({
  type: "message.updated",
  properties: { sessionID: "child", messageID: "child-user", info: { id: "child-user", role: "user", text: "child" } },
})
await emitter.handle({
  type: "message.updated",
  properties: { sessionID: "child", messageID: "child-answer", info: { id: "child-answer", role: "assistant", text: "answer" } },
})
await emitter.handle({ type: "session.idle", properties: { sessionID: "child" } })
assert.equal(emitter.current("child"), undefined, "sub-agent session entered the reader archive")
assert.equal(bridgeStarts, 0, "sub-agent session started a bridge event")

await emitter.handle({
  type: "message.updated",
  properties: {
    sessionID: "root",
    messageID: "root-user",
    // This is a message parent, not a session parent.
    info: { id: "root-user", parentID: "previous-message", role: "user", text: "root" },
  },
})
assert.ok(emitter.current("root"), "root session was mistaken for a child")
const captureInput = {}
await emitter.attachCaptureReceipt("paperdesk_capture_reading_state", "root", captureInput)
assert.equal(captureInput.turn_snapshot_id, "project-turn-test", "turn snapshot was not attached")
assert.equal(bridgeStarts, 1, "root session did not create exactly one start event")

const assigned = { turn_snapshot_id: "explicit", goal_assignment: "none" }
await emitter.attachCaptureReceipt("paperdesk_capture_reading_state", "root", assigned)
assert.deepEqual(assigned, { turn_snapshot_id: "explicit", goal_assignment: "none" })

// A status notification alone does not establish parentage. A late child
// without a session.created event must still be excluded via session.get.
const lateChild = globalThis.makeTestEmitter(root, client)
await lateChild.handle({ type: "session.status", properties: { sessionID: "child", status: { type: "busy" } } })
await lateChild.start("child", "msg-1", "Review")
assert.equal(lateChild.current("child"), undefined)
assert.equal(bridgeStarts, 1)

const legacy = globalThis.makeTestEmitter(root, {
  session: { get: async ({ path }) => path ? { data: { id: path.id } } : { error: "require path" } },
})
await legacy.start("legacy", "msg-first", "Older client")
const olderInput = { goal_assignment: "current" }
await legacy.attachCaptureReceipt("mcp__paperdesk__capture_reading_state", "legacy", olderInput)
assert.deepEqual(olderInput, { goal_assignment: "current", turn_snapshot_id: "project-turn-test" })
assert.equal(bridgeStarts, 2)

const unknown = globalThis.makeTestEmitter(root, {})
await unknown.handle({
  type: "message.updated",
  properties: { sessionID: "unknown", messageID: "unknown-user", info: { id: "unknown-user", role: "user", text: "unknown" } },
})
assert.equal(unknown.current("unknown"), undefined, "unverified session entered the fallback archive")

console.log("OpenCode reading-turn bridge checks passed")
