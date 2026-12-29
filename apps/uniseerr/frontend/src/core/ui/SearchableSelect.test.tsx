import { render, screen } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { useState } from 'react';
import { describe, expect, it } from 'vitest';
import { SearchableSelect } from '@uniseerr/arr-ui/primitives';

function ControlledSelect() {
  const [value, setValue] = useState('');
  return (
    <SearchableSelect
      ariaLabel="Source filter"
      placeholder="All Sources"
      clearable
      options={[
        { value: '', label: 'All Sources' },
        { value: 'tmdb', label: 'TMDB', group: 'Built-in' },
        { value: 'anilist', label: 'AniList', group: 'Built-in' },
        { value: 'custom', label: 'Custom Catalog', group: 'Extensions', description: 'Manga source' },
      ]}
      value={value}
      onChange={setValue}
    />
  );
}

describe('SearchableSelect', () => {
  it('filters options, supports keyboard navigation, selects, and clears', async () => {
    const user = userEvent.setup();
    render(<ControlledSelect />);

    const trigger = screen.getByRole('button', { name: 'Source filter' });
    await user.click(trigger);

    const searchInput = screen.getByRole('combobox', { name: 'Search Source filter' });
    expect(screen.getByText('Built-in')).toBeInTheDocument();
    await user.type(searchInput, 'manga');
    expect(screen.getByRole('option', { name: /Custom Catalog/i })).toBeInTheDocument();
    expect(screen.queryByRole('option', { name: 'TMDB' })).not.toBeInTheDocument();

    await user.keyboard('{Enter}');
    expect(trigger).toHaveTextContent('Custom Catalog');

    await user.click(screen.getByRole('button', { name: 'Clear selection' }));
    expect(trigger).toHaveTextContent('All Sources');
  });
});
