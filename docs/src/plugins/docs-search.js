const {execFile} = require('node:child_process');
const path = require('node:path');
const {promisify} = require('node:util');

module.exports = function docsSearch({siteDir}) {
  const builder = path.join(__dirname, 'search_index.py');
  return {
    name: 'docs-search',
    getPathsToWatch() {
      return [
        builder,
        path.join(siteDir, '../build/docs_bundle/docs_bundle.py'),
        path.join(siteDir, 'docs/**/*.{md,mdx}'),
        path.join(siteDir, 'assistant-denylist.txt'),
        path.join(siteDir, 'sidebars.json'),
      ];
    },
    async loadContent() {
      const {stdout} = await promisify(execFile)('python3', ['-B', builder], {
        cwd: siteDir,
        maxBuffer: 16 * 1024 * 1024,
      });
      return stdout;
    },
    async contentLoaded({content, actions}) {
      // Keep the index out of globalData, which ships on every page.
      await actions.createData('index.json', content);
    },
  };
};
