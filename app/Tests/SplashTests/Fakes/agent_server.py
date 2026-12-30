# A model for AgentHubTests, which prints its port and logs each request. A request that
# offers ask_agent delegates; one that offers a tool of `calc` calls it; one whose last
# message is a tool's result answers with that result.
import json
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer
from pathlib import Path

log = Path(sys.argv[1]) / "requests.jsonl"


def call(name, arguments):
    # In two parts, as a model streams a call.
    text = json.dumps(arguments)
    first = {"index": 0, "id": "call_1", "function": {"name": name, "arguments": text[:4]}}
    second = {"index": 0, "function": {"arguments": text[4:]}}
    return [{"tool_calls": [first]}, {"tool_calls": [second]}]


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_POST(self):
        body = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        if not body.get("stream"):
            self.send_response(404)
            self.send_header("Content-Length", "0")
            self.end_headers()
            return
        with log.open("a") as file:
            file.write(json.dumps(body) + "\n")
        last = body["messages"][-1]
        names = [tool["function"]["name"] for tool in body.get("tools", [])]
        if last["role"] == "tool":
            deltas = [{"content": "Result: " + last["content"]}]
        elif "ask_agent" in names:
            deltas = call("ask_agent", {"agent": "Adder", "task": "Add 2 and 3"})
        elif names:
            deltas = call(names[0], {"a": 2, "b": 3})
        else:
            deltas = [{"content": "No tools"}]
        self.send_response(200)
        self.send_header("Content-Type", "text/event-stream")
        self.end_headers()
        for delta in deltas:
            chunk = {"choices": [{"delta": delta}]}
            self.wfile.write(f"data: {json.dumps(chunk)}\n\n".encode())
        self.wfile.write(b"data: [DONE]\n\n")


server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
print(server.server_port, flush=True)
server.serve_forever()
