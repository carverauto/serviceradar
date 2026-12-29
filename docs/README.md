# Website

This website is built using [Docusaurus](https://docusaurus.io/), a modern static website generator.

To search the public guides, select the magnifying glass in the navigation bar
or press Ctrl+K (Cmd+K on Mac). Type a keyword or command, then select a guide
or section by clicking or tapping a result. With a keyboard, use the up and
down arrow keys to highlight a result and press Enter to open it. Press Esc
to close search. The browser loads the index when you first open search and
processes queries locally.

### Installation

Development and production builds require Python 3.9+ on your PATH as `python3`.
The site uses the repository's `build/docs_bundle` helper to index public guides.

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
$ npm run build
```

This command runs the search tests before generating the static site in
`build/`. Serve that directory with any static hosting service. To run just
the search tests, use `npm test` in `docs/`.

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
