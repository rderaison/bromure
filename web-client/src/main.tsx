import React from 'react';
import { createRoot } from 'react-dom/client';
import '@xterm/xterm/css/xterm.css';
import './ui/theme.css';
import './ui/kit/kit.css';
import { App } from './app/App';
import './app/appearance';

// Dev / shot only (`?shot=<name>`, scripts/shot.mjs): a surface over fixture
// data, no server. Each is loaded on demand; a normal launch never fetches one.
const shot = new URLSearchParams(location.search).get('shot');
const root = createRoot(document.getElementById('root')!);
if (shot?.startsWith('inbox')) {
  import('./features/inbox/shots').then(m => root.render(<m.InboxShot which={shot} />));
} else if (shot === 'chat-indicators' || shot === 'switchboard') {
  import('./features/stage/chat/ChatShots').then(({ ChatShot }) => root.render(<ChatShot which={shot} />));
} else if (shot === 'editor') {
  import('./features/editor/ShotFixture').then(({ ShotFixture }) => root.render(<ShotFixture />));
} else {
  root.render(<App />);
}
