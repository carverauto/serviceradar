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

function bestSnippet(passages, phrase, terms) {
  let best = passages[0];
  let offset = 0;
  let count = 0;
  for (const passage of passages) {
    const exact = passage.body.indexOf(phrase);
    if (exact !== -1) return snippet(passage.text, originalOffset(passage.text, exact));

    const hits = terms.filter((term) => passage.body.includes(term));
    if (hits.length > count) {
      best = passage;
      count = hits.length;
      offset = passage.body.indexOf(hits[0]);
    }
  }
  return snippet(best.text, originalOffset(best.text, offset));
}

function sectionScore({title, slug, page, passages}, phrase, terms) {
  let score = slug === phrase ? 120 : 0;
  if (title === phrase) score += 100;
  else if (title.startsWith(phrase)) score += 60;
  else if (title.includes(phrase)) score += 40;

  // A page title can supply terms, but only a hit in this section earns points.
  for (const term of terms) {
    if (title.includes(term)) score += 10;
    else if (slug.includes(term) || passages.some(({body}) => body.includes(term))) score += 1;
    else if (!page.includes(term)) return 0;
  }
  if (passages.some(({body}) => body.includes(phrase))) score += 5;
  return score;
}

/** Build a reusable, case-insensitive search over the public release chunks. */
export function createSearch(chunks) {
  const sections = new Map();
  for (const {path, title, page, body} of chunks) {
    if (!sections.has(path)) {
      sections.set(path, {
        link: {path, title, page},
        title: normalize(title),
        slug: path.includes('#') ? '' : normalize(path.split('/').pop()),
        page: normalize(page),
        passages: [],
      });
    }
    sections.get(path).passages.push({text: body, body: normalize(body)});
  }

  return function find(query) {
    const phrase = normalize(query);
    if (!phrase) return [];
    const terms = [...new Set(phrase.split(' '))];
    const matches = [];

    for (const section of sections.values()) {
      const score = sectionScore(section, phrase, terms);
      if (score) matches.push({section, score});
    }
    return matches
      .sort((a, b) => b.score - a.score || Number(!!b.section.slug) - Number(!!a.section.slug))
      .slice(0, 10)
      .map(({section, score}) => ({
        ...section.link,
        snippet: bestSnippet(section.passages, phrase, terms),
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
