#!/usr/bin/python3
"""A stand-in for the model of Claude Code and Codex: model.py <port> <log> <command>.

Its first answer is one call of the shell tool with the command. After the result of the tool it says "done". It keeps
each request in the log, one JSON for each line, so the test sees what the agent read from its settings.
"""
import http.server
import json
import sys

PORT, LOG, COMMAND = int(sys.argv[1]), sys.argv[2], sys.argv[3]


class Model(http.server.BaseHTTPRequestHandler):
    protocol_version = "HTTP/1.0"

    def log_message(self, *_):
        pass

    def do_GET(self):
        self.send_response(404)
        self.end_headers()

    do_HEAD = do_GET

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])) or b"{}")
        with open(LOG, "a") as f:
            f.write(json.dumps({"path": self.path, "body": body}) + "\n")
        if self.path.startswith("/v1/messages/count_tokens"):
            return self.send("application/json", json.dumps({"input_tokens": 1}))
        events = self.claude(body) if self.path.startswith("/v1/messages") else self.codex(body)
        self.send("text/event-stream", "".join(f"event: {e['type']}\ndata: {json.dumps(e)}\n\n" for e in events))

    def send(self, kind, text):
        self.send_response(200)
        self.send_header("Content-Type", kind)
        self.end_headers()
        self.wfile.write(text.encode())

    def claude(self, body):
        call = any(t["name"] == "Bash" for t in body.get("tools", [])) and "tool_result" not in json.dumps(body["messages"])
        if call:
            block, stop = {"type": "tool_use", "id": "toolu_1", "name": "Bash", "input": {}}, "tool_use"
            delta = {"type": "input_json_delta", "partial_json": json.dumps({"command": COMMAND, "description": "test"})}
        else:
            block, stop = {"type": "text", "text": ""}, "end_turn"
            delta = {"type": "text_delta", "text": "done"}
        usage = {"input_tokens": 1, "output_tokens": 1}
        return [
            {"type": "message_start", "message": {"id": "msg_1", "type": "message", "role": "assistant", "model": body["model"],
                                                  "content": [], "stop_reason": None, "stop_sequence": None, "usage": usage}},
            {"type": "content_block_start", "index": 0, "content_block": block},
            {"type": "content_block_delta", "index": 0, "delta": delta},
            {"type": "content_block_stop", "index": 0},
            {"type": "message_delta", "delta": {"stop_reason": stop, "stop_sequence": None}, "usage": usage},
            {"type": "message_stop"},
        ]

    def codex(self, body):
        names = [t.get("name") for t in body.get("tools", [])]
        if "function_call_output" in json.dumps(body["input"]):
            item = {"type": "message", "role": "assistant", "id": "m1", "content": [{"type": "output_text", "text": "done"}]}
        elif "exec_command" in names:
            item = {"type": "function_call", "id": "f1", "call_id": "c1", "name": "exec_command", "arguments": json.dumps({"cmd": COMMAND, "yield_time_ms": 30000})}
        else:
            item = {"type": "function_call", "id": "f1", "call_id": "c1", "name": "shell_command", "arguments": json.dumps({"command": COMMAND})}
        usage = {"input_tokens": 1, "output_tokens": 1, "total_tokens": 2}
        return [
            {"type": "response.created", "response": {"id": "r1"}},
            {"type": "response.output_item.done", "output_index": 0, "item": item},
            {"type": "response.completed", "response": {"id": "r1", "usage": usage}},
        ]


http.server.ThreadingHTTPServer(("127.0.0.1", PORT), Model).serve_forever()
