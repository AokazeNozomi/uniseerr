import { fireEvent, render, screen, waitFor } from '@testing-library/react';
import { BookOpen } from 'lucide-react';
import { afterEach, describe, expect, it, vi } from 'vitest';
import { ArrAuthView } from './AuthView';
import { ApiError, requestJson } from './http';
import { Layout } from './Layout';
import { Modal } from './ui';

afterEach(() => {
  vi.restoreAllMocks();
});

describe('Modal', () => {
  it('links aria-labelledby to the title and guards backdrop drag-out', () => {
    const onClose = vi.fn();
    render(
      <Modal title="Extension Details" onClose={onClose}>
        <button type="button">Inside</button>
      </Modal>,
    );

    const dialog = screen.getByRole('dialog');
    const heading = screen.getByRole('heading', { name: 'Extension Details' });
    expect(dialog).toHaveAttribute('aria-labelledby', heading.id);

    // Dragging from inside the modal out onto the backdrop must not close it.
    fireEvent.mouseDown(screen.getByRole('button', { name: 'Inside' }));
    fireEvent.mouseUp(dialog);
    expect(onClose).not.toHaveBeenCalled();

    // Clicking directly on the backdrop closes it.
    fireEvent.mouseDown(dialog);
    fireEvent.mouseUp(dialog);
    expect(onClose).toHaveBeenCalledTimes(1);
  });
});

describe('ArrAuthView', () => {
  it('clears form fields and errors when mode changes', async () => {
    const onSubmitSetup = vi.fn().mockRejectedValue(new Error('Setup failed'));
    const onSubmitLogin = vi.fn();
    const { rerender } = render(
      <ArrAuthView
        appName="Inkarr"
        libraryNoun="manga"
        AppIcon={BookOpen}
        mode="setup"
        onSubmitSetup={onSubmitSetup}
        onSubmitLogin={onSubmitLogin}
        onAuthenticated={vi.fn()}
        formatError={(caught) => (caught instanceof Error ? caught.message : 'Failed')}
      />,
    );

    fireEvent.change(screen.getByLabelText('Username'), { target: { value: 'alice' } });
    fireEvent.change(screen.getByLabelText('Password'), { target: { value: 'supersecret123' } });
    fireEvent.change(screen.getByLabelText('Confirm password'), {
      target: { value: 'supersecret123' },
    });
    fireEvent.click(screen.getByRole('button', { name: 'Create admin account' }));
    await waitFor(() => expect(screen.getByRole('alert')).toHaveTextContent('Setup failed'));

    rerender(
      <ArrAuthView
        appName="Inkarr"
        libraryNoun="manga"
        AppIcon={BookOpen}
        mode="login"
        onSubmitSetup={onSubmitSetup}
        onSubmitLogin={onSubmitLogin}
        onAuthenticated={vi.fn()}
        formatError={(caught) => (caught instanceof Error ? caught.message : 'Failed')}
      />,
    );

    expect(screen.getByLabelText('Username')).toHaveValue('');
    expect(screen.getByLabelText('Password')).toHaveValue('');
    expect(screen.queryByRole('alert')).not.toBeInTheDocument();
  });
});

describe('Layout', () => {
  it('sets aria-current="page" on active tab and calls onSelectTab', () => {
    const onSelectTab = vi.fn();
    render(
      <Layout
        appName="Phonarr"
        AppIcon={BookOpen}
        activeTab="queue"
        onSelectTab={onSelectTab}
        username="admin"
        onLogout={vi.fn()}
      >
        <div>Body</div>
      </Layout>,
    );

    const queueButtons = screen.getAllByRole('button', { name: 'Queue & Requests' });
    for (const button of queueButtons) {
      expect(button).toHaveAttribute('aria-current', 'page');
    }
    const settingsButton = screen.getAllByRole('button', { name: 'Settings' })[0];
    expect(settingsButton).not.toHaveAttribute('aria-current');
    fireEvent.click(settingsButton);
    expect(onSelectTab).toHaveBeenCalledWith('settings');
  });
});

describe('requestJson', () => {
  it('reads JSON error body once and throws ApiError with status, message, and code', async () => {
    const textSpy = vi.fn().mockResolvedValue(
      JSON.stringify({ error: { code: 'TRUST_GATE', message: 'Extension digest mismatch' } }),
    );
    vi.spyOn(globalThis, 'fetch').mockResolvedValue({
      ok: false,
      status: 403,
      text: textSpy,
    } as unknown as Response);

    await expect(requestJson('/api/v1/extensions/test/approve', { method: 'POST' })).rejects.toMatchObject({
      name: 'ApiError',
      status: 403,
      code: 'TRUST_GATE',
      message: 'Extension digest mismatch',
    });
    expect(textSpy).toHaveBeenCalledTimes(1);
  });

  it('falls back to plain text error body via a single read', async () => {
    const textSpy = vi.fn().mockResolvedValue('Bad Gateway');
    vi.spyOn(globalThis, 'fetch').mockResolvedValue({
      ok: false,
      status: 502,
      text: textSpy,
    } as unknown as Response);

    let caught: unknown;
    try {
      await requestJson('/api/v1/queue');
    } catch (error) {
      caught = error;
    }
    expect(caught).toBeInstanceOf(ApiError);
    expect(caught).toMatchObject({ status: 502, message: 'Bad Gateway' });
    expect(textSpy).toHaveBeenCalledTimes(1);
  });
});
