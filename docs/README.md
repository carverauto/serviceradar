# Website

This website is built using [Docusaurus](https://docusaurus.io/), a modern static website generator.

Search runs in the browser. During development and production builds, the site
uses Python 3.9+ and the repository's `build/docs_bundle` helper to index public
documentation. Run `npm test` in `docs/` to check search ranking and snippets.

### Installation

```
$ yarn
```

### Local Development

```
$ yarn start
```

This command starts a local development server and opens up a browser window. Most changes are reflected live without having to restart the server.

### Build

```
$ yarn build
```

This command generates static content into the `build` directory and can be served using any static contents hosting service.

### Deployment

Using SSH:

```
$ USE_SSH=true yarn deploy
```

Not using SSH:

```
$ GIT_USER=<Your GitHub username> yarn deploy
```

If you are using GitHub pages for hosting, this command is a convenient way to build the website and push to the `gh-pages` branch.
