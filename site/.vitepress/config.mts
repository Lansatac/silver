import { join } from 'node:path'
import { defineConfig } from 'vitepress'
import { commit, entries, expand, github, proposals, read, root } from './repo.mts'

// The grammar that editors use too. A code block names its language by the grammar's name, in lower case.
const silver = { ...JSON.parse(read('syntax/silver.tmLanguage.json')), name: 'silver' }

const all = entries()
const drafts = proposals()
const link = (file: string) => `/docs/${file.replace(/\.md$/, '')}`
const items = (list: typeof all) => list.map(({ title, file }) => ({ text: title, link: link(file) }))
const within = (directory: string) => all.filter(({ file }) => file.startsWith(`${directory}/`))
const built = commit()

// A heading's anchor as GitHub makes it, since the documents link to each other's sections by those.
const slugify = (heading: string) =>
  heading
    .trim()
    .toLowerCase()
    .replace(/[^\p{L}\p{M}\p{N}\p{Pc}\- ]/gu, '')
    .replace(/ /g, '-')

export default defineConfig({
  title: 'Silver',
  description: 'A statically typed language with a functional feel.',
  lang: 'en',
  // GitHub Pages serves a project's site under the repository's name. Set SITE_BASE=/ for a domain of its own.
  base: process.env.SITE_BASE ?? '/silver/',

  // The pages are the repository's docs/, where they are, and the few in site/, which go at the top.
  srcDir: '..',
  srcExclude: ['*.md', '!(docs|site)/**', 'site/README.md'],
  rewrites: {
    'docs/README.md': 'docs/index.md',
    'site/index.md': 'index.md',
    'site/examples.md': 'examples.md',
    'site/start.md': 'start.md',
  },

  markdown: {
    languages: [silver],
    anchor: { slugify },
    theme: { light: 'github-light', dark: 'github-dark' },
    config(md) {
      md.core.ruler.before('normalize', 'silver-repository', (state) => {
        state.src = expand(state.src)
      })
    },
  },

  themeConfig: {
    nav: [
      { text: 'Get started', link: '/start' },
      { text: 'Examples', link: '/examples' },
      {
        text: 'Documentation',
        activeMatch: '^/docs/',
        items: [
          { text: 'Contents and status', link: '/docs/' },
          { text: 'Language reference', link: link(within('language')[0].file) },
          { text: 'Standard library', link: link(within('stdlib')[0].file) },
          { text: 'The silver tool', link: '/docs/silver' },
          { text: 'Proposals', link: link(drafts[0].file) },
        ],
      },
      { text: 'Download', link: `${github}/releases/latest` },
    ],
    sidebar: {
      '/docs/': [
        { text: 'Contents and status', link: '/docs/' },
        { text: 'The silver tool', link: '/docs/silver' },
        { text: 'Language', collapsed: false, items: items(within('language')) },
        { text: 'Standard library', collapsed: false, items: items(within('stdlib')) },
        { text: 'Proposals', collapsed: true, items: items(drafts) },
      ],
    },
    outline: [2, 3],
    search: { provider: 'local' },
    editLink: { pattern: `${github}/edit/master/:path`, text: 'Improve this page' },
    socialLinks: [{ icon: 'github', link: github }],
    status: Object.fromEntries([...all, ...drafts].map(({ file, status }) => [`docs/${file}`, status])),
    footer: {
      message: `Released under the <a href="${github}/blob/master/LICENSE">MIT License</a>.`,
      copyright: built
        ? `Built from commit <a href="${github}/commit/${built}">${built.slice(0, 7)}</a>.`
        : '',
    },
  } as any,

  vite: {
    // docs/ is outside site/, so what its pages are compiled to import has to be found from here.
    plugins: [
      {
        name: 'silver-docs-imports',
        enforce: 'pre',
        resolveId(id, importer, options) {
          if (!/^vue(\/|$)/.test(id) || !importer?.startsWith(join(root, 'docs'))) return
          return this.resolve(id, join(root, 'site/index.md'), { ...options, skipSelf: true })
        },
      },
    ],
    // The dev server watches srcDir, which is the whole repository.
    server: { watch: { ignored: ['**/out/**', '**/build/**', '**/.dub/**'] } },
  },
})
