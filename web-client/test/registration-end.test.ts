import { describe, it, expect } from 'vitest';
import { registrationEnd, MISSED_REGISTRATION_END } from '../src/features/editor/categories/signIn';

describe('registrationEnd (RemoteHostController.applyRegistrationSnapshot)', () => {
  it("reads the run's end from the list, or an older host's single end", () => {
    expect(registrationEnd('r1', { registrationsEnded: [{ id: 'r0', success: true }, { id: 'r1', success: false, message: 'The sign-in was cancelled.' }] }, false))
      .toEqual({ success: false, message: 'The sign-in was cancelled.' });
    expect(registrationEnd('r1', { registrationEnded: { id: 'r1', success: true } }, false)).toEqual({ success: true, message: undefined });
  });
  it('is still going while in flight, or before it was ever seen', () => {
    expect(registrationEnd('r1', { pendingRegistration: { id: 'r1' } }, true)).toBeNull();
    expect(registrationEnd('r1', {}, false)).toBeNull();
    expect(registrationEnd('r1', { registrationsEnded: [{ id: 'other', success: false }] }, false)).toBeNull();
  });
  it('a run seen in flight that vanished without an end is over', () => {
    expect(registrationEnd('r1', { pendingRegistration: null }, true)).toEqual({ success: false, message: MISSED_REGISTRATION_END });
    expect(registrationEnd('r1', { pendingRegistration: { id: 'r2' } }, true)).toEqual({ success: false, message: MISSED_REGISTRATION_END });
  });
});
