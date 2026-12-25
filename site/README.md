# Silver's site

Built with [VitePress](https://vitepress.dev) from the repository's own files, so nothing here is a copy to keep up to date:

- The documentation is `docs/`, as it is. The sidebar's order and the status above each page come from the tables of `docs/README.md`, so a new page appears once it has a row there.
- The front page and Get started take sections of the top `README.md`.
- The examples are programs of `conformance/tests` with their expected output, and tests of `stdlib/std`. `examples.md` names the files.

When a file, section or test that a page names is gone, the build fails and says which.

```
npm install
npm run dev       # serves it, and follows changes
npm run build     # writes .vitepress/dist
npm run check     # then checks every link and #section
```

`.vitepress/repo.mts` does the reading, and describes the comments (`<!-- program: ... -->`) that the pages use for it.

`.vitepress/silver.tmLanguage.json` highlights the samples. It's a TextMate grammar, the kind that VS Code uses, so one from an editor extension can take its place.

`.github/workflows/site.yml` builds the site for every change to those files, and publishes it from `master` with GitHub Pages. The address starts with `/silver/`. For a domain of its own, build with `SITE_BASE=/`.
