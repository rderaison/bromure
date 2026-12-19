// AgentInterrupt.swift + BeautifiedSessionView.screenShowsBusy: which key
// stops the agent (what its busy line says, else what its kind takes), and
// whether the pane still shows it busy (Stop presses once more after 1.5 s).

/** The last 14 lines with something on them, as Swift's split drops empties. */
const tail = (screen: string) => screen.split(/\r\n|\r|\n/).filter(l => l.length).slice(-14);

export function interruptKey(screen: string, agent?: string): 'C-c' | 'Escape' {
  for (const raw of tail(screen).reverse()) {
    const l = raw.trim().toLowerCase();
    if (l.includes('ctrl+c to interrupt') || l.includes('ctrl-c to interrupt')) return 'C-c';
    if (l.includes('esc to interrupt')) return 'Escape';
    if (l.endsWith('[stop]')) return 'C-c';   // Grok's busy line
  }
  return agent === 'grok' ? 'C-c' : 'Escape';
}

export function screenShowsBusy(screen: string): boolean {
  return tail(screen).some(raw => {
    const l = raw.trim().toLowerCase();
    return l.endsWith('[stop]') || l.includes('esc to interrupt') || l.includes('ctrl+c to interrupt') || l.includes('ctrl-c to interrupt');
  });
}

/** The second press waits this long. */
export const SECOND_STOP_MS = 1500;
