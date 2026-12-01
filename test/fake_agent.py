#!/usr/bin/env python3
"""Stands in for claude, codex and opencode: the messages their protocols
exchange, as captured from the real programs. Each asks to run a command and
says what it was told, turn after turn, until its input closes."""
import json
import sys


def read():
    line = sys.stdin.readline()
    if not line:
        sys.exit(0)
    return json.loads(line)


def send(message):
    print(json.dumps(message), flush=True)


def said(name, reply, prompt, turn, resumed):
    # Tests that look at what was sent ask for it with ECHO.
    if "ECHO" not in prompt:
        return "%s %s" % (name, reply)
    return "%s #%d%s [%s]" % (name, turn, " resumed" if resumed else "", prompt)


def claude():
    resumed = "--resume" in sys.argv
    if resumed and sys.argv[sys.argv.index("--resume") + 1] == "gone":
        send({"type": "result", "is_error": True, "errors": ["No conversation found with session ID: gone"]})
        return
    turn = 0
    while True:
        message = read()
        if message["type"] == "control_request":
            continue
        asked = message["message"]["content"]
        turn += 1
        print("not json: a stray log line", flush=True)
        if "FAIL" in asked:
            send({"type": "result", "is_error": True, "result": "Claude usage limit reached"})
            continue
        send({"type": "rate_limit_event", "session_id": "sess-claude", "rate_limit_info": {"unifiedWindows": {"five_hour": {"utilization": 0.29, "resetsAt": 4000000000}}}})
        send({"type": "control_request", "request_id": "r1", "request": {"subtype": "can_use_tool", "tool_name": "Bash", "input": {"command": "touch a"}}})
        reply = read()["response"]["response"]["behavior"]
        send({"type": "stream_event", "event": {"type": "content_block_delta", "delta": {"type": "thinking_delta", "thinking": "plan"}}})
        if reply == "allow":
            send({"type": "assistant", "message": {"content": [{"type": "tool_use", "id": "t1", "name": "Bash", "input": {"command": "touch a"}}]}})
            send({"type": "user", "message": {"content": [{"type": "tool_result", "tool_use_id": "t1", "content": [{"type": "text", "text": "made a"}], "is_error": False}]}})
        send({"type": "stream_event", "event": {"type": "content_block_delta", "delta": {"type": "text_delta", "text": said("claude", reply, asked, turn, resumed)}}})
        send({"type": "result", "is_error": False, "usage": {"input_tokens": 3, "cache_read_input_tokens": 4, "output_tokens": 2}})
        if "DIE" in asked:
            sys.exit(0)


def codex():
    made = []
    first = read()
    assert first["method"] == "initialize"
    send({"id": first["id"], "result": {}})
    assert read()["method"] == "initialized"
    turn = 0
    resumed = False
    while True:
        message = read()
        if message["method"] in ("thread/start", "thread/resume"):
            resumed = message["method"] == "thread/resume"
            wanted = message["params"].get("threadId", "")
            if wanted == "gone":
                send({"id": message["id"], "error": {"message": "thread not found"}})
                continue
            made.append(wanted or "sess-codex-%d" % len(made))
            turn = 0
            send({"id": message["id"], "result": {"thread": {"id": made[-1]}}})
            continue
        if message["method"] == "thread/unsubscribe":
            send({"id": message["id"], "result": {}})
            continue
        sandbox = {"readOnly": "read-only", "workspaceWrite": "workspace-write", "dangerFullAccess": "danger-full-access"}[message["params"]["sandboxPolicy"]["type"]]
        prompt = message["params"]["input"][0]["text"]
        turn += 1
        send({"id": message["id"], "result": {}})
        send({"id": 0, "method": "item/commandExecution/requestApproval", "params": {"command": "touch b"}})
        reply = read()["result"]["decision"]
        # Raw reasoning, with no summary: read as it streams.
        send({"method": "item/started", "params": {"item": {"type": "reasoning", "id": "r1", "summary": [], "content": []}}})
        send({"method": "item/reasoning/textDelta", "params": {"delta": "plan", "itemId": "r1"}})
        send({"method": "item/completed", "params": {"item": {"type": "reasoning", "id": "r1", "summary": [], "content": ["plan"]}}})
        if reply == "accept":
            send({"method": "item/started", "params": {"item": {"type": "commandExecution", "id": "c1", "command": "touch b", "status": "inProgress"}}})
            send({"method": "item/completed", "params": {"item": {"type": "commandExecution", "id": "c1", "command": "touch b", "status": "completed", "aggregatedOutput": "made b", "exitCode": 0}}})
        send({"method": "item/agentMessage/delta", "params": {"delta": said("codex", "%s %s" % (reply, sandbox), prompt, turn, resumed)}})
        send({"method": "thread/tokenUsage/updated", "params": {"tokenUsage": {"last": {"inputTokens": 5, "outputTokens": 1}}}})
        send({"method": "account/rateLimits/updated", "params": {"rateLimits": {"primary": {"usedPercent": 15, "windowDurationMins": 300, "resetsAt": 4000000000}, "secondary": {"usedPercent": 49, "windowDurationMins": 10080, "resetsAt": 4000000000}}}})
        send({"method": "turn/completed", "params": {"turn": {"status": "completed"}}})


def opencode():
    first = read()
    send({"jsonrpc": "2.0", "id": first["id"], "result": {}})
    turn = 0
    resumed = False
    made = []
    while True:
        message = read()
        if message["method"] in ("session/new", "session/resume"):
            resumed = message["method"] == "session/resume"
            wanted = message["params"].get("sessionId", "")
            if wanted == "gone":
                send({"jsonrpc": "2.0", "id": message["id"], "error": {"message": "session not found"}})
                continue
            made.append(wanted or "sess-opencode-%d" % len(made))
            turn = 0
            send({"jsonrpc": "2.0", "id": message["id"], "result": {"sessionId": made[-1]}})
            continue
        if message["method"] == "session/close":
            send({"jsonrpc": "2.0", "id": message["id"], "result": {}})
            continue
        if message["method"] == "session/set_config_option":
            send({"jsonrpc": "2.0", "id": message["id"], "result": {}})
            continue
        prompt = message["params"]["prompt"][0]["text"]
        turn += 1
        send({"jsonrpc": "2.0", "id": 0, "method": "session/request_permission", "params": {"toolCall": {"title": "shell", "rawInput": {"command": "touch c"}}, "options": [{"optionId": "y", "kind": "allow_once"}, {"optionId": "n", "kind": "reject_once"}]}})
        reply = read()["result"]["outcome"]["optionId"]
        send({"jsonrpc": "2.0", "method": "session/update", "params": {"update": {"sessionUpdate": "agent_thought_chunk", "content": {"type": "text", "text": "plan"}}}})
        if reply == "y":
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"update": {"sessionUpdate": "tool_call", "toolCallId": "t1", "title": "touch c", "kind": "execute", "status": "pending"}}})
            send({"jsonrpc": "2.0", "method": "session/update", "params": {"update": {"sessionUpdate": "tool_call_update", "toolCallId": "t1", "status": "completed", "content": [{"type": "content", "content": {"type": "text", "text": "made c"}}]}}})
        send({"jsonrpc": "2.0", "method": "session/update", "params": {"update": {"sessionUpdate": "agent_message_chunk", "content": {"type": "text", "text": said("opencode", reply, prompt, turn, resumed)}}}})
        send({"jsonrpc": "2.0", "id": message["id"], "result": {"stopReason": "end_turn", "usage": {"inputTokens": 7, "outputTokens": 3}}})


if "mcp" in sys.argv and "list" in sys.argv:
    print('[{"name":"theirs"}]')
elif "app-server" in sys.argv:
    codex()
elif "acp" in sys.argv:
    opencode()
else:
    claude()
