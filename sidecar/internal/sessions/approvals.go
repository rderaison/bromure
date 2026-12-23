package sessions

import (
	"github.com/rderaison/bromure/sidecar/internal/settings"
)

// --- approvals -------------------------------------------------------------

func approvalsLevel(tool string) string {
	v := settings.String(settings.ApprovalPrefix+tool, "")
	switch v {
	case "ask", "auto", "full":
		return v
	}
	return "ask"
}

// ApprovalLevels are the levels a tool has (Oh My Pi and Hermes have no
// middle mode).
func ApprovalLevels(tool string) []string {
	if tool == "omp" || tool == "hermes" {
		return []string{"ask", "full"}
	}
	return []string{"ask", "auto", "full"}
}

// SetApprovals saves a level for a tool.
func SetApprovals(tool, level string) error {
	switch level {
	case "ask", "auto", "full":
	default:
		return bad("level must be ask, auto or full")
	}
	if level == "auto" && len(ApprovalLevels(tool)) == 2 {
		return bad("%s has no middle mode", map[string]string{"omp": "Oh My Pi", "hermes": "Hermes"}[tool])
	}
	return settings.Set(settings.ApprovalPrefix+tool, level)
}

// ApprovalFlags are the flags after the agent's command.
func ApprovalFlags(tool string) []string {
	switch level := approvalsLevel(tool); {
	case level == "ask":
		return nil
	case tool == "claude" && level == "auto":
		return []string{"--permission-mode", "auto"}
	case tool == "claude" && level == "full":
		return []string{"--dangerously-skip-permissions"}
	case tool == "grok" && level == "auto":
		return []string{"--permission-mode", "auto"}
	case tool == "grok" && level == "full":
		return []string{"--always-approve"}
	case tool == "kimi" && level == "auto":
		return []string{"--yolo"}
	case tool == "kimi" && level == "full":
		return []string{"--auto"}
	case tool == "omp" && level == "full":
		return []string{"--auto-approve"}
	case tool == "muse" && level == "auto":
		return []string{"--disable-approval"}
	case (tool == "muse" || tool == "hermes") && level == "full":
		return []string{"--yolo"}
	}
	return nil
}

// CodexOverrides are Codex's approval settings as -c overrides.
func CodexOverrides() [][2]string {
	switch approvalsLevel("codex") {
	case "auto":
		return [][2]string{{"approval_policy", "never"}, {"sandbox_mode", "workspace-write"}}
	case "full":
		return [][2]string{{"approval_policy", "never"}, {"sandbox_mode", "danger-full-access"}}
	}
	return nil
}
