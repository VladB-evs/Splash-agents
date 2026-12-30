# An MCP server with one tool, `add` (AgentHubTests): over stdio, or with `http`, over
# Streamable HTTP, whose port it prints.
import json
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

TOOL = {
    "name": "add",
    "description": "Adds two numbers",
    "inputSchema": {
        "type": "object",
        "properties": {"a": {"type": "number"}, "b": {"type": "number"}},
    },
}


def answer(message):
    method, params = message.get("method"), message.get("params", {})
    if method == "initialize":
        result = {"protocolVersion": params["protocolVersion"], "capabilities": {}}
    elif method == "tools/list":
        result = {"tools": [TOOL]}
    elif method == "tools/call":
        total = params["arguments"]["a"] + params["arguments"]["b"]
        result = {"content": [{"type": "text", "text": f"sum={total}"}]}
    else:
        return {"jsonrpc": "2.0", "id": message["id"], "error": {"code": -32601}}
    return {"jsonrpc": "2.0", "id": message["id"], "result": result}


class Handler(BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_DELETE(self):
        self.send_response(200)
        self.end_headers()

    def do_POST(self):
        message = json.loads(self.rfile.read(int(self.headers["Content-Length"])))
        initialize = message.get("method") == "initialize"
        if self.headers.get("Authorization") != "Bearer secret":
            status = 401
        elif not initialize and self.headers.get("Mcp-Session-Id") != "s1":
            status = 404
        elif "id" not in message:
            status = 202
        else:
            status = 200
        data = b""
        if status == 200:
            data = json.dumps(answer(message)).encode()
        # Tool calls answer as a stream of events, the rest as JSON.
        stream = message.get("method") == "tools/call"
        if stream:
            data = b"event: message\ndata: " + data + b"\n\n"
        self.send_response(status)
        kind = "text/event-stream" if stream else "application/json"
        self.send_header("Content-Type", kind)
        self.send_header("Content-Length", str(len(data)))
        if initialize:
            self.send_header("Mcp-Session-Id", "s1")
        self.end_headers()
        self.wfile.write(data)


if "http" in sys.argv:
    server = ThreadingHTTPServer(("127.0.0.1", 0), Handler)
    print(server.server_port, flush=True)
    server.serve_forever()
else:
    print("a line that is no message", flush=True)
    for line in sys.stdin:
        message = json.loads(line)
        if "id" in message:
            print(json.dumps(answer(message)), flush=True)
