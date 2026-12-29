import assert from 'node:assert/strict';
import test from 'node:test';
import {createSearch} from '../src/search/search.mjs';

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
