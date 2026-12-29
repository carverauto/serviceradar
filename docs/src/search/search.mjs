const WORD = /[\p{L}\p{N}]+/gu;

function normalize(value) {
  return (value.toLowerCase().match(WORD) ?? []).join(' ');
}

function originalOffset(text, target) {
  if (target < 0) return 0;
  let pos = 0;
  for (const match of text.matchAll(WORD)) {
    const token = normalize(match[0]);
    if (target < pos + token.length) {
      return match.index + Math.min(Math.max(0, target - pos), match[0].length);
    }
    pos += token.length + 1;
  }
  return 0;
}

function snippet(text, match) {
  const start = Math.max(0, match - 50);
  const excerpt = text.slice(start, start + 160).trim();
  return (start ? '…' : '') + excerpt + (text.length > start + 160 ? '…' : '');
}

/** Build a reusable, case-insensitive search over the public release chunks. */
export function createSearch(chunks) {
  const index = chunks.map((chunk) => ({
    chunk,
    title: normalize(chunk.title),
    slug: chunk.path.includes('#') ? '' : normalize(chunk.path.split('/').pop()),
    page: normalize(chunk.page),
    body: normalize(chunk.body),
  }));

  return function find(query) {
    const phrase = normalize(query);
    if (!phrase) return [];
    const terms = [...new Set(phrase.split(' '))];
    const best = new Map();

    for (const {chunk, title, slug, page, body} of index) {
      let score = slug === phrase ? 120 : 0;
      if (title === phrase) score += 100;
      else if (title.startsWith(phrase)) score += 60;
      else if (title.includes(phrase)) score += 40;

      let offset = body.indexOf(phrase);
      if (offset !== -1) score += 5;
      const matches = terms.every((term) => {
        if (offset === -1) offset = body.indexOf(term);
        if (title.includes(term)) score += 10;
        else if (slug.includes(term) || body.includes(term)) score += 1;
        else if (!page.includes(term)) return false;
        return true;
      });

      // Require a hit in the section itself, even when the page supplies other terms.
      // Long sections can span chunks. Keep the best passage for each link.
      if (!matches || !score || best.get(chunk.path)?.score >= score) continue;
      best.set(chunk.path, {chunk, offset, score});
    }
    return Array.from(best.values())
      .sort((a, b) => b.score - a.score)
      .slice(0, 10)
      .map(({chunk, offset, score}) => ({
        path: chunk.path,
        title: chunk.title,
        page: chunk.page,
        snippet: snippet(chunk.body, originalOffset(chunk.body, offset)),
        score,
      }));
  };
}

let search;
export async function loadSearch() {
  const {default: chunks} = await import('@generated/docs-search/default/index.json');
  search ??= createSearch(chunks);
  return search;
}
