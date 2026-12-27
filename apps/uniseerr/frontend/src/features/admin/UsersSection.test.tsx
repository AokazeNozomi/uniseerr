import { screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, describe, expect, it, vi } from 'vitest';
import type { UserProfile } from '../../core/api/types';
import { renderWithProviders } from '../../test/renderWithAuth';
import { UsersSection } from './UsersSection';

describe('UsersSection', () => {
  afterEach(() => {
    vi.restoreAllMocks();
  });

  it('preserves unsaved quota drafts across refetches and ignores empty/invalid blur without sending 0', async () => {
    const user = userEvent.setup();
    const bob: UserProfile = {
      id: 'u2',
      username: 'bob',
      role: 'user',
      allowAdult: false,
      autoApprove: false,
      quotaLimit: 5,
      enabled: true,
    };
    const patches: Array<Record<string, unknown>> = [];
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (_input, init) => {
      if (init?.method === 'PATCH') {
        patches.push(JSON.parse(String(init.body)) as Record<string, unknown>);
        Object.assign(bob, patches[patches.length - 1]);
        return Response.json(bob);
      }
      return Response.json({ items: [bob] });
    });

    const { queryClient } = renderWithProviders(<UsersSection />);
    const quotaInput = await screen.findByLabelText('Quota for bob');
    expect(quotaInput).toHaveValue(5);

    await user.clear(quotaInput);
    await user.type(quotaInput, '12');

    // Trigger background refetch of admin-users while draft is unsaved.
    await queryClient.refetchQueries({ queryKey: ['admin-users'] });
    expect(quotaInput).toHaveValue(12);

    // Clearing and blurring must revert to the server quota, never PATCH quotaLimit: 0.
    await user.clear(quotaInput);
    await user.tab();
    expect(quotaInput).toHaveValue(5);
    expect(patches).toHaveLength(0);

    // Valid edit sends PATCH and clears draft.
    await user.clear(quotaInput);
    await user.type(quotaInput, '9');
    await user.tab();
    await waitFor(() => expect(patches).toEqual([{ quotaLimit: 9 }]));
  });

  it('disables user controls while a mutation is pending', async () => {
    const user = userEvent.setup();
    let resolvePatch!: (value: Response) => void;
    const bob: UserProfile = {
      id: 'u2',
      username: 'bob',
      role: 'user',
      allowAdult: false,
      autoApprove: false,
      quotaLimit: 5,
      enabled: true,
    };
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (_input, init) => {
      if (init?.method === 'PATCH') {
        return new Promise<Response>((resolve) => {
          resolvePatch = resolve;
        });
      }
      return Response.json({ items: [bob] });
    });

    renderWithProviders(<UsersSection />);
    const adultToggle = await screen.findByLabelText('Allow adult for bob');
    await user.click(adultToggle);

    expect(screen.getByLabelText('Role for bob')).toBeDisabled();
    expect(screen.getByLabelText('Allow adult for bob')).toBeDisabled();
    expect(screen.getByLabelText('Auto-approve for bob')).toBeDisabled();
    expect(screen.getByLabelText('Quota for bob')).toBeDisabled();

    resolvePatch(Response.json({ ...bob, allowAdult: true }));
    await waitFor(() => expect(screen.getByLabelText('Role for bob')).toBeEnabled());
  });
});
