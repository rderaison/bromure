import React from 'react';
import { createRoot } from 'react-dom/client';
import '@xterm/xterm/css/xterm.css';
import './ui/theme.css';
import './ui/kit/kit.css';
import { App } from './app/App';

// Screenshot fixtures (`?shot=<name>`, scripts/shot.mjs): a surface on static
// demo data, no server. Loaded on demand; a normal launch never fetches it.
const shot = new URLSearchParams(location.search).get('shot');
const ShotEditor = React.lazy(() => import('./features/editor/ShotFixture').then(m => ({ default: m.ShotFixture })));

createRoot(document.getElementById('root')!).render(
  shot === 'editor' ? <React.Suspense fallback={null}><ShotEditor /></React.Suspense> : <App />);
