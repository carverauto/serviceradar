const {execFile} = require('node:child_process');
const fs = require('node:fs/promises');
const path = require('node:path');
const {promisify} = require('node:util');

module.exports = function docsSearch({siteDir, siteConfig}) {
  const builder = path.join(__dirname, 'search_index.py');
  const indexRoute = path.posix.join('/', siteConfig.baseUrl, 'search-index.json');
  let indexContent;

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
      indexContent = stdout;
      return stdout;
    },
    contentLoaded({content}) {
      indexContent = content;
    },
    async postBuild({outDir, content}) {
      // Emit at a stable URL instead of a hashed Webpack chunk so open tabs
      // survive deploys that delete old hashed assets.
      await fs.writeFile(path.join(outDir, 'search-index.json'), content, 'utf8');
    },
    configureWebpack(_config, isServer) {
      if (isServer) return {};
      return {
        devServer: {
          setupMiddlewares(middlewares) {
            middlewares.unshift({
              name: 'docs-search-index',
              middleware(req, res, next) {
                if ((req.method !== 'GET' && req.method !== 'HEAD') || req.path !== indexRoute) {
                  return next();
                }
                if (indexContent == null) {
                  res.status(503).type('text/plain; charset=utf-8').send('Search index not ready');
                  return;
                }
                res.setHeader('Cache-Control', 'no-store');
                res.type('application/json; charset=utf-8').send(indexContent);
              },
            });
            return middlewares;
          },
        },
      };
    },
  };
};
