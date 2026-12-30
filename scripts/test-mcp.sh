#!/bin/bash
set -euo pipefail
APP="${1:?Pass the AndroLaunch executable}"
out="$(mktemp)"
trap 'rm -f "$out"' EXIT
printf '%s\n%s\n%s\n' \
  '{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-06-18","capabilities":{},"clientInfo":{"name":"verify","version":"1"}}}' \
  '{"jsonrpc":"2.0","method":"notifications/initialized"}' \
  '{"jsonrpc":"2.0","id":2,"method":"tools/list","params":{}}' \
  | "$APP" --mcp-server > "$out"
python3 - "$out" <<'PY'
import json, sys
lines = [line for line in open(sys.argv[1]) if line.strip()]
assert len(lines) == 2, f"expected 2 MCP responses, got {len(lines)}"
first = json.loads(lines[0])
second = json.loads(lines[1])
assert first["result"]["protocolVersion"] == "2025-06-18", first
assert len(second["result"]["tools"]) == 15, len(second["result"]["tools"])
print("MCP: 15 tools, initialize ok")
PY
