import React from 'react';
import { createRoot } from 'react-dom/client';
import '@xterm/xterm/css/xterm.css';
import './ui/theme.css';
import './ui/kit/kit.css';
import { App } from './app/App';
import './app/appearance';

// Dev / shot only: a surface over fixture data, no server (see ChatShots.tsx).
const shot = new URLSearchParams(location.search).get('shot');
const root = createRoot(document.getElementById('root')!);
if (shot === 'chat-indicators' || shot === 'switchboard') {
  import('./features/stage/chat/ChatShots').then(({ ChatShot }) => root.render(<ChatShot which={shot} />));
} else {
  root.render(<App />);
}
