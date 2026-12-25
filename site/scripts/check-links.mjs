// Checks the built site: every link inside it has to reach a page, and its #section a heading of that page.
// VitePress's own check looks only at pages, and not at links written as HTML.
import { readFileSync, readdirSync, existsSync } from 'node:fs'
import { join, dirname } from 'node:path'
import { fileURLToPath } from 'node:url'

const dist = join(dirname(fileURLToPath(import.meta.url)), '../.vitepress/dist')
const base = process.env.SITE_BASE ?? '/silver/'
const pages = readdirSync(dist, { recursive: true }).filter((f) => f.endsWith('.html') && f !== '404.html')
const html = new Map(pages.map((f) => [f.replaceAll('\\', '/'), readFileSync(join(dist, f), 'utf8')]))
const ids = new Map([...html].map(([f, text]) => [f, new Set([...text.matchAll(/ id="([^"]+)"/g)].map((m) => m[1]))]))
const decode = (s) => s.replace(/&amp;/g, '&').replace(/&#39;/g, "'").replace(/&quot;/g, '"')

let checked = 0
const broken = new Set()
for (const [file, text] of html) {
  for (const [, raw] of text.matchAll(/<a\b[^>]*? href="([^"]*)"/g)) {
    const url = new URL(decode(raw), `http://site${base}${file}`)
    if (url.host !== 'site') continue
    checked++
    let path = decodeURIComponent(url.pathname)
    if (!path.startsWith(base)) {
      broken.add(`${file}: ${raw}`)
      continue
    }
    path = path.slice(base.length)
    if (path === '' || path.endsWith('/')) path += 'index.html'
    else if (!path.endsWith('.html') && !existsSync(join(dist, path))) path += '.html'
    const id = decodeURIComponent(url.hash.slice(1))
    if (!html.has(path) || (id !== '' && !ids.get(path).has(id))) broken.add(`${file}: ${raw}`)
  }
}

console.log(`${pages.length} pages, ${checked} links inside the site, ${broken.size} broken`)
for (const link of broken) console.log(`  ${link}`)
process.exit(broken.size === 0 && checked > 0 ? 0 : 1)
