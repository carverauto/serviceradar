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

function boundarySpan(padded, words) {
  // Stop extending a query span as soon as it no longer appears in this passage.
  let best = {len: 0, whole: 0, offset: -1};
  for (let start = 0; start < words.length; start++) {
    let span = ' ';
    for (let i = start; i < words.length; i++) {
      span += words[i];
      const prefix = padded.indexOf(span);
      if (prefix === -1) break;

      span += ' ';
      const whole = padded.indexOf(span);
      const len = i - start + 1;
      if (len > best.len || (len === best.len && !best.whole && whole !== -1)) {
        best = {len, whole: Number(whole !== -1), offset: whole === -1 ? prefix : whole};
      }
      // A partial word cannot be followed by the next search term.
      if (whole === -1) break;
    }
  }
  return best;
}

function betterRank(candidate, current) {
  for (let i = 0; i < candidate.length; i++) {
    if (candidate[i] !== current[i]) return candidate[i] > current[i];
  }
  return false;
}

function bestSnippet(passages, phrase, terms) {
  const words = phrase.split(' ');
  let best = passages[0];
  let bestOffset = 0;
  let bestRank = [0, 0, 0, 0, 0];

  for (const passage of passages) {
    const padded = ` ${passage.body} `;
    const span = boundarySpan(padded, words);
    if (span.len === words.length && span.whole) {
      return snippet(passage.text, originalOffset(passage.text, span.offset));
    }

    let wholeHits = 0;
    let prefixHits = 0;
    let subHits = 0;
    let fallback = -1;
    for (const term of terms) {
      if (padded.includes(` ${term} `)) {
        wholeHits++;
        prefixHits++;
        subHits++;
      } else if (padded.includes(` ${term}`)) {
        prefixHits++;
        subHits++;
      } else {
        const hit = passage.body.indexOf(term);
        if (hit !== -1) {
          subHits++;
          if (fallback === -1) fallback = hit;
        }
      }
    }

    const rank = [span.len, span.whole, wholeHits, prefixHits, subHits];
    if (betterRank(rank, bestRank)) {
      best = passage;
      bestRank = rank;
      if (span.offset !== -1) {
        bestOffset = span.offset;
      } else {
        const exact = passage.body.indexOf(phrase);
        bestOffset = exact !== -1 ? exact : fallback;
      }
    }
  }
  return snippet(best.text, originalOffset(best.text, bestOffset));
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

/** @type {Map<string, Promise<ReturnType<typeof createSearch>>>} */
const searchPromises = new Map();

/** Load and cache the search index from a stable URL; clear failed entries so retries refetch. */
export function loadSearch(indexUrl = '/search-index.json', fetchImpl = globalThis.fetch) {
  const cached = searchPromises.get(indexUrl);
  if (cached) return cached;

  const request = (async () => {
    const response = await fetchImpl(indexUrl);
    if (!response.ok) {
      throw new Error(`Failed to load search index from ${indexUrl} (${response.status})`);
    }
    const chunks = await response.json();
    if (!Array.isArray(chunks)) {
      throw new Error(`Invalid search index from ${indexUrl}: expected a JSON array`);
    }
    return createSearch(chunks);
  })().catch((error) => {
    searchPromises.delete(indexUrl);
    throw error;
  });

  searchPromises.set(indexUrl, request);
  return request;
}
