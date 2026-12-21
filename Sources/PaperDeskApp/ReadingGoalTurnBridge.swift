import Foundation
import CryptoKit

/// Installs the project-local lifecycle bridge used by external clients.
///
/// The bridge is intentionally kept in each paper project. It reads the
/// already-generated MCP configuration at runtime, so the packaged helper,
/// library path, paper ID, and document hash remain the source of truth.
enum ReadingGoalTurnBridge {
    private static let scriptName = "paperdesk-reading-goal-turn.py"
    private static let pluginName = "paperdesk-reading-goal-turn.js"
    private static let scriptMarker = "# paperdesk-managed: reading-goal-turn-bridge v1"
    private static let pluginMarker = "// paperdesk-managed: reading-goal-turn-bridge v1"

    static func install(in project: URL) throws {
        let manager = FileManager.default
        let codexRoot = project.appendingPathComponent(".codex", isDirectory: true)
        let hookDirectory = codexRoot.appendingPathComponent("hooks", isDirectory: true)
        try manager.createDirectory(at: hookDirectory, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])

        let scriptURL = hookDirectory.appendingPathComponent(scriptName)
        try installManaged(script: codexHookScript, marker: scriptMarker, at: scriptURL,
                           permissions: 0o700)
        try mergeCodexHooks(at: codexRoot.appendingPathComponent("hooks.json"),
                            script: scriptURL)

        let pluginDirectory = project.appendingPathComponent(".opencode/plugins", isDirectory: true)
        try manager.createDirectory(at: pluginDirectory, withIntermediateDirectories: true,
                                    attributes: [.posixPermissions: 0o700])
        let pluginURL = pluginDirectory.appendingPathComponent(pluginName)
        try installManaged(script: openCodePlugin, marker: pluginMarker, at: pluginURL,
                           permissions: 0o700)
    }

    /// Retry a pending bridge outbox without touching the external client's
    /// conversation. The app can call this from its existing refresh timer;
    /// this method only starts a short-lived helper when this project's state
    /// directory actually contains an outbox or a spooled event.
    static func retryIfNeeded(in project: URL, library: URL, expectedConnector: URL? = nil) {
        let manager = FileManager.default
        let script = project.appendingPathComponent(".codex/hooks", isDirectory: true)
            .appendingPathComponent(scriptName)
        guard manager.isExecutableFile(atPath: script.path),
              let expectedConnector,
              manager.isExecutableFile(atPath: expectedConnector.path),
              let scriptData = try? Data(contentsOf: script),
              scriptData == Data(codexHookScript.utf8),
              let configuredConnector = configuredConnector(in: project),
              configuredConnector.resolvingSymlinksInPath().standardizedFileURL
                == expectedConnector.resolvingSymlinksInPath().standardizedFileURL else { return }
        let roots = [
            project.appendingPathComponent(".paperdesk/reading-goal-turn", isDirectory: true),
            library.appendingPathComponent(".paperdesk/reading-goal-turn", isDirectory: true)
                .appendingPathComponent(projectKey(for: project), isDirectory: true)
        ]
        let hasPending = roots.contains { root in
            if let attributes = try? manager.attributesOfItem(atPath: root.appendingPathComponent("outbox.jsonl").path),
               (attributes[.size] as? NSNumber)?.intValue ?? 0 > 0 {
                return true
            }
            guard let files = try? manager.contentsOfDirectory(at: root.appendingPathComponent("pending", isDirectory: true),
                                                               includingPropertiesForKeys: nil) else { return false }
            return !files.isEmpty
        }
        guard hasPending else { return }
        let process = Process()
        process.executableURL = script
        process.arguments = ["retry"]
        process.currentDirectoryURL = project
        process.standardInput = FileHandle(forReadingAtPath: "/dev/null")
        process.standardOutput = FileHandle(forWritingAtPath: "/dev/null")
        process.standardError = FileHandle(forWritingAtPath: "/dev/null")
        try? process.run()
    }

    private static func configuredConnector(in project: URL) -> URL? {
        let config = project.appendingPathComponent(".codex/config.toml")
        guard let lines = try? String(contentsOf: config, encoding: .utf8).split(whereSeparator: \.isNewline) else {
            return nil
        }
        var active = false
        for line in lines {
            let value = line.trimmingCharacters(in: .whitespacesAndNewlines)
            if value.hasPrefix("[") {
                active = value == "[mcp_servers.paperdesk]"
                continue
            }
            guard active, value.hasPrefix("command = ") else { continue }
            let raw = String(value.dropFirst("command = ".count))
            guard let data = raw.data(using: .utf8),
                  let command = try? JSONDecoder().decode(String.self, from: data),
                  !command.isEmpty else { return nil }
            return URL(fileURLWithPath: command)
        }
        return nil
    }

    private static func projectKey(for project: URL) -> String {
        let path = project.resolvingSymlinksInPath().standardizedFileURL.path
        return SHA256.hash(data: Data(path.utf8)).map { String(format: "%02x", $0) }.joined().prefix(24).description
    }

    private static func installManaged(script: String, marker: String, at url: URL,
                                       permissions: Int) throws {
        let manager = FileManager.default
        if manager.fileExists(atPath: url.path),
           let existing = try? String(contentsOf: url, encoding: .utf8) {
            let generatedHeader = existing.split(whereSeparator: \.isNewline).prefix(2)
                .contains { $0.trimmingCharacters(in: .whitespacesAndNewlines) == marker }
            if !generatedHeader {
                // A same-named file may be user-authored. Never replace it.
                return
            }
        }
        try Data(script.utf8).write(to: url, options: .atomic)
        try manager.setAttributes([.posixPermissions: permissions], ofItemAtPath: url.path)
    }

    /// Add our hooks without replacing hooks the user already has. Invalid
    /// user JSON is left untouched and retried on a later project refresh.
    private static func mergeCodexHooks(at url: URL, script: URL) throws {
        let manager = FileManager.default
        var root: [String: Any] = [:]
        var oldData: Data?
        if manager.fileExists(atPath: url.path) {
            guard let data = try? Data(contentsOf: url),
                  let object = try? JSONSerialization.jsonObject(with: data),
                  let decoded = object as? [String: Any] else { return }
            oldData = data
            root = decoded
        }
        if let existingHooks = root["hooks"], !(existingHooks is [String: Any]) { return }
        var hooks = root["hooks"] as? [String: Any] ?? [:]
        func shellQuote(_ value: String) -> String {
            "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
        }
        let commandPrefix = shellQuote(script.standardizedFileURL.path)
        let definitions: [(String, String)] = [
            ("UserPromptSubmit", commandPrefix + " user_prompt_submit"),
            ("Stop", commandPrefix + " stop")
        ]
        for (event, command) in definitions {
            var groups = hooks[event] as? [[String: Any]] ?? []
            if hooks[event] != nil && hooks[event] as? [[String: Any]] == nil { continue }
            let alreadyInstalled = groups.contains { group in
                guard let handlers = group["hooks"] as? [[String: Any]] else { return false }
                return handlers.contains { ($0["type"] as? String) == "command"
                    && ($0["command"] as? String) == command }
            }
            guard !alreadyInstalled else { continue }
            let handler: [String: Any] = [
                "type": "command", "command": command,
                "async": event == "Stop", "timeout": 3
            ]
            if let index = groups.firstIndex(where: { $0["hooks"] is [[String: Any]] }) {
                var group = groups[index]
                var handlers = group["hooks"] as? [[String: Any]] ?? []
                handlers.append(handler)
                group["hooks"] = handlers
                groups[index] = group
            } else {
                groups.append(["hooks": [handler]])
            }
            hooks[event] = groups
        }
        root["hooks"] = hooks
        let data = try JSONSerialization.data(withJSONObject: root,
                                              options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        guard data != oldData else { return }
        try data.write(to: url, options: .atomic)
        if oldData == nil {
            try manager.setAttributes([.posixPermissions: 0o600], ofItemAtPath: url.path)
        }
    }

    // MARK: - Project resources

    /// The script is dependency-free and fail-open. Hooks enqueue a lifecycle
    /// event locally, then try the already-bound paperdesk-mcp over stdio.
    private static let codexHookScript = #"""
#!/usr/bin/env python3
# paperdesk-managed: reading-goal-turn-bridge v1
import hashlib
import json
import os
import re
import select
import subprocess
import sys
import tempfile
import time
from pathlib import Path

MAX_QUESTION = 20_000
MAX_ANSWER = 100_000
MAX_TURN = 512
MAX_CONVERSATION = 512
MAX_PENDING = 2_048
last_start_receipt = None


def project_root():
    return Path(__file__).resolve().parents[2]


def root_paths():
    root = project_root()
    # Keep durable delivery state beside the PaperDesk library when the
    # generated connector exposes it. This prevents a project's outbox from
    # becoming a tracked source file while retaining a project-local fallback
    # for hand-written test configurations.
    state_dir = root / ".paperdesk" / "reading-goal-turn"
    connection = connector(root)
    if connection:
        try:
            arguments = connection[1:]
            library_index = arguments.index("--library")
            library = Path(arguments[library_index + 1]).expanduser()
            project_key = hashlib.sha256(str(root).encode("utf-8")).hexdigest()[:24]
            state_dir = library / ".paperdesk" / "reading-goal-turn" / project_key
        except (ValueError, IndexError, OSError):
            pass
    return root, state_dir, state_dir / "outbox.jsonl", state_dir / "state.json", state_dir / ".lock"


def disabled():
    return os.environ.get("PAPERDESK_BACKGROUND_READING_GOAL") == "1"


def clean(value, limit):
    if value is None:
        return None
    value = str(value).strip()
    return value[:limit] if value else None


def read_json(path, default):
    try:
        with path.open("r", encoding="utf-8") as handle:
            value = json.load(handle)
        return value
    except (OSError, ValueError, TypeError):
        return default


def atomic_json(path, value):
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    fd, temporary = tempfile.mkstemp(prefix=".tmp-", dir=str(path.parent))
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            json.dump(value, handle, ensure_ascii=False, separators=(",", ":"))
            handle.write("\n")
        os.replace(temporary, path)
    finally:
        try:
            os.unlink(temporary)
        except FileNotFoundError:
            pass


def acquire_lock(path, timeout=0.25):
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            path.mkdir(mode=0o700)
            return True
        except FileExistsError:
            try:
                if time.time() - path.stat().st_mtime > 30:
                    path.rmdir()
                    continue
            except OSError:
                pass
            time.sleep(0.05)
        except OSError:
            return False
    return False


def release_lock(path):
    try:
        path.rmdir()
    except OSError:
        pass


def toml_connection(path):
    try:
        lines = path.read_text(encoding="utf-8").splitlines()
    except OSError:
        return None
    active = False
    command = None
    args = None
    for line in lines:
        stripped = line.strip()
        if stripped.startswith("["):
            active = stripped == "[mcp_servers.paperdesk]"
            continue
        if not active or "=" not in stripped:
            continue
        key, raw = stripped.split("=", 1)
        key = key.strip()
        if key not in ("command", "args"):
            continue
        try:
            parsed = json.loads(raw.strip())
        except (ValueError, TypeError):
            parsed = None
            if key == "command":
                match = re.fullmatch(r'"((?:\\.|[^"\\])*)"', raw.strip())
                if match:
                    try:
                        parsed = json.loads('"' + match.group(1) + '"')
                    except ValueError:
                        parsed = None
        if key == "command" and isinstance(parsed, str):
            command = parsed
        if key == "args" and isinstance(parsed, list) and all(isinstance(item, str) for item in parsed):
            args = parsed
    return [command] + args if command and args is not None else None


def connector(root):
    connection = toml_connection(root / ".codex" / "config.toml")
    if connection:
        return connection
    try:
        config = json.loads((root / "opencode.json").read_text(encoding="utf-8"))
        entry = (config.get("mcp") or {}).get("paperdesk")
        command = entry.get("command") if isinstance(entry, dict) else None
        if isinstance(command, list) and command and all(isinstance(item, str) for item in command):
            return command
    except (OSError, ValueError, TypeError):
        pass
    return None


def rpc_call(command, arguments):
    global last_start_receipt
    initialize = {
        "jsonrpc": "2.0", "id": 1, "method": "initialize",
        "params": {
            "protocolVersion": "2025-06-18", "capabilities": {},
            "clientInfo": {"name": "paperdesk-reading-goal-bridge", "version": "1"}
        }
    }
    initialized = {"jsonrpc": "2.0", "method": "notifications/initialized"}
    request = {
        "jsonrpc": "2.0", "id": 2, "method": "tools/call",
        "params": {"name": "reading_goal_turn", "arguments": arguments}
    }
    payload = "\n".join(json.dumps(item, ensure_ascii=False, separators=(",", ":"))
                      for item in (initialize, initialized, request)) + "\n"
    process = None
    try:
        process = subprocess.Popen(command, cwd=str(project_root()), stdin=subprocess.PIPE,
                                   stdout=subprocess.PIPE, stderr=subprocess.DEVNULL, text=True)
        process.stdin.write(payload)
        process.stdin.close()
        # UserPromptSubmit is synchronous so the model can see the current
        # turn before it starts. Keep the best-effort delivery short; the
        # durable outbox is already safe if PaperDesk is offline.
        deadline = time.monotonic() + 2.5
        response = None
        while time.monotonic() < deadline:
            ready, _, _ = select.select([process.stdout], [], [], max(0.05, deadline - time.monotonic()))
            if not ready:
                continue
            line = process.stdout.readline()
            if not line:
                break
            try:
                value = json.loads(line)
            except ValueError:
                continue
            if value.get("id") == 2:
                response = value
                break
        if response is None:
            process.kill()
            process.wait(timeout=1)
            return False, "no MCP response"
        try:
            process.wait(timeout=1)
        except subprocess.TimeoutExpired:
            process.kill()
            process.wait(timeout=1)
        if "error" in response:
            return False, str(response.get("error"))
        result = response.get("result") or {}
        structured = result.get("structuredContent") or {}
        if structured.get("status") == "start_required":
            return False, "start_required"
        if result.get("isError") is True:
            return False, "reading_goal_turn returned an error"
        if (arguments.get("phase") == "start"
                and structured.get("status") == "started"
                and structured.get("snapshot_id")):
            last_start_receipt = (event_key(arguments), structured["snapshot_id"])
        return True, None
    except (OSError, ValueError, subprocess.SubprocessError) as error:
        if process is not None:
            try:
                process.kill()
            except OSError:
                pass
        return False, str(error)


def load_outbox(path):
    entries = []
    try:
        for line in path.read_text(encoding="utf-8").splitlines():
            try:
                value = json.loads(line)
            except ValueError:
                continue
            if isinstance(value, dict) and value.get("key") and isinstance(value.get("event"), dict):
                entries.append(value)
    except OSError:
        pass
    return entries


def save_outbox(path, entries):
    path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    if not entries:
        try:
            path.unlink()
        except FileNotFoundError:
            pass
        return
    fd, temporary = tempfile.mkstemp(prefix=".tmp-outbox-", dir=str(path.parent))
    try:
        os.fchmod(fd, 0o600)
        with os.fdopen(fd, "w", encoding="utf-8") as handle:
            for entry in entries:
                handle.write(json.dumps(entry, ensure_ascii=False, separators=(",", ":")) + "\n")
        os.replace(temporary, path)
    finally:
        try:
            os.unlink(temporary)
        except FileNotFoundError:
            pass


def stable_hash(*values):
    return hashlib.sha256("\0".join(value or "" for value in values).encode("utf-8")).hexdigest()[:24]


def fallback_key(client, conversation, question):
    return "fallback-" + stable_hash(client, conversation, question)


def fallback_turn(client, conversation, question, state, reserve=True):
    """Return a repeat-safe turn id for clients that expose no turn id.

    A duplicate start while the same turn is still active reuses that turn.
    Once a terminal event has been observed, an identical next question gets
    a new sequence number.  The non-reserving path is used only before the
    lock is acquired, so a spooled event still carries a stable id even when
    another hook is currently updating state.
    """
    base = fallback_key(client, conversation, question)
    active_map = state.setdefault("active", {})
    if not isinstance(active_map, dict):
        active_map = {}
        state["active"] = active_map
    active = active_map.get(conversation) or {}
    if (active.get("turn_id") and not active.get("terminal")
            and active.get("question") == question
            and (active.get("fallback_key") == base
                 or str(active.get("turn_id")).startswith(
                     client + ":" + conversation + ":" + base))):
        return active["turn_id"], base
    if not reserve:
        entropy = stable_hash(base, str(time.time_ns()), str(os.getpid()))[:12]
        raw = base + "-" + entropy
        return namespaced_turn(client, conversation, raw, question), base
    sequences = state.setdefault("fallback_sequences", {})
    if not isinstance(sequences, dict):
        sequences = {}
        state["fallback_sequences"] = sequences
    try:
        sequence = int(sequences.get(base, 0)) + 1
    except (TypeError, ValueError):
        sequence = 1
    sequences[base] = sequence
    raw = base if sequence == 1 else base + "-" + str(sequence)
    return namespaced_turn(client, conversation, raw, question), base


def namespaced_turn(client, conversation, raw_turn, question):
    conversation = clean(conversation, MAX_CONVERSATION) or "unknown"
    raw_turn = clean(raw_turn, MAX_TURN)
    if raw_turn and raw_turn.startswith(client + ":"):
        return raw_turn
    raw_turn = raw_turn or fallback_key(client, conversation, question)
    return clean(client + ":" + conversation + ":" + raw_turn, MAX_TURN) or client + ":fallback"


def event_key(event):
    return "|".join(str(event.get(key) or "") for key in ("client", "turn_id", "phase"))


def event_correlation(event):
    return (event.get("client", ""), event.get("conversation_id", ""), event.get("turn_id", ""))


def terminal_event(event):
    return event.get("phase") in ("finish", "cancel")


def ordered_lifecycle(entries):
    """Move a pending start before a terminal event for the same turn.

    Hook processes can spool start and finish independently while the lock is
    busy.  Their filesystem timestamps are usually ordered, but the explicit
    lifecycle ordering here prevents a cancel/finish replay from permanently
    completing a turn before its start is delivered.
    """
    pending = list(entries)
    ordered = []
    while pending:
        entry = pending.pop(0)
        event = entry.get("event") or {}
        if terminal_event(event):
            for index, candidate in enumerate(pending):
                candidate_event = candidate.get("event") or {}
                if candidate_event.get("phase") == "start" \
                        and event_correlation(candidate_event) == event_correlation(event):
                    ordered.append(pending.pop(index))
                    break
        ordered.append(entry)
    return ordered


def active_entry_for_event(event):
    value = {
        "turn_id": event.get("turn_id"),
        "question": event.get("question") or ""
    }
    client = event.get("client", "")
    conversation = event.get("conversation_id", "")
    question = event.get("question") or ""
    base = fallback_key(client, conversation, question)
    prefix = client + ":" + conversation + ":" + base
    if str(event.get("turn_id", "")).startswith(prefix):
        value["fallback_key"] = base
    return value


def delivered(state, key):
    values = state.get("delivered", [])
    return isinstance(values, list) and key in set(values)


def terminal_delivered(state, event):
    for phase in ("finish", "cancel"):
        candidate = dict(event)
        candidate["phase"] = phase
        if delivered(state, event_key(candidate)):
            return True
    return False


def started(state, key):
    values = state.get("started", [])
    return isinstance(values, list) and key in set(values)


def remember_started(state, key):
    previous = state.get("started", [])
    if not isinstance(previous, list):
        previous = []
    values = [value for value in previous if isinstance(value, str) and value != key]
    values.append(key)
    state["started"] = values[-MAX_PENDING:]


def remember_delivered(state, key):
    previous = state.get("delivered", [])
    if not isinstance(previous, list):
        previous = []
    values = [value for value in previous if isinstance(value, str) and value != key]
    values.append(key)
    state["delivered"] = values[-MAX_PENDING:]


def drain(root, outbox_path, state_path, state):
    entries = load_outbox(outbox_path)
    if not entries:
        return
    command = connector(root)
    if not command:
        return
    entries = ordered_lifecycle(entries)
    remaining = []
    for index, entry in enumerate(entries):
        event = entry["event"]
        key = entry["key"]
        if delivered(state, key):
            continue
        ok, error = rpc_call(command, event)
        if not ok and error == "start_required" and event.get("phase") == "finish" and event.get("question"):
            start = {key: value for key, value in event.items() if key != "answer"}
            start["phase"] = "start"
            if rpc_call(command, start)[0]:
                remember_started(state, event_key(start))
                remember_delivered(state, event_key(start))
                ok, error = rpc_call(command, event)
        if not ok and error == "start_required" and terminal_event(event):
            # An exact late terminal event may refer to a turn whose start is
            # no longer recoverable. Do not let that orphan block unrelated
            # newer outbox entries forever; a known frozen turn is handled by
            # the receiver before reaching this branch.
            remember_delivered(state, key)
            continue
        if not ok:
            entry["attempts"] = int(entry.get("attempts", 0)) + 1
            entry["last_error"] = clean(error, 500) or "MCP request failed"
            remaining.append(entry)
            remaining.extend(entries[index + 1:])
            break
        if event.get("phase") == "start":
            remember_started(state, key)
        remember_delivered(state, key)
        if event.get("phase") in ("finish", "cancel"):
            active = state.setdefault("active", {})
            if not isinstance(active, dict):
                active = {}
                state["active"] = active
            conversation = event.get("conversation_id", "")
            if (active.get(conversation) or {}).get("turn_id") == event.get("turn_id"):
                active.pop(conversation, None)
    save_outbox(outbox_path, remaining)
    atomic_json(state_path, state)


def append_event(event, outbox_path, state):
    key = event_key(event)
    if delivered(state, key):
        return
    entries = load_outbox(outbox_path)
    if not any(item.get("key") == key for item in entries):
        entries.append({"key": key, "event": event, "attempts": 0})
        save_outbox(outbox_path, entries)


def spool_event(state_dir, event):
    pending = state_dir / "pending"
    try:
        pending.mkdir(mode=0o700, parents=True, exist_ok=True)
        key = event_key(event)
        suffix = stable_hash(key, str(time.time_ns()), str(os.getpid()))
        path = pending / (suffix + ".json")
        atomic_json(path, {"key": key, "event": event})
    except (OSError, ValueError, TypeError):
        return


def import_spooled(state_dir, outbox_path, state):
    pending = state_dir / "pending"
    try:
        files = sorted(pending.glob("*.json"), key=lambda path: path.stat().st_mtime_ns)
    except OSError:
        return
    records = []
    for path in files:
        value = read_json(path, {})
        event = value.get("event") if isinstance(value, dict) else None
        if isinstance(event, dict):
            records.append((path, event))
        else:
            try:
                path.unlink()
            except OSError:
                pass
    lifecycle = ordered_lifecycle([{"event": event} for _, event in records])
    events = [entry["event"] for entry in lifecycle]
    paths = {id(event): path for path, event in records}
    for event in events:
        key = event_key(event)
        if event.get("phase") == "start":
            remember_started(state, key)
        if not delivered(state, key):
            append_event(event, outbox_path, state)
            if event.get("phase") == "start" and event.get("conversation_id") and event.get("question"):
                if not terminal_delivered(state, event):
                    active = state.setdefault("active", {})
                    if not isinstance(active, dict):
                        active = {}
                        state["active"] = active
                    active[event["conversation_id"]] = active_entry_for_event(event)
            elif terminal_event(event):
                active = state.setdefault("active", {})
                if not isinstance(active, dict):
                    active = {}
                    state["active"] = active
                conversation = event.get("conversation_id", "")
                if (active.get(conversation) or {}).get("turn_id") == event.get("turn_id"):
                    active.pop(conversation, None)
        path = paths.get(id(event))
        try:
            if path:
                path.unlink()
        except OSError:
            pass


def payload_value(payload, *keys):
    for key in keys:
        if payload.get(key) is not None:
            return payload.get(key)
    return None


def build_event(client, phase, payload, state, reserve_fallback=True):
    conversation = clean(payload_value(payload, "conversation_id", "conversationID", "session_id", "sessionID"), MAX_CONVERSATION)
    if not conversation:
        return None
    question = clean(payload_value(payload, "question", "prompt", "text"), MAX_QUESTION)
    answer = clean(payload_value(payload, "answer", "last_assistant_message", "lastAssistantMessage"), MAX_ANSWER)
    if (phase == "start" and not question) or (phase == "finish" and not answer):
        return None
    explicit_turn = clean(payload_value(payload, "turn_id", "turnID"), MAX_TURN)
    message_turn = clean(payload_value(payload, "message_id", "messageID"), MAX_TURN)
    raw_turn = explicit_turn or message_turn
    active = state.setdefault("active", {})
    if not isinstance(active, dict):
        active = {}
        state["active"] = active
    if phase == "start":
        current = active.get(conversation) or {}
        if raw_turn:
            turn = namespaced_turn(client, conversation, raw_turn, question)
            # A repeated start for a terminal explicit turn is a replay, not
            # permission to reopen the turn after its finish/cancel.
            candidate = {"client": client, "conversation_id": conversation, "turn_id": turn}
            if ((current.get("terminal") and current.get("turn_id") == turn)
                    or terminal_delivered(state, candidate)):
                return None
            start_candidate = dict(candidate)
            start_candidate["phase"] = "start"
            if (current.get("turn_id") and current.get("turn_id") != turn
                    and started(state, event_key(start_candidate))):
                # A replay of an older explicit start must not roll the
                # active conversation back to that turn.
                return None
            fallback = None
        elif (current.get("turn_id") and not current.get("terminal")
              and current.get("question") == question):
            turn = current["turn_id"]
            fallback = current.get("fallback_key")
        else:
            turn, fallback = fallback_turn(client, conversation, question, state,
                                           reserve=reserve_fallback)
        active[conversation] = {"turn_id": turn, "question": question or ""}
        if fallback:
            active[conversation]["fallback_key"] = fallback
        remember_started(state, event_key({"client": client, "turn_id": turn, "phase": "start"}))
    else:
        previous = active.get(conversation) or {}
        if previous.get("terminal"):
            # A terminal event is already queued for this active turn.  Do
            # not let a late finish/cancel replay reopen or duplicate it.
            if not explicit_turn or namespaced_turn(client, conversation, explicit_turn,
                                                    question or previous.get("question")) == previous.get("turn_id"):
                return None
        if explicit_turn:
            candidate = namespaced_turn(client, conversation, explicit_turn,
                                        question or previous.get("question"))
            # An old terminal event must never close the newer active turn.
            # `message_id` remains a compatibility hint because Codex stop
            # payloads historically reported a later assistant message id.
            turn = candidate
        else:
            # Prefer the turn id registered at start over the client's later
            # message id. Otherwise a single turn files under two snapshots
            # and the finish event archives a second, uncited answer.
            turn = namespaced_turn(client, conversation,
                                   previous.get("turn_id") or raw_turn,
                                   question or previous.get("question"))
        if not previous and not question and phase == "finish" and not explicit_turn:
            # There is no safe way to synthesize a question for an unknown
            # terminal event. Keeping it would leave a permanently retrying
            # outbox entry that cannot be archived.
            return None
        # An explicit id that differs from the current active turn is an old
        # turn arriving late. Keep its own id and its own question (if any),
        # never borrowing the newer turn's question. The PaperDesk receiver
        # can recover the exact frozen snapshot for a known id.
        if not explicit_turn or not previous or turn == previous.get("turn_id"):
            question = question or clean(previous.get("question"), MAX_QUESTION)
    event = {"phase": phase, "turn_id": turn, "conversation_id": conversation, "client": client}
    if question:
        event["question"] = question
    if answer and phase == "finish":
        event["answer"] = answer
    if phase in ("finish", "cancel") and active.get(conversation, {}).get("turn_id") == turn:
        active[conversation]["terminal"] = True
    return event


def run(client, phase, payload):
    global last_start_receipt
    if disabled():
        return
    last_start_receipt = None
    root, state_dir, outbox_path, state_path, lock_path = root_paths()
    try:
        lock_path.parent.mkdir(mode=0o700, parents=True, exist_ok=True)
    except OSError:
        return
    initial_state = read_json(state_path, {})
    if not isinstance(initial_state, dict):
        initial_state = {}
    pending_event = None if phase == "retry" else build_event(client, phase, payload, initial_state,
                                                               reserve_fallback=False)
    if not acquire_lock(lock_path):
        if pending_event:
            # This path is intentionally independent of the lock: a prompt
            # and a stop event may arrive together while the app is offline.
            spool_event(state_dir, pending_event)
        return
    try:
        state = read_json(state_path, {})
        if not isinstance(state, dict):
            state = {}
        import_spooled(state_dir, outbox_path, state)
        if phase == "retry":
            drain(root, outbox_path, state_path, state)
            return
        event = build_event(client, phase, payload, state, reserve_fallback=True)
        if event:
            append_event(event, outbox_path, state)
            atomic_json(state_path, state)
        drain(root, outbox_path, state_path, state)
        if (phase == "start" and event
                and last_start_receipt and last_start_receipt[0] == event_key(event)):
            snapshot_id = last_start_receipt[1]
            if client == "opencode":
                print(json.dumps({"snapshot_id": snapshot_id}))
            elif client == "codex":
                print(json.dumps({
                    "hookSpecificOutput": {
                        "hookEventName": "UserPromptSubmit",
                        "additionalContext": (
                            "PaperDesk has prepared the reading snapshot for this turn. "
                            "Pass turn_snapshot_id=\"" + snapshot_id
                            + "\" to capture_reading_state before saving the answer."
                        )
                    }
                }, ensure_ascii=False))
    finally:
        release_lock(lock_path)


def main():
    if len(sys.argv) < 2:
        return 0
    action = sys.argv[1]
    try:
        payload = json.load(sys.stdin) if not sys.stdin.isatty() else {}
    except (ValueError, OSError):
        payload = {}
    if not isinstance(payload, dict):
        payload = {}
    if action == "user_prompt_submit":
        run("codex", "start", payload)
    elif action == "stop":
        run("codex", "finish", payload)
    elif action == "retry":
        run("codex", "retry", payload)
    elif action == "opencode":
        phase = payload.pop("phase", None)
        run("opencode", phase or "retry", payload)
    return 0


if __name__ == "__main__":
    sys.exit(main())
"""#

    /// OpenCode has a native prompt hook and a native session event stream.
    /// The compatibility `server` export keeps the same project plugin usable
    /// by older releases without reading global session history.
    private static let openCodePlugin = #"""
// paperdesk-managed: reading-goal-turn-bridge v1
import { spawn } from "node:child_process"
import { join } from "node:path"

const SCRIPT = "paperdesk-reading-goal-turn.py"

function textOf(value) {
  if (typeof value === "string") return value
  if (Array.isArray(value)) return value.map(textOf).filter(Boolean).join("")
  if (!value || typeof value !== "object") return ""
  for (const key of ["text", "content", "parts", "message", "output"]) {
    if (value[key] !== undefined) {
      const text = textOf(value[key])
      if (text) return text
    }
  }
  return ""
}

// Only visible answer text belongs in the archived discussion. Reasoning,
// tool and step parts can also contain ⟦n⟧ markers and citation bookkeeping;
// folding them into the answer mixes that markup into the saved reply.
function answerTextOf(value) {
  if (typeof value === "string") return value
  if (Array.isArray(value)) {
    return value.map(answerTextOf).filter(Boolean).join("\n\n")
  }
  if (!value || typeof value !== "object") return ""
  const wrapper = value.type === "message" || value.type === "assistant_message"
  if (value.type !== undefined && value.type !== "text" && !wrapper) return ""
  for (const key of ["parts", "content", "message", "info"]) {
    if (value[key] !== undefined) {
      const text = answerTextOf(value[key])
      if (text) return text
    }
  }
  return !wrapper && typeof value.text === "string" ? value.text : ""
}

function mergedAnswer(previous, next) {
  if (!previous) return next
  if (!next || next === previous || next.startsWith(previous)) return next || previous
  // A late, shorter update should not truncate an answer already collected
  // from a completed text part.
  if (previous.startsWith(next) || previous.endsWith(next)) return previous
  // Part updates without an id are normally streamed chunks. Preserve their
  // visible text in arrival order rather than replacing the earlier chunk.
  return previous + next
}

function dataOf(event) {
  return event?.properties ?? event?.data ?? {}
}

function sessionIDOf(data, info, allowRecordID = false) {
  const direct = data?.sessionID ?? data?.sessionId ?? data?.session_id
    ?? info?.sessionID ?? info?.sessionId ?? info?.session_id
    ?? data?.session?.sessionID ?? data?.session?.sessionId ?? data?.session?.id
    ?? data?.properties?.sessionID ?? data?.properties?.sessionId
  if (direct) return direct
  // Session lifecycle events often carry the session record as `info` or as
  // `data.session`. Message ids must never be mistaken for session ids, so
  // only use a bare `id` for an explicitly recognised session event.
  return allowRecordID ? (info?.id ?? data?.session?.id ?? data?.id ?? "") : ""
}

function parentSessionIDOf(value) {
  if (!value || typeof value !== "object") return ""
  return value.parentID ?? value.parentId ?? value.parent_id
    ?? value.parentSessionID ?? value.parentSessionId ?? value.parent_session_id ?? ""
}

function messageOf(data) {
  return data?.info ?? data?.message ?? data?.item ?? data?.part ?? {}
}

function runBridge(directory, payload) {
  const script = join(directory || process.cwd(), ".codex", "hooks", SCRIPT)
  const expectsReceipt = payload.phase === "start"
  try {
    const child = spawn(script, ["opencode"], {
      cwd: directory || process.cwd(),
      env: process.env,
      stdio: ["pipe", expectsReceipt ? "pipe" : "ignore", "ignore"],
      detached: true,
    })
    child.on("error", () => {})
    child.stdin.on("error", () => {})
    child.stdin.end(JSON.stringify(payload))
    child.unref()
    if (expectsReceipt) {
      return new Promise((resolve) => {
        let text = ""
        const timer = setTimeout(() => resolve(undefined), 1800)
        child.stdout.setEncoding("utf8")
        child.stdout.on("data", (chunk) => { if (text.length < 2048) text += chunk })
        child.on("error", () => { clearTimeout(timer); resolve(undefined) })
        child.on("close", () => {
          clearTimeout(timer)
          try {
            const id = JSON.parse(text).snapshot_id
            resolve(typeof id === "string" && id.startsWith("project-turn-") ? id : undefined)
          } catch (_) {
            resolve(undefined)
          }
        })
      })
    }
  } catch (_) {
    // Missing helper is fail-open; the normal MCP client remains usable.
  }
}

function makeEmitter(directory, client) {
  const active = new Map()
  // A message parent is a previous message, not a parent session. Only a
  // verified session record can authorize fallback archiving. If the SDK
  // cannot identify this session, ordinary MCP tools remain available.
  const sessionStates = new Map()
  const sessionLookups = new Map()
  const rememberSession = (id, record) => {
    if (!id || record?.id !== id) return false
    if (parentSessionIDOf(record)) {
      sessionStates.set(id, "child")
      active.delete(id)
    } else if (!sessionStates.has(id)) {
      sessionStates.set(id, "root")
    }
    return true
  }
  const lookupSession = async (id) => {
    if (!client?.session?.get) return
    for (const params of [{ sessionID: id }, { path: { id }, query: { directory } }]) {
      try {
        const response = await client.session.get(params)
        if (!response?.error && rememberSession(id, response?.data ?? response)) return
      } catch (_) {
        // Try the other SDK signature.
      }
    }
  }
  const classifySession = async (id) => {
    if (!id) return "unknown"
    if (!sessionStates.has(id)) {
      if (!sessionLookups.has(id)) {
        sessionLookups.set(id, lookupSession(id).finally(() => sessionLookups.delete(id)))
      }
      await sessionLookups.get(id)
    }
    return sessionStates.get(id) ?? "unknown"
  }

  const rememberStart = async (sessionID, messageID, question) => {
    if (!sessionID || !question || (await classifySession(sessionID)) !== "root") return
    const turnID = messageID ? `opencode:${sessionID}:${messageID}` : undefined
    const current = active.get(sessionID)
    if (current?.terminal && turnID && current.turn_id === turnID) return
    const sameTurn = Boolean(current?.turn_id && !current?.terminal
      && ((turnID && current.turn_id === turnID)
          || (!turnID && current.question === question)))
    const newTurn = !sameTurn
    const effectiveTurnID = turnID || (sameTurn ? current.turn_id : undefined)
    const reportedQuestion = question || (sameTurn ? current.question || "" : "")
    const receipt = sameTurn && current.question === reportedQuestion ? current.receipt : runBridge(directory, {
      phase: "start", conversation_id: sessionID,
      turn_id: effectiveTurnID, question: reportedQuestion,
    })
    active.set(sessionID, {
      turn_id: effectiveTurnID,
      message_id: messageID,
      question: reportedQuestion,
      answer: newTurn ? "" : (current?.answer || ""),
      answer_parts: newTurn ? [] : (current?.answer_parts || []),
      terminal: false,
      receipt,
    })
  }
  const rememberAnswer = (sessionID, answer, partID = undefined, complete = false) => {
    if (!answer || !active.has(sessionID)) return
    const current = active.get(sessionID)
    if (complete) {
      const previous = current.answer || ""
      if (previous && previous.startsWith(answer) && answer.length < previous.length) return
      active.set(sessionID, { ...current, answer, answer_parts: [] })
      return
    }
    if (partID) {
      const parts = Array.isArray(current.answer_parts) ? current.answer_parts.slice() : []
      const index = parts.findIndex((part) => part.id === partID)
      const oldText = index >= 0 ? parts[index].text : ""
      if (oldText && oldText.startsWith(answer) && answer.length < oldText.length) return
      if (index >= 0) parts[index] = { id: partID, text: answer }
      else parts.push({ id: partID, text: answer })
      active.set(sessionID, {
        ...current, answer: parts.map((part) => part.text).filter(Boolean).join("\n\n"),
        answer_parts: parts,
      })
      return
    }
    active.set(sessionID, { ...current, answer: mergedAnswer(current.answer || "", answer) })
  }
  const finish = async (sessionID, phase = "finish") => {
    if (!sessionID) return
    if ((await classifySession(sessionID)) !== "root") {
      active.delete(sessionID)
      return
    }
    const current = active.get(sessionID)
    if (!current) {
      runBridge(directory, { phase, conversation_id: sessionID })
      return
    }
    if (phase === "finish" && !current.answer) return
    current.terminal = true
    runBridge(directory, {
      phase, conversation_id: sessionID, turn_id: current.turn_id,
      question: current.question, answer: phase === "finish" ? current.answer : undefined,
    })
    // The queued payload contains the explicit turn id. Removing it now lets
    // an identical next prompt create a new local turn even if delivery is
    // retried later.
    active.delete(sessionID)
  }
  const currentTurn = (sessionID) => active.get(sessionID)
  const attachCaptureReceipt = async (tool, sessionID, input) => {
    const captureTools = ["paperdesk_capture_reading_state", "mcp__paperdesk__capture_reading_state",
      "paperdesk.capture_reading_state"]
    if (!captureTools.includes(tool)
        || !input || typeof input !== "object" || input.turn_snapshot_id) return
    if ((await classifySession(sessionID)) !== "root") return
    const receipt = active.get(sessionID)?.receipt
    if (!receipt) return
    const id = await receipt
    if (id && active.get(sessionID)?.receipt === receipt) input.turn_snapshot_id = id
  }
  const handle = async (event) => {
    const data = dataOf(event)
    const info = messageOf(data)
    const sessionEvent = typeof event?.type === "string" && event.type.startsWith("session.")
    const sessionID = sessionIDOf(data, info, sessionEvent)
    if (event?.type === "session.created" || event?.type === "session.updated") {
      rememberSession(sessionID, data?.session ?? data?.info ?? data)
    }
    const messageID = data?.messageID ?? data?.messageId ?? info?.id ?? info?.messageID
    const role = info?.role ?? data?.role
    const text = textOf(info?.text ?? info?.content ?? info?.parts ?? data?.text)
    if (event?.type === "message.updated" || event?.type === "message.part.updated") {
      if (role === "user") await rememberStart(sessionID, messageID, text)
      if (role === "assistant") {
        const part = data?.part ?? info
        const visible = answerTextOf(part)
        const partID = data?.partID ?? data?.partId ?? part?.id ?? part?.partID ?? part?.partId
        rememberAnswer(sessionID, visible,
          event?.type === "message.updated" ? undefined : partID,
          event?.type === "message.updated")
      }
      return
    }
    if (event?.type === "session.idle" || event?.type === "session.execution.succeeded") {
      await finish(sessionID)
      return
    }
    if (event?.type === "session.status" && (data?.status?.type ?? data?.status) === "idle") {
      await finish(sessionID)
      return
    }
    if (["session.error", "session.execution.failed", "session.execution.interrupted"].includes(event?.type)) {
      await finish(sessionID, "cancel")
      return
    }
    if (event?.type === "server.connected") runBridge(directory, { phase: "retry" })
  }
  const setAnswer = (sessionID, answer) => rememberAnswer(sessionID, answer, undefined, true)
  return { handle, start: rememberStart, answer: setAnswer, finish, current: currentTurn,
    attachCaptureReceipt,
    isReaderSession: async (sessionID) => (await classifySession(sessionID)) === "root"
  }
}

async function latestAssistantAnswer(client, sessionID, directory, userMessageID) {
  if (!client?.session?.messages && !client?.session?.context || !sessionID) return ""
  try {
    const result = client.session.messages
      ? await client.session.messages({ path: { id: sessionID }, query: { directory, limit: 50 } })
      : await client.session.context({ sessionID })
    const rows = result?.data ?? result
    if (!Array.isArray(rows)) return ""
    const assistantRows = [...rows].reverse().filter((row) => (row?.info ?? row?.message ?? row)?.role === "assistant")
    const related = userMessageID
      ? assistantRows.filter((row) => {
          const info = row?.info ?? row?.message ?? row
          return (info.parentID ?? info.parentId) === userMessageID
        })
      : assistantRows
    for (const row of related) {
      const text = answerTextOf(row)
      if (text) return text
    }
  } catch (_) {
    // The answer is optional. A subsequent event can still retry the outbox.
  }
  return ""
}

async function legacyPlugin(context = {}) {
  const emitter = makeEmitter(context.directory || process.cwd(), context.client)
  return {
    "chat.message": async (input, output) => {
      const question = textOf(output?.parts ?? output?.message)
      await emitter.start(input.sessionID ?? input.sessionId, input.messageID ?? input.messageId, question)
    },
    "tool.execute.before": async (input, output) =>
      emitter.attachCaptureReceipt(input.tool, input.sessionID ?? input.sessionId,
        output.args ?? output.input ?? output.arguments),
    event: async ({ event }) => {
      const data = dataOf(event)
      const info = messageOf(data)
      const sessionID = sessionIDOf(data, info, typeof event?.type === "string" && event.type.startsWith("session."))
      if (event?.type === "session.idle" || event?.type === "session.execution.succeeded"
          || (event?.type === "session.status" && (data?.status?.type ?? data?.status) === "idle")) {
        if (!(await emitter.isReaderSession(sessionID))) return
        const turn = emitter.current(sessionID)
        if (!turn) return
        const answer = await latestAssistantAnswer(context.client, sessionID, context.directory,
          turn.message_id)
        if (emitter.current(sessionID)?.receipt !== turn.receipt) return
        if (answer) emitter.answer(sessionID, answer)
      }
      await emitter.handle(event)
    },
  }
}

export const PaperDeskReadingGoalTurn = legacyPlugin

export default {
  id: "paperdesk-reading-goal-turn",
  async setup(ctx) {
    const emitter = makeEmitter(ctx.location?.directory || process.cwd(), ctx)
    await ctx.session.hook("prompt", async (event) => {
      const question = textOf(event.prompt?.text)
      await emitter.handle({
        type: "message.updated",
        properties: {
          sessionID: event.sessionID ?? event.sessionId,
          messageID: event.messageID ?? event.messageId,
          info: { id: event.messageID, role: "user", text: question },
        },
      })
    })
    if (ctx.tool?.hook) {
      await ctx.tool.hook("execute.before", (event) =>
        emitter.attachCaptureReceipt(event.tool,
          event.context?.sessionID ?? event.context?.sessionId ?? event.sessionID ?? event.sessionId,
          event.input))
    }
    const controller = new AbortController()
    void (async () => {
      try {
        for await (const event of ctx.event.subscribe({ signal: controller.signal })) {
          const data = dataOf(event)
          const info = messageOf(data)
          const sessionID = sessionIDOf(data, info, typeof event?.type === "string" && event.type.startsWith("session."))
          if (event?.type === "session.idle" || event?.type === "session.execution.succeeded"
              || (event?.type === "session.status" && (data?.status?.type ?? data?.status) === "idle")) {
            if (!(await emitter.isReaderSession(sessionID))) continue
            const turn = emitter.current(sessionID)
            if (!turn) continue
            const answer = await latestAssistantAnswer(ctx, sessionID, ctx.location?.directory,
              turn.message_id)
            if (emitter.current(sessionID)?.receipt !== turn.receipt) continue
            if (answer) emitter.answer(sessionID, answer)
          }
          await emitter.handle(event)
        }
      } catch (_) {
        // Plugin unloads and aborted streams are expected.
      }
    })()
    return () => controller.abort()
  },
  async server(context) {
    return legacyPlugin(context)
  },
}
"""#
}
