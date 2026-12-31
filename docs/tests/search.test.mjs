import assert from 'node:assert/strict';
import test from 'node:test';
import {createSearch, loadSearch} from '../src/search/search.mjs';

test('a guide named by its URL outranks incidental headings and body matches', () => {
  const find = createSearch([
    {path: '/docs/tips#launch', page: 'Tips', title: 'Launch', body: 'Open the toy-box guide.'},
    {path: '/docs/team#toy-boxes', page: 'Team', title: 'Toy boxes', body: 'Choose colors.'},
    {path: '/docs/toy-box', page: 'Build a toy box', title: 'Build a toy box', body: 'Instructions'},
  ]);

  assert.deepEqual(find(' TOY-box ').map((hit) => hit.path), [
    '/docs/toy-box',
    '/docs/team#toy-boxes',
    '/docs/tips#launch',
  ]);
});

test('a split section links once with context near the strongest matching passage', () => {
  const section = {path: '/docs/kites#assembly', page: 'Kites', title: 'Assembly'};
  const find = createSearch([
    {...section, body: 'Put the paper down. Select a wing.'},
    {...section, body: 'Check every seam. '.repeat(18) + 'Fold the paper wing twice.'},
    {...section, path: '/docs/kites#straps', title: 'Straps', body: 'Pull tight.'},
  ]);

  const results = find('paper wing');
  assert.equal(results.length, 1);
  assert.equal(results[0].path, '/docs/kites#assembly');
  assert.match(results[0].snippet, /Fold the paper wing twice/);
  assert.ok(results[0].snippet.length < 180);
  assert.deepEqual(find('kites assembly wing').map((hit) => hit.title), ['Assembly']);
  assert.deepEqual(find('assembly missing'), []);
  assert.deepEqual(find('  / '), []);
});

test('a page title alone does not flood the results with unrelated child sections', () => {
  const page = {path: '/docs/kites', page: 'Kites', title: 'Kites', body: 'Patterns.'};
  const find = createSearch([
    page,
    {...page, path: '/docs/kites#folding', title: 'Folding', body: 'Fold carefully.'},
  ]);

  assert.deepEqual(find('kites').map((hit) => hit.path), ['/docs/kites']);
});

test('consecutive separators normalize consistently across query, headings, slugs and snippets', () => {
  const find = createSearch([
    {
      path: '/docs/kites#overview',
      page: 'Kites',
      title: 'Overview',
      body: 'A kite guide for beginners. '.repeat(12) + 'Fast launch notes.',
    },
    {
      path: '/docs/kites#cli',
      page: 'Kites',
      title: 'CLI',
      body:
        'A kite guide with syntax hints. ' +
        '[note] --- '.repeat(30) +
        'Run kite launch --fast now.',
    },
    {
      path: '/docs/paper--wing',
      page: 'Fold: Paper & Wing',
      title: 'Fold: Paper & Wing',
      body: 'Instructions.',
    },
    {
      path: '/docs/notes#paper-wing',
      page: 'Notes',
      title: 'Paper wing',
      body: 'Fold: Paper & Wing reference.',
    },
  ]);

  const commandHits = find('kite launch --fast');
  assert.equal(commandHits[0].path, '/docs/kites#cli');
  assert.match(commandHits[0].snippet, /Run kite launch --fast now\./);

  assert.equal(find('fold paper wing')[0].path, '/docs/paper--wing');
  assert.equal(find('paper wing')[0].path, '/docs/paper--wing');
});

test('terms can span passages of the same section and keep the most relevant snippet', () => {
  const section = {path: '/docs/kites#assembly', page: 'Kites', title: 'Assembly'};
  const find = createSearch([
    {...section, body: 'Fold at the crease.'},
    {...section, body: 'Work carefully. '.repeat(15) + 'Attach the line to both wings.'},
    {...section, path: '/docs/kites#knots', title: 'Knots', body: 'Tighten the knot.'},
  ]);

  const results = find('crease line wings');
  assert.deepEqual(results.map((hit) => hit.path), [section.path]);
  assert.match(results[0].snippet, /Attach the line to both wings/);
  assert.deepEqual(find('crease knot'), []);
});

test('a matching guide wins ties with individual sections', () => {
  const find = createSearch([
    {path: '/docs/notes#kite', page: 'Notes', title: 'Kite log', body: 'Make a kite.'},
    {path: '/docs/kite-guide', page: 'Kite guide', title: 'Kite guide', body: 'Fly a kite.'},
  ]);

  assert.equal(find('kite')[0].path, '/docs/kite-guide');
});

test('snippets prefer contiguous and whole-token matches over incidental substrings', () => {
  const section = {path: '/docs/kites#trim', page: 'Kites', title: 'Trim'};
  const find = createSearch([
    {...section, body: 'Check flat seams and forest lines before testing.'},
    {
      ...section,
      body: 'Keep the flat fabric smooth. '.repeat(12) + 'Hold the kite at-rest before launch.',
    },
  ]);

  const phraseHits = find('kites at-rest');
  assert.deepEqual(phraseHits.map((hit) => hit.path), [section.path]);
  assert.match(phraseHits[0].snippet, /Hold the kite at-rest before launch\./);

  const singleHits = find('at');
  assert.deepEqual(singleHits.map((hit) => hit.path), [section.path]);
  assert.match(singleHits[0].snippet, /Hold the kite at-rest before launch\./);
});

test('after a partial match, a longer phrase starting later can still win', () => {
  const find = createSearch([
    {
      path: '/docs/kites#launch',
      page: 'Kites',
      title: 'Launch',
      body: 'Windy days. '.repeat(20) + 'Attach the line to the flying kite.',
    },
  ]);

  const [hit] = find('wind flying kite');
  assert.match(hit.snippet, /Attach the line to the flying kite/);
});

test('loadSearch fetches once, deduplicates concurrent calls, and reuses the cached searcher', async () => {
  const url = '/search-index-cache-test.json';
  let calls = 0;
  let resolveFetch;
  const fetchImpl = (requestedUrl) => {
    assert.equal(requestedUrl, url);
    calls++;
    return new Promise((resolve) => {
      resolveFetch = () => resolve({
        ok: true,
        status: 200,
        json: async () => [
          {path: '/docs/kites', page: 'Kites', title: 'Kites', body: 'Fold carefully.'},
        ],
      });
    });
  };

  const firstPromise = loadSearch(url, fetchImpl);
  const secondPromise = loadSearch(url, fetchImpl);
  assert.equal(calls, 1);
  assert.equal(firstPromise, secondPromise);

  resolveFetch();
  const first = await firstPromise;
  const second = await secondPromise;
  const cached = await loadSearch(url, fetchImpl);

  assert.equal(calls, 1);
  assert.equal(first, second);
  assert.equal(first, cached);
  assert.deepEqual(cached('kites').map((hit) => hit.path), ['/docs/kites']);
});

test('loadSearch clears failed loads so a retry performs a fresh fetch', async () => {
  const url = '/search-index-retry-test.json';
  const responses = [
    {ok: false, status: 503, json: async () => []},
    {
      ok: true,
      status: 200,
      json: async () => [
        {path: '/docs/lanterns', page: 'Lanterns', title: 'Lanterns', body: 'Paper frame.'},
      ],
    },
  ];
  let calls = 0;
  const fetchImpl = async (requestedUrl) => {
    assert.equal(requestedUrl, url);
    return responses[calls++];
  };

  await assert.rejects(loadSearch(url, fetchImpl), /503/);
  const find = await loadSearch(url, fetchImpl);

  assert.equal(calls, 2);
  assert.deepEqual(find('lanterns').map((hit) => hit.path), ['/docs/lanterns']);
});

test('loadSearch rejects non-array JSON payloads and allows retry', async () => {
  const url = '/search-index-invalid-test.json';
  const responses = [
    {ok: true, status: 200, json: async () => ({error: 'unexpected object'})},
    {
      ok: true,
      status: 200,
      json: async () => [
        {path: '/docs/baskets', page: 'Baskets', title: 'Baskets', body: 'Weave tightly.'},
      ],
    },
  ];
  let calls = 0;
  const fetchImpl = async () => responses[calls++];

  await assert.rejects(loadSearch(url, fetchImpl), /JSON array/);
  const find = await loadSearch(url, fetchImpl);

  assert.equal(calls, 2);
  assert.deepEqual(find('baskets').map((hit) => hit.path), ['/docs/baskets']);
});
