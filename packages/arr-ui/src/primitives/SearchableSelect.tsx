import { Check, ChevronDown, Search, X } from 'lucide-react';
import {
  useEffect,
  useId,
  useMemo,
  useRef,
  useState,
  type KeyboardEvent as ReactKeyboardEvent,
} from 'react';

export interface SearchableSelectOption {
  value: string;
  label: string;
  group?: string;
  description?: string;
  disabled?: boolean;
}

export interface SearchableSelectProps {
  options: ReadonlyArray<SearchableSelectOption>;
  value: string;
  onChange: (value: string) => void;
  placeholder?: string;
  searchPlaceholder?: string;
  emptyMessage?: string;
  ariaLabel?: string;
  id?: string;
  disabled?: boolean;
  clearable?: boolean;
  clearLabel?: string;
  compact?: boolean;
  dropdownAlign?: 'left' | 'right';
  className?: string;
}

interface GroupedOptionSection {
  group: string | null;
  items: Array<{ option: SearchableSelectOption; flatIndex: number }>;
}

export function SearchableSelect({
  options,
  value,
  onChange,
  placeholder = 'Select…',
  searchPlaceholder = 'Search…',
  emptyMessage = 'No matching options.',
  ariaLabel,
  id,
  disabled = false,
  clearable = false,
  clearLabel = 'Clear selection',
  compact = false,
  dropdownAlign = 'left',
  className = '',
}: SearchableSelectProps) {
  const listboxId = useId();
  const containerRef = useRef<HTMLDivElement | null>(null);
  const triggerRef = useRef<HTMLButtonElement | null>(null);
  const searchInputRef = useRef<HTMLInputElement | null>(null);

  const [open, setOpen] = useState(false);
  const [query, setQuery] = useState('');
  const [activeIndex, setActiveIndex] = useState(-1);

  const selectedOption = useMemo(
    () => options.find((option) => option.value === value) ?? null,
    [options, value],
  );

  const filteredOptions = useMemo(() => {
    const normalized = query.trim().toLowerCase();
    if (!normalized) return [...options];
    return options.filter((option) => {
      const haystack = [option.label, option.value, option.group ?? '', option.description ?? '']
        .join(' ')
        .toLowerCase();
      return haystack.includes(normalized);
    });
  }, [options, query]);

  const groupedSections = useMemo<GroupedOptionSection[]>(() => {
    const sections: GroupedOptionSection[] = [];
    const byGroup = new Map<string, GroupedOptionSection>();
    filteredOptions.forEach((option, flatIndex) => {
      const key = option.group ?? '';
      if (!option.group) {
        let ungrouped = byGroup.get('');
        if (!ungrouped) {
          ungrouped = { group: null, items: [] };
          byGroup.set('', ungrouped);
          sections.push(ungrouped);
        }
        ungrouped.items.push({ option, flatIndex });
        return;
      }
      let section = byGroup.get(key);
      if (!section) {
        section = { group: option.group, items: [] };
        byGroup.set(key, section);
        sections.push(section);
      }
      section.items.push({ option, flatIndex });
    });
    return sections;
  }, [filteredOptions]);

  function findNextEnabledIndex(startIndex: number, delta: 1 | -1): number {
    if (filteredOptions.length === 0) return -1;
    for (let step = 1; step <= filteredOptions.length; step += 1) {
      const candidate =
        (startIndex + delta * step + filteredOptions.length) % filteredOptions.length;
      if (!filteredOptions[candidate]?.disabled) {
        return candidate;
      }
    }
    return -1;
  }

  useEffect(() => {
    if (!open) return;
    searchInputRef.current?.focus();
    const selectedIdx = filteredOptions.findIndex(
      (option) => option.value === value && !option.disabled,
    );
    const firstEnabled = filteredOptions.findIndex((option) => !option.disabled);
    setActiveIndex(selectedIdx >= 0 ? selectedIdx : firstEnabled);
    // Reset active item only when opening or when the search filter changes.
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [open, query]);

  useEffect(() => {
    if (!open) return;
    setActiveIndex((current) => {
      if (
        current >= 0 &&
        current < filteredOptions.length &&
        !filteredOptions[current]?.disabled
      ) {
        return current;
      }
      const selectedIdx = filteredOptions.findIndex(
        (option) => option.value === value && !option.disabled,
      );
      if (selectedIdx >= 0) return selectedIdx;
      return filteredOptions.findIndex((option) => !option.disabled);
    });
  }, [open, filteredOptions, value]);

  useEffect(() => {
    if (!open) return;
    const handleMouseDown = (event: MouseEvent) => {
      if (containerRef.current && !containerRef.current.contains(event.target as Node)) {
        setOpen(false);
        setQuery('');
      }
    };
    document.addEventListener('mousedown', handleMouseDown);
    return () => document.removeEventListener('mousedown', handleMouseDown);
  }, [open]);

  function closeAndRestoreFocus() {
    setOpen(false);
    setQuery('');
    triggerRef.current?.focus();
  }

  function selectOption(option: SearchableSelectOption) {
    if (option.disabled) return;
    onChange(option.value);
    closeAndRestoreFocus();
  }

  function handleTriggerKeyDown(event: ReactKeyboardEvent<HTMLButtonElement>) {
    if (disabled) return;
    if (event.key === 'ArrowDown' || event.key === 'ArrowUp') {
      event.preventDefault();
      setOpen(true);
    }
  }

  function handleSearchKeyDown(event: ReactKeyboardEvent<HTMLInputElement>) {
    if (event.key === 'Tab') {
      setOpen(false);
      setQuery('');
      return;
    }
    if (event.key === 'Escape') {
      event.preventDefault();
      event.stopPropagation();
      closeAndRestoreFocus();
      return;
    }
    if (event.key === 'ArrowDown') {
      event.preventDefault();
      setActiveIndex((current) => findNextEnabledIndex(current < 0 ? -1 : current, 1));
      return;
    }
    if (event.key === 'ArrowUp') {
      event.preventDefault();
      setActiveIndex((current) => findNextEnabledIndex(current < 0 ? 0 : current, -1));
      return;
    }
    if (event.key === 'Enter') {
      event.preventDefault();
      const target = filteredOptions[activeIndex];
      if (target && !target.disabled) {
        selectOption(target);
      }
    }
  }

  const activeOptionId =
    activeIndex >= 0 && filteredOptions[activeIndex]
      ? `${listboxId}-opt-${activeIndex}`
      : undefined;

  return (
    <div
      ref={containerRef}
      className={`relative ${className}`}
      onBlur={(event) => {
        if (
          open &&
          event.relatedTarget &&
          containerRef.current &&
          !containerRef.current.contains(event.relatedTarget as Node)
        ) {
          setOpen(false);
          setQuery('');
        }
      }}
    >
      <div className="relative flex items-center">
        <button
          ref={triggerRef}
          id={id}
          type="button"
          disabled={disabled}
          aria-label={ariaLabel}
          aria-haspopup="listbox"
          aria-expanded={open}
          aria-controls={open ? listboxId : undefined}
          onClick={() => {
            if (disabled) return;
            setOpen((current) => {
              if (current) setQuery('');
              return !current;
            });
          }}
          onKeyDown={handleTriggerKeyDown}
          className={`flex w-full items-center justify-between gap-2 rounded-lg border border-[#263049] bg-[#0B0D14] text-left text-white transition hover:border-slate-600 focus:border-[var(--arr-accent-border)] focus:outline-none focus:ring-1 focus:ring-[var(--arr-accent-ring)] disabled:cursor-not-allowed disabled:opacity-50 ${
            compact ? 'px-3 py-2 text-xs font-medium' : 'px-3 py-2 text-sm'
          } ${clearable && value ? 'pr-14' : ''}`}
        >
          <span className={`truncate ${selectedOption ? 'text-white' : 'text-slate-400'}`}>
            {selectedOption ? selectedOption.label : placeholder}
          </span>
          <ChevronDown
            className={`h-4 w-4 shrink-0 text-slate-400 transition ${open ? 'rotate-180' : ''}`}
            aria-hidden="true"
          />
        </button>

        {clearable && value && !disabled ? (
          <button
            type="button"
            aria-label={clearLabel}
            onClick={(event) => {
              event.stopPropagation();
              onChange('');
              setQuery('');
              triggerRef.current?.focus();
            }}
            className="absolute right-8 rounded p-1 text-slate-400 transition hover:bg-slate-800 hover:text-white"
          >
            <X className="h-3.5 w-3.5" aria-hidden="true" />
          </button>
        ) : null}
      </div>

      {open ? (
        <div
          className={`absolute z-40 mt-1.5 min-w-[220px] overflow-hidden rounded-lg border border-[#263049] bg-[#111520] shadow-2xl ${
            dropdownAlign === 'right' ? 'right-0' : 'right-0 left-0'
          }`}
        >
          <div className="relative border-b border-[#1F2638] p-2">
            <Search
              className="pointer-events-none absolute top-1/2 left-4 h-3.5 w-3.5 -translate-y-1/2 text-slate-500"
              aria-hidden="true"
            />
            <input
              ref={searchInputRef}
              type="text"
              role="combobox"
              aria-label={ariaLabel ? `Search ${ariaLabel}` : 'Search options'}
              aria-expanded={open}
              aria-controls={listboxId}
              aria-activedescendant={activeOptionId}
              aria-autocomplete="list"
              value={query}
              onChange={(event) => setQuery(event.target.value)}
              onKeyDown={handleSearchKeyDown}
              placeholder={searchPlaceholder}
              className="w-full rounded-md border border-[#232B40] bg-[#0B0D14] py-1.5 pr-2.5 pl-7 text-xs text-white placeholder-slate-500 focus:border-[var(--arr-accent-border)] focus:outline-none"
            />
          </div>

          <ul
            id={listboxId}
            role="listbox"
            aria-label={ariaLabel}
            className="max-h-72 overflow-y-auto p-1"
          >
            {filteredOptions.length === 0 ? (
              <li className="px-3 py-4 text-center text-xs text-slate-500">{emptyMessage}</li>
            ) : (
              groupedSections.map((section) => (
                <li key={section.group ?? '__ungrouped'} role="none">
                  {section.group ? (
                    <div
                      role="presentation"
                      className="px-2.5 pt-2 pb-1 text-[10px] font-semibold uppercase tracking-wider text-slate-500"
                    >
                      {section.group}
                    </div>
                  ) : null}
                  <ul role="group" aria-label={section.group ?? undefined}>
                    {section.items.map(({ option, flatIndex }) => {
                      const isSelected = option.value === value;
                      const isActive = flatIndex === activeIndex;
                      return (
                        <li
                          key={option.value}
                          id={`${listboxId}-opt-${flatIndex}`}
                          role="option"
                          aria-selected={isSelected}
                          aria-disabled={option.disabled || undefined}
                          onMouseEnter={() => {
                            if (!option.disabled) setActiveIndex(flatIndex);
                          }}
                          onMouseDown={(event) => {
                            event.preventDefault();
                          }}
                          onClick={() => selectOption(option)}
                          className={`flex cursor-pointer items-center justify-between gap-2 rounded-md px-2.5 py-1.5 text-sm transition ${
                            option.disabled
                              ? 'cursor-not-allowed opacity-45'
                              : isActive
                                ? 'bg-[var(--arr-accent-soft)] text-[var(--arr-accent-text)]'
                                : isSelected
                                  ? 'bg-[#171D2E] text-white'
                                  : 'text-slate-200 hover:bg-[#171D2E]'
                          }`}
                        >
                          <div className="min-w-0">
                            <div className="truncate">{option.label}</div>
                            {option.description ? (
                              <div className="truncate text-[11px] text-slate-400">
                                {option.description}
                              </div>
                            ) : null}
                          </div>
                          {isSelected ? (
                            <Check
                              className="h-3.5 w-3.5 shrink-0 text-[var(--arr-accent-text)]"
                              aria-hidden="true"
                            />
                          ) : null}
                        </li>
                      );
                    })}
                  </ul>
                </li>
              ))
            )}
          </ul>
        </div>
      ) : null}
    </div>
  );
}
