// Screenshot fixtures (`?shot=<name>`, scripts/shot.mjs) for the remote-window
// sheets that need no server: static data only, nothing is sent anywhere.
//   guest-link       "Open a Page from the Workspace?" (GuestLinks.tsx)
//   signin-progress  "Signing in to …" (ModelsShared.SignInProgressSheet)

import React from 'react';
import { GuestLinkSheet } from '../guestlinks/GuestLinks';
import { SignInProgressSheet } from '../editor/categories/ModelsShared';

export function shotFixtureName(): string | null {
  try { return new URLSearchParams(location.search).get('shot'); } catch { return null; }
}

export function RemoteShots({ name }: { name: string }) {
  const none = () => {};
  switch (name) {
    case 'guest-link':
      return <GuestLinkSheet link={{ id: 'shot', url: 'https://example.com/docs/getting-started?ref=workspace', workspace: 'Payments API' }} onAnswer={none} />;
    case 'signin-progress':
      return <SignInProgressSheet name="Nous Portal" hostName="build-server" onHide={none} />;
    default:
      return null;
  }
}
