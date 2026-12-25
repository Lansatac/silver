# Silver's site

Built with [VitePress](https://vitepress.dev) from the repository's own files, so nothing here is a copy to keep up to date:

- The documentation is `docs/`, as it is. The sidebar's order and the status above each page come from the tables of `docs/README.md`, so a new page appears once it has a row there.
- The front page and Get started take sections of the top `README.md`.
- The examples are the programs of `examples/` with their expected output. `index.md` and `examples.md` name the files. The ones in `examples/library/` each show how to do one thing with the standard library. The program that the front page opens with is the `README.md`'s, and the build fails when it isn't `examples/shapes.ag` too, which is the copy that's tested.

When a file or section that a page names is gone, the build fails and says which.

```
npm install
npm run dev       # serves it, and follows changes
npm run build     # writes .vitepress/dist
npm run check     # then checks every link and #section
```

`.vitepress/repo.mts` does the reading, and describes the comments (`<!-- program: ... -->`) that the pages use for it.

`syntax/silver.tmLanguage.json`, beside the lexer, highlights the samples. It's a TextMate grammar, and the [VS Code plugin](https://github.com/Lansatac/silver-vscode-plugin) reads the same file.

`.github/workflows/site.yml` builds the site for every change to those files, and publishes it from `master` with GitHub Pages. The address starts with `/silver/`. For a domain of its own, build with `SITE_BASE=/`.
