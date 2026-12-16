// The server's open questions as a stack of cards in the window's corner.
// Never modal: no backdrop, no focus taken, no window-wide keys (a Return
// typed into a terminal must not answer "Shut down"). Each stays until it's
// answered here or anywhere else.

import React from 'react';
import type { PromptCard } from './inbox';
import { cx } from '../../../ui/kit';
import { SF } from '../../../ui/icons';
import '../security.css';

export function PromptCards({ cards, onAnswer }: { cards: readonly PromptCard[]; onAnswer: (id: string, choice: number) => void }) {
  return (
    <div className="sec-prompts" role="region" aria-label="Questions from the server" aria-live="assertive">
      {cards.map(c => {
        // Destructive-looking prompts don't offer it as the default.
        const plain = c.buttons[0].toLowerCase().includes('wipe');
        return (
          <div key={c.id} className="sec-prompt" role="alertdialog" aria-modal="false" aria-label={c.title}>
            <div className="sec-prompt-head">
              <SF name="lock.shield" size={22} color="var(--accent)" />
              <div className="sec-alert-text">
                {c.workspace && <div className="sec-prompt-ws truncate">{c.workspace}</div>}
                <div className="sec-alert-title selectable">{c.title}</div>
              </div>
            </div>
            {c.message && <div className="sec-alert-message sec-prompt-message selectable">{c.message}</div>}
            {c.error && <div className="sec-prompt-error">{c.error}</div>}
            <div className={cx('sec-alert-buttons', c.buttons.length > 3 && 'stacked')}>
              {c.buttons.map((b, i) => (
                // The click leaves the focus where the user was typing.
                <button key={i} className={cx('btn', i === 0 && !plain && 'prominent')}
                        onMouseDown={e => e.preventDefault()} onClick={() => onAnswer(c.id, i)}>{b}</button>
              ))}
            </div>
          </div>
        );
      })}
    </div>
  );
}
