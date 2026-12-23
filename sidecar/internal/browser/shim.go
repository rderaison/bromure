package browser

import (
	"bufio"
	"bytes"
	_ "embed"
	"encoding/json"
	"fmt"
	"io"
	"net"
	"net/http"
	"os"
	"time"

	"github.com/rderaison/bromure/sidecar/internal/logx"
	"github.com/rderaison/bromure/sidecar/internal/paths"
)

// Both written by BrowserMCPCatalogTests from
// Sources/AgentCoding/BrowserMCPCatalog.swift.
//
//go:embed catalog_instructions.txt
var instructions string

//go:embed catalog_tools.json
var toolsJSON []byte

const downText = "Bromure Sidecar isn't answering on this computer, and the browser goes through it. Tell your user to check that it's running."

// RunShim is `bromure-sidecar __mcp-browser`: stdin to stdout until the
// agent goes.
func RunShim() int {
	logx.Quiet() // stdout is the MCP stream; keep stderr clean too
	serve(os.Stdin, os.Stdout, func(raw []byte) json.RawMessage { return callSidecar(paths.ControlSocket(), raw) })
	return 0
}

func serve(in io.Reader, out io.Writer, call func([]byte) json.RawMessage) {
	r := bufio.NewReader(in)
	for {
		line, err := r.ReadBytes('\n')
		if reply := answer(line, call); reply != nil {
			if _, werr := out.Write(append(reply, '\n')); werr != nil {
				return
			}
		}
		if err != nil {
			return
		}
	}
}

// answer is the reply to one JSON-RPC message; nil for a notification.
func answer(line []byte, call func([]byte) json.RawMessage) json.RawMessage {
	var msg struct {
		ID     json.RawMessage `json:"id"`
		Method string          `json:"method"`
	}
	if json.Unmarshal(line, &msg) != nil || msg.ID == nil {
		return nil
	}
	result := func(v any) json.RawMessage {
		return encode(map[string]any{"jsonrpc": "2.0", "id": msg.ID, "result": v})
	}
	switch msg.Method {
	case "initialize":
		return result(map[string]any{"protocolVersion": "2025-03-26",
			"serverInfo":   map[string]any{"name": "bromure-browser", "version": "1.0.0"},
			"capabilities": map[string]any{"tools": map[string]any{"listChanged": false}},
			"instructions": instructions})
	case "ping":
		return result(map[string]any{})
	case "tools/list":
		return result(map[string]any{"tools": json.RawMessage(toolsJSON)})
	case "tools/call":
		return call(bytes.TrimSpace(line))
	}
	return encode(map[string]any{"jsonrpc": "2.0", "id": msg.ID,
		"error": map[string]any{"code": -32601, "message": "Method not found"}})
}

func callSidecar(socket string, raw []byte) json.RawMessage {
	if reply, err := post(socket, raw); err == nil {
		return reply
	}
	var msg struct {
		ID json.RawMessage `json:"id"`
	}
	_ = json.Unmarshal(raw, &msg)
	return refusal(msg.ID, downText)
}

func post(socket string, raw []byte) (json.RawMessage, error) {
	c, err := net.DialTimeout("unix", socket, 5*time.Second)
	if err != nil {
		return nil, err
	}
	defer c.Close()
	_ = c.SetDeadline(time.Now().Add(WindowWait + 2*AckWait + ReplyWait + 10*time.Second))
	if _, err := fmt.Fprintf(c, "POST /browser/call HTTP/1.1\r\nContent-Length: %d\r\nConnection: close\r\n\r\n%s", len(raw), raw); err != nil {
		return nil, err
	}
	resp, err := http.ReadResponse(bufio.NewReader(c), nil)
	if err != nil {
		return nil, err
	}
	defer resp.Body.Close()
	body, err := io.ReadAll(resp.Body)
	if err != nil {
		return nil, err
	}
	if resp.StatusCode != 200 || !json.Valid(body) {
		return nil, fmt.Errorf("HTTP %d", resp.StatusCode)
	}
	return bytes.TrimSpace(body), nil
}
