import React from 'react';
import { createRoot } from 'react-dom/client';
import '@xterm/xterm/css/xterm.css';
import './ui/theme.css';
import './ui/kit/kit.css';
import { App } from './app/App';

const root = createRoot(document.getElementById('root')!);
// Offscreen board fixtures (`?shot=<name>`), only in a VITE_BOARD_SHOTS=1 build.
const boardShot = import.meta.env.VITE_BOARD_SHOTS ? new URLSearchParams(location.search).get('shot') : null;
if (boardShot) import('./features/boards/shots').then(m => root.render(<m.BoardShot name={boardShot} />));
else root.render(<App />);
