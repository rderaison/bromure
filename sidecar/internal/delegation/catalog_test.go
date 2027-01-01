package delegation

import (
	"encoding/json"
	"os"
	"reflect"
	"strings"
	"testing"
)

// swiftLiteral reads the Swift collection literals DelegationMCPCatalog's
// tools are written in: strings, booleans, numbers, arrays and dictionaries.
type swiftLiteral struct {
	t *testing.T
	s string
	i int
}

func (p *swiftLiteral) space() {
	for p.i < len(p.s) {
		rest := p.s[p.i:]
		switch {
		case strings.HasPrefix(rest, "//"):
			if n := strings.IndexByte(rest, '\n'); n >= 0 {
				p.i += n
			} else {
				p.i = len(p.s)
			}
		case strings.HasPrefix(rest, "as [String: Any]"):
			p.i += len("as [String: Any]")
		case strings.ContainsRune(" \t\r\n", rune(rest[0])):
			p.i++
		default:
			return
		}
	}
}

func (p *swiftLiteral) next(c byte) bool {
	p.space()
	if p.i < len(p.s) && p.s[p.i] == c {
		p.i++
		return true
	}
	return false
}

func (p *swiftLiteral) value() any {
	p.t.Helper()
	p.space()
	start := p.i
	switch {
	case p.next('"'):
		for p.i < len(p.s) && p.s[p.i] != '"' {
			if p.s[p.i] == '\\' {
				p.i++
			}
			p.i++
		}
		p.i++
		return p.json(p.s[start:min(p.i, len(p.s))])
	case p.next('['):
		if p.next(':') {
			if !p.next(']') {
				p.t.Fatalf("bad empty dictionary at %d", start)
			}
			return map[string]any{}
		}
		list, dict := []any{}, map[string]any{}
		for !p.next(']') {
			v := p.value()
			if p.next(':') {
				dict[v.(string)] = p.value()
			} else {
				list = append(list, v)
			}
			if !p.next(',') {
				if !p.next(']') {
					p.t.Fatalf("expected , or ] at %d", p.i)
				}
				break
			}
		}
		if len(dict) > 0 {
			return dict
		}
		return list
	default:
		for p.i < len(p.s) && !strings.ContainsRune(",:] \n", rune(p.s[p.i])) {
			p.i++
		}
		return p.json(p.s[start:p.i])
	}
}

// json reads one scalar; Swift's escapes here are JSON's.
func (p *swiftLiteral) json(s string) any {
	p.t.Helper()
	var v any
	if err := json.Unmarshal([]byte(s), &v); err != nil {
		p.t.Fatalf("can't read %q: %v", s, err)
	}
	return v
}

// The embedded catalog is a copy: a tool, an argument or an agent added to
// the Swift one has to reach it.
func TestCatalogMatchesSwift(t *testing.T) {
	src, err := os.ReadFile("../../../Sources/AgentCoding/DelegationMCPCatalog.swift")
	if os.IsNotExist(err) {
		t.Skip("no Swift sources beside the sidecar")
	} else if err != nil {
		t.Fatal(err)
	}
	const head = "static let tools: [[String: Any]] ="
	_, body, ok := strings.Cut(string(src), head)
	if !ok {
		t.Fatalf("%q isn't in the Swift catalog", head)
	}
	want, _ := (&swiftLiteral{t: t, s: body}).value().([]any)
	var got []any
	if err := json.Unmarshal(Tools(), &got); err != nil {
		t.Fatal(err)
	}
	if len(want) == 0 || len(got) != len(want) {
		t.Fatalf("%d tools here, %d in Swift", len(got), len(want))
	}
	for i := range want {
		if !reflect.DeepEqual(got[i], want[i]) {
			t.Errorf("tool %d differs from Swift's\n got: %v\nwant: %v", i, got[i], want[i])
		}
	}

	_, text, ok := strings.Cut(string(src), "static let instructions = \"\"\"\n")
	if !ok {
		t.Fatal("no instructions in the Swift catalog")
	}
	text, _, _ = strings.Cut(text, "\n    \"\"\"")
	lines := strings.Split(text, "\n")
	for i := range lines {
		lines[i] = strings.TrimPrefix(lines[i], "    ")
	}
	text = strings.ReplaceAll(strings.Join(lines, "\n"), "\\\n", "")
	if strings.TrimSpace(Instructions()) != strings.TrimSpace(text) {
		t.Errorf("instructions differ from Swift's\n got: %q\nwant: %q", Instructions(), text)
	}
}
