import {useCallback, useEffect, useMemo, useRef, useState, type KeyboardEvent} from 'react';
import {useHistory} from '@docusaurus/router';
import {useBaseUrlUtils} from '@docusaurus/useBaseUrl';
import {loadSearch} from '../../search/search.mjs';
import styles from './styles.module.css';

type Hit = {path: string; title: string; page: string; snippet: string};
type Search = (query: string) => Hit[];

function SearchIcon() {
  return (
    <svg width="18" height="18" viewBox="0 0 24 24" fill="none" stroke="currentColor"
      strokeWidth="2" strokeLinecap="round" aria-hidden="true">
      <circle cx="10.5" cy="10.5" r="7.5" />
      <path d="m16 16 5 5" />
    </svg>
  );
}

export default function SearchBar() {
  const history = useHistory();
  const {withBaseUrl} = useBaseUrlUtils();
  const dialog = useRef<HTMLDialogElement>(null);
  const input = useRef<HTMLInputElement>(null);
  const list = useRef<HTMLDivElement>(null);
  const [shortcut, setShortcut] = useState('Ctrl K');
  const [search, setSearch] = useState<Search>();
  const [failed, setFailed] = useState(false);
  const [query, setQuery] = useState('');
  const [selected, setSelected] = useState(0);
  const hits = useMemo(() => search?.(query) ?? [], [query, search]);

  const open = useCallback(() => {
    if (!dialog.current || !input.current) return;
    if (!dialog.current.open) {
      // Native close events can arrive after the next keyboard shortcut.
      setQuery('');
      setSelected(0);
      dialog.current.showModal();
    }
    input.current.focus();
    input.current.select();
    if (!search) {
      setFailed(false);
      loadSearch().then((find) => setSearch(() => find), () => setFailed(true));
    }
  }, [search]);

  useEffect(() => {
    if (/Mac|iPhone|iPad/.test(navigator.platform)) setShortcut('⌘ K');

    function shortcutKey(event: globalThis.KeyboardEvent) {
      if ((event.ctrlKey || event.metaKey) && !event.altKey && !event.shiftKey &&
          !event.isComposing && event.key.toLowerCase() === 'k') {
        event.preventDefault();
        if (!event.repeat) open();
      }
    }
    window.addEventListener('keydown', shortcutKey);
    return () => window.removeEventListener('keydown', shortcutKey);
  }, [open]);

  useEffect(() => history.listen(() => dialog.current?.close()), [history]);

  function choose(path: string) {
    dialog.current?.close();
    history.push(withBaseUrl(path));
  }

  function navigate(event: KeyboardEvent<HTMLInputElement>) {
    if (!hits.length || event.nativeEvent.isComposing) return;
    if (event.key === 'Enter') {
      event.preventDefault();
      choose(hits[selected].path);
    } else if (event.key === 'ArrowUp' || event.key === 'ArrowDown') {
      event.preventDefault();
      const delta = event.key === 'ArrowDown' ? 1 : -1;
      const next = (selected + delta + hits.length) % hits.length;
      setSelected(next);
      list.current?.children[next]?.scrollIntoView({block: 'nearest'});
    }
  }

  return (
    <>
      <button type="button" className={styles.trigger} onClick={open}
        aria-label="Search docs" aria-keyshortcuts="Control+K Meta+K" aria-haspopup="dialog">
        <SearchIcon />
        <span>Search</span>
        <kbd>{shortcut}</kbd>
      </button>
      <dialog
        ref={dialog}
        className={styles.dialog}
        aria-label="Search documentation"
        onClick={(event) => {
          if (event.target === event.currentTarget) dialog.current?.close();
        }}>
        <div className={styles.panel}>
          <div className={styles.header}>
            <SearchIcon />
            <input
              ref={input}
              role="combobox"
              aria-label="Search docs"
              aria-autocomplete="list"
              aria-expanded={hits.length > 0}
              aria-controls="docs-results"
              aria-activedescendant={hits.length ? `docs-hit-${selected}` : undefined}
              autoComplete="off"
              spellCheck={false}
              placeholder="Search documentation"
              value={query}
              onKeyDown={navigate}
              onChange={(event) => {
                setQuery(event.target.value);
                setSelected(0);
                if (list.current) list.current.scrollTop = 0;
              }}
            />
            <button className={styles.close} type="button" aria-label="Close search"
              onClick={() => dialog.current?.close()}>Esc</button>
          </div>
          <div className={styles.status} role="status">
            {failed ? 'Could not load the search index.' :
              !search ? 'Loading docs…' :
              !query.trim() ? 'Search guides, commands and configuration.' :
              !hits.length ? 'No matching docs. Try a different keyword.' :
              hits.length === 1 ? '1 result' : `${hits.length} results`}
            {failed && <button type="button" onClick={open}>Retry</button>}
          </div>
          <div className={styles.list} role="listbox" id="docs-results" aria-label="Results" ref={list}>
            {hits.map((hit, index) => (
              <button
                key={hit.path}
                type="button"
                role="option"
                id={`docs-hit-${index}`}
                tabIndex={-1}
                aria-selected={selected === index}
                onMouseMove={() => setSelected(index)}
                onMouseDown={(event) => event.preventDefault()}
                onClick={() => choose(hit.path)}>
                {hit.page !== hit.title && <small>{hit.page}</small>}
                <strong>{hit.title}</strong>
                {hit.snippet && <span>{hit.snippet}</span>}
              </button>
            ))}
          </div>
          {hits.length > 0 && (
            <div className={styles.footer} aria-hidden="true">
              <kbd>↑</kbd><kbd>↓</kbd> Navigate <kbd>Enter</kbd> Open <kbd>Esc</kbd> Close
            </div>
          )}
        </div>
      </dialog>
    </>
  );
}
