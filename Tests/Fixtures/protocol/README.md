# Protocol fixtures

What every implementation of a Bromure host must answer alike: the Mac
Sidecar (`Sources/AgentHost`), the Windows Sidecar (`sidecar/`), and
Bromure AC. Plain data; each implementation has a test that reads these
files. A case that is wrong is changed here, for all of them.

Read by `Tests/AgentCodingTests/Sidecar/ProtocolFixtureTests.swift` and by
`sidecar/internal/{sessions,worktrees}/fixtures_test.go`; `menu.json` also by
`web-client/test/menu-fixtures.test.ts`.

- `menu.json`: a tab's screen as plain text (`tmux capture-pane -p`), the
  agent in it (`null`: not known), and whether a menu or an approval is
  `open`: nothing may be typed then.
- `foreground-agent.json`: `commands` is a process's command line and the
  agent it is (`null`: none; `windows`: a Windows path, for hosts that have
  them). `terminals` is a tab's processes, those in the foreground marked,
  and the agent in front: only that one may be typed into.
- `muse-hook.json`: a Muse Code session's hook events in order (`env`: the
  variables Muse gives the hook), the `messages` each adds to the copy of the
  conversation kept in Claude's format, and the `signal` it is (`null`:
  none). A subagent's events carry its parent's session id. Also read by
  `sidecar/internal/muse`, and run through the guest's script by
  `Tests/AgentCodingTests/MuseCodeTests.swift`.
- `branch-names.json`: names that may be given to git (`safe`) or not
  (`unsafe`); `slugs`, the branch and folder name made from a title;
  `runSlugs`, the ones a caller may choose itself.
- `merge-landed.json`: whether a branch's merge has landed. Each case is a
  repository with `main` and a branch in a checkout of its own: `committed`,
  the branch has a commit of its own; `merged`, that was then brought into
  `main`; `uncommitted`, its checkout holds a new file; `target`, the branch
  asked about; `tipKnown`, whether the branch's commit when the merge began
  is given. The answer is the same for a merge and a squash.
