import React from 'react';
import { createRoot } from 'react-dom/client';
import '@xterm/xterm/css/xterm.css';
import './ui/theme.css';
import './ui/kit/kit.css';
import { App } from './app/App';

const root = createRoot(document.getElementById('root')!);
// Dev / shot only: the decisions inbox over its fixture, no server (inbox/shots.tsx).
const inboxShot = new URLSearchParams(location.search).get('shot');
if (inboxShot?.startsWith('inbox')) import('./features/inbox/shots').then(m => root.render(<m.InboxShot which={inboxShot} />));
else root.render(<App />);
