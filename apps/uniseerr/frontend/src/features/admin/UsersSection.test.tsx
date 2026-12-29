import { fireEvent, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, describe, expect, it, vi } from 'vitest';
import type { UserProfile } from '../../core/api/types';
import { makeAuthStatus, renderWithAuth } from '../../test/renderWithAuth';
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
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      if (String(input).endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ id: 'a1', username: 'admin', role: 'admin' }));
      }
      if (init?.method === 'PATCH') {
        patches.push(JSON.parse(String(init.body)) as Record<string, unknown>);
        Object.assign(bob, patches[patches.length - 1]);
        return Response.json(bob);
      }
      return Response.json({ items: [bob] });
    });

    const { queryClient } = renderWithAuth(<UsersSection />);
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
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      if (String(input).endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ id: 'a1', username: 'admin', role: 'admin' }));
      }
      if (init?.method === 'PATCH') {
        return new Promise<Response>((resolve) => {
          resolvePatch = resolve;
        });
      }
      return Response.json({ items: [bob] });
    });

    renderWithAuth(<UsersSection />);
    const adultToggle = await screen.findByLabelText('Allow adult for bob');
    await user.click(adultToggle);

    expect(screen.getByLabelText('Role for bob')).toBeDisabled();
    expect(screen.getByLabelText('Allow adult for bob')).toBeDisabled();
    expect(screen.getByLabelText('Auto-approve for bob')).toBeDisabled();
    expect(screen.getByLabelText('Quota for bob')).toBeDisabled();

    resolvePatch(Response.json({ ...bob, allowAdult: true }));
    await waitFor(() => expect(screen.getByLabelText('Role for bob')).toBeEnabled());
  });

  it('commits quota on Enter and shows inline error for invalid non-empty input', async () => {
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
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      if (String(input).endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ id: 'a1', username: 'admin', role: 'admin' }));
      }
      if (init?.method === 'PATCH') {
        patches.push(JSON.parse(String(init.body)) as Record<string, unknown>);
        Object.assign(bob, patches[patches.length - 1]);
        return Response.json(bob);
      }
      return Response.json({ items: [bob] });
    });

    renderWithAuth(<UsersSection />);
    const quotaInput = await screen.findByLabelText('Quota for bob');

    await user.clear(quotaInput);
    await user.type(quotaInput, '-3{Enter}');
    expect(await screen.findByRole('alert')).toHaveTextContent('non-negative integer');
    expect(patches).toHaveLength(0);

    await user.clear(quotaInput);
    await user.type(quotaInput, '14{Enter}');
    await waitFor(() => expect(patches).toEqual([{ quotaLimit: 14 }]));
  });

  it('prevents duplicate Enter+blur PATCH, skips blind retry after failed PATCH, and rejects unsafe integers', async () => {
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
    let shouldFail = true;
    let resolvePendingPatch: ((value: Response) => void) | null = null;
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      if (String(input).endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ id: 'a1', username: 'admin', role: 'admin' }));
      }
      if (init?.method === 'PATCH') {
        const body = JSON.parse(String(init.body)) as Record<string, unknown>;
        patches.push(body);
        if (shouldFail) {
          return new Response(
            JSON.stringify({ error: { code: 'server_error', message: 'Quota save failed' } }),
            { status: 500 },
          );
        }
        return new Promise<Response>((resolve) => {
          resolvePendingPatch = resolve;
        });
      }
      return Response.json({ items: [bob] });
    });

    renderWithAuth(<UsersSection />);
    const quotaInput = await screen.findByLabelText('Quota for bob');

    // Unsafe integer must show inline error and never send PATCH (avoiding Infinity -> null).
    await user.clear(quotaInput);
    await user.type(quotaInput, '99999999999999999999999999{Enter}');
    expect(await screen.findByRole('alert')).toHaveTextContent('non-negative integer');
    expect(patches).toHaveLength(0);

    // Failed PATCH must not re-submit on unrelated blur until edited.
    await user.clear(quotaInput);
    await user.type(quotaInput, '12');
    fireEvent.keyDown(quotaInput, { key: 'Enter' });
    fireEvent.blur(quotaInput);
    await waitFor(() => expect(patches).toHaveLength(1));
    await screen.findByText('Quota save failed');
    fireEvent.blur(quotaInput);
    expect(patches).toHaveLength(1);

    // Editing clears failed-draft suppression; Enter+blur sends only one PATCH while pending.
    shouldFail = false;
    await user.clear(quotaInput);
    await user.type(quotaInput, '15');
    fireEvent.keyDown(quotaInput, { key: 'Enter' });
    fireEvent.blur(quotaInput);
    await waitFor(() => expect(patches).toHaveLength(2));
    expect(patches[1]).toEqual({ quotaLimit: 15 });
    resolvePendingPatch!(Response.json({ ...bob, quotaLimit: 15 }));
  });

  it('invalidates auth-status when an admin updates their own user profile', async () => {
    const user = userEvent.setup();
    const self: UserProfile = {
      id: 'u1',
      username: 'viewer',
      role: 'admin',
      allowAdult: false,
      autoApprove: true,
      quotaLimit: 5,
      enabled: true,
    };
    vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
      if (String(input).endsWith('/api/v1/auth/status')) {
        return Response.json(makeAuthStatus({ id: 'u1', username: 'viewer', role: 'admin' }));
      }
      if (init?.method === 'PATCH') {
        return Response.json({ ...self, autoApprove: false });
      }
      return Response.json({ items: [self] });
    });

    const { queryClient } = renderWithAuth(<UsersSection />);
    const invalidateSpy = vi.spyOn(queryClient, 'invalidateQueries');
    const autoApproveToggle = await screen.findByLabelText('Auto-approve for viewer');
    await user.click(autoApproveToggle);

    await waitFor(() =>
      expect(invalidateSpy).toHaveBeenCalledWith({ queryKey: ['auth-status'] }),
    );
  });
});
