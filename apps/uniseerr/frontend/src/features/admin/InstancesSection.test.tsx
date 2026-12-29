import { screen, waitFor } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { afterEach, expect, it, vi } from 'vitest';
import { renderWithProviders } from '../../test/renderWithAuth';
import { InstancesSection } from './InstancesSection';

afterEach(() => {
  vi.restoreAllMocks();
});

function setup(apiKeySet: boolean, ok = true) {
  const instance = {
    id: 'anime',
    name: 'Anime',
    kind: 'scryer',
    baseUrl: 'https://anime.example.com',
    enabled: true,
    isDefault: false,
    apiKeySet,
    webhookSecretSet: true,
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
  renderWithProviders(<InstancesSection />);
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
  expect(screen.getByText('Requests require a Scryer API key.')).toBeVisible();
  expect(screen.queryByText(/Library sync and requests require a Scryer API key/)).toBeNull();
  await user.click(screen.getByText('Add API key'));
  const field = screen.getByLabelText('API Key (write-only)');
  await waitFor(() => expect(field).toHaveFocus());
  expect(field).toHaveAttribute('type', 'password');
  expect(field).toHaveAccessibleDescription(/requires an API key for requests\./);
  await user.type(field, 'test-value');
  await user.click(screen.getByText('Save Changes'));
  expect(await screen.findByText('API Key Set')).toBeVisible();
  expect(screen.queryByText('API key missing')).toBeNull();
  await user.click(screen.getByLabelText('Edit Anime'));
  expect(screen.getByLabelText('API Key (write-only)')).toHaveValue('');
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

it('switches webhook secret placeholder on origin change, preserves new edit target mid-save, and disables delete while pending', async () => {
  const user = userEvent.setup();
  let resolvePatch!: (response: Response) => void;
  let resolveDelete!: (response: Response) => void;
  const items = [
    {
      id: 'first',
      name: 'First Instance',
      kind: 'inkarr',
      baseUrl: 'http://first-old:8080',
      enabled: true,
      isDefault: false,
      apiKeySet: true,
      webhookSecretSet: true,
    },
    {
      id: 'second',
      name: 'Second Instance',
      kind: 'phonarr',
      baseUrl: 'http://second:8080',
      enabled: true,
      isDefault: false,
      apiKeySet: false,
      webhookSecretSet: false,
    },
  ];
  vi.spyOn(globalThis, 'fetch').mockImplementation(async (_input, init) => {
    if (init?.method === 'PATCH') {
      return new Promise<Response>((resolve) => {
        resolvePatch = resolve;
      });
    }
    if (init?.method === 'DELETE') {
      return new Promise<Response>((resolve) => {
        resolveDelete = resolve;
      });
    }
    return Response.json({ items });
  });

  renderWithProviders(<InstancesSection />);
  await user.click(await screen.findByRole('button', { name: 'Edit First Instance' }));
  const webhookField = screen.getByLabelText('Webhook Secret (write-only)');
  expect(webhookField).toHaveAttribute('placeholder', 'Stored — leave blank to keep');

  const baseUrlField = screen.getByLabelText('Base URL');
  await user.clear(baseUrlField);
  await user.type(baseUrlField, 'http://first-new:8080');
  expect(webhookField).toHaveAttribute('placeholder', 'Optional HMAC secret');

  await user.click(screen.getByRole('button', { name: 'Save Changes' }));
  await user.click(screen.getByRole('button', { name: 'Edit Second Instance' }));
  resolvePatch(Response.json(items[0]));
  await waitFor(() =>
    expect(screen.getByText('Edit Instance: Second Instance')).toBeVisible(),
  );

  await user.click(screen.getByRole('button', { name: 'Cancel' }));
  await user.click(screen.getByRole('button', { name: 'Delete First Instance' }));
  const confirmButton = await screen.findByRole('button', { name: 'Remove' });
  await user.click(confirmButton);
  expect(confirmButton).toBeDisabled();
  expect(screen.getByRole('button', { name: 'Delete First Instance' })).toBeDisabled();
  expect(screen.getByRole('button', { name: 'Delete Second Instance' })).toBeDisabled();
  resolveDelete(new Response(null, { status: 204 }));
  await waitFor(() =>
    expect(screen.getByRole('button', { name: 'Delete Second Instance' })).toBeEnabled(),
  );
});
