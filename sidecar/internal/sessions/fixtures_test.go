package sessions

import (
	"encoding/json"
	"os"
	"testing"

	"github.com/rderaison/bromure/sidecar/internal/panes"
)

// The cases every host answers alike (Tests/Fixtures/protocol).
func fixture(t *testing.T, name string, into any) {
	t.Helper()
	data, err := os.ReadFile("../../../Tests/Fixtures/protocol/" + name)
	if err == nil {
		err = json.Unmarshal(data, into)
	}
	if err != nil {
		t.Fatal(err)
	}
}

func TestMenuFixtures(t *testing.T) {
	var cases []struct {
		Name, Agent, Screen string
		Open                bool
	}
	fixture(t, "menu.json", &cases)
	for _, c := range cases {
		if MenuOpen(c.Screen, c.Agent) != c.Open {
			t.Errorf("%s: open = %v", c.Name, !c.Open)
		}
	}
}

func TestForegroundAgentFixtures(t *testing.T) {
	var f struct {
		Commands  []struct{ Command, Agent string }
		Terminals []struct {
			Name, Agent string
			Processes   []struct {
				Command    string
				Foreground bool
			}
		}
	}
	fixture(t, "foreground-agent.json", &f)
	for _, c := range f.Commands {
		if got := AgentTool(c.Command); got != c.Agent {
			t.Errorf("%s: %q, want %q", c.Command, got, c.Agent)
		}
	}
	for _, c := range f.Terminals {
		var procs []panes.Proc
		for i, p := range c.Processes {
			procs = append(procs, panes.Proc{PID: 10 + i, Window: 2, Args: p.Command, Foreground: p.Foreground})
		}
		if got := ForegroundAgent(procs, 2); got != c.Agent {
			t.Errorf("%s: %q, want %q", c.Name, got, c.Agent)
		}
	}
}
