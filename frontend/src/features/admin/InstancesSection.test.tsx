import { QueryClient, QueryClientProvider } from '@tanstack/react-query';
import { render, screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, expect, it, vi } from 'vitest';
import { ToastProvider } from '../../core/ui/ToastProvider';
import { InstancesSection } from './InstancesSection';

afterEach(() => {
  vi.restoreAllMocks();
});

function setup(apiKeySet: boolean, ok = true) {
  const instance = {
    id: 'anime', name: 'Anime', kind: 'scryer', baseUrl: 'https://anime.example.com',
    enabled: true, isDefault: false, apiKeySet,
    lastTestStatus: ok ? 'ok' : 'error',
    lastTestMessage: ok ? 'Connected to Scryer.' : 'Server unavailable',
  };
  vi.spyOn(globalThis, 'fetch').mockImplementation(async (input, init) => {
    if (String(input).endsWith('/anime/test')) {
      return Response.json({ ok, message: instance.lastTestMessage });
    }
    if (init?.method === 'PATCH') {
      instance.apiKeySet = Boolean(JSON.parse(String(init.body)).apiKey);
      return Response.json(instance);
    }
    return Response.json({ items: [instance] });
  });
  render(
    <QueryClientProvider client={new QueryClient()}>
      <ToastProvider><InstancesSection /></ToastProvider>
    </QueryClientProvider>,
  );
  return userEvent.setup();
}

it('keeps the missing-key warning after health success and focuses the write-only field', async () => {
  const user = setup(false);
  const message = 'Scryer health check passed. API key missing.';
  expect(await screen.findByText(message)).toBeVisible();
  expect(screen.queryByText('Connected to Scryer.')).toBeNull();
  await user.click(screen.getByText('Test Connection'));
  await waitFor(() => expect(screen.getAllByText(message)).toHaveLength(2));
  expect(screen.getByText('API key missing')).toBeVisible();
  await user.click(screen.getByText('Add API key'));
  const field = screen.getByLabelText('API Key (write-only)');
  await waitFor(() => expect(field).toHaveFocus());
  expect(field).toHaveAttribute('type', 'password');
  expect(field).toHaveAccessibleDescription(/library sync and requests/);
  await user.type(field, 'test-value');
  await user.click(screen.getByText('Save Changes'));
  expect(await screen.findByText('API Key Set')).toBeVisible();
  expect(screen.queryByText('API key missing')).toBeNull();
  await user.click(screen.getByLabelText('Edit Anime'));
  expect(field).toHaveValue('');
});

it('does not claim a stored key was verified', async () => {
  const user = setup(true);
  await user.click(await screen.findByText('Test Connection'));
  await waitFor(() => expect(screen.getAllByText(/API key not verified/)).toHaveLength(2));
  expect(screen.queryByText('Add API key')).toBeNull();
});

it('shows saved and live failures alongside the missing-key warning', async () => {
  const user = setup(false, false);
  await user.click(await screen.findByText('Test Connection'));
  await waitFor(() => expect(screen.getAllByText('Server unavailable')).toHaveLength(2));
  expect(screen.getByText('API key missing')).toBeVisible();
});
