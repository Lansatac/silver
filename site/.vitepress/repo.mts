// Reads the parts of the site that come from the repository's own files: the sidebar and each page's status from the
// tables of docs/README.md, sections of the README, and the example programs. Anything missing is an error, so the
// site stops building when a file it uses moves, and never shows an old copy.
import { execFileSync } from 'node:child_process'
import { existsSync, readdirSync, readFileSync } from 'node:fs'
import { join, resolve } from 'node:path'
import { fileURLToPath } from 'node:url'

export const root = resolve(fileURLToPath(new URL('.', import.meta.url)), '../..')

export const github = 'https://github.com/Lansatac/silver'

export const read = (path: string) => readFileSync(join(root, path), 'utf8').replace(/\r\n/g, '\n')

export type Entry = { title: string; file: string; status: string }

/** The rows of docs/README.md's tables whose first cell links a page, in order. */
export function entries(): Entry[] {
  const rows = read('docs/README.md').matchAll(/^\| \[([^\]]+)\]\(([^)#]+\.md)\) \|.*\| ([^|]*) \|$/gm)
  return [...rows].map(([, title, file, status]) => ({ title: title.replace(/`/g, ''), file, status: status.trim() }))
}

/** The proposals, which docs/README.md doesn't list, by their own titles. */
export function proposals(): Entry[] {
  return readdirSync(join(root, 'docs/proposals'))
    .filter((name) => name.endsWith('.md'))
    .map((name) => {
      const title = read(`docs/proposals/${name}`).match(/^# (?:Proposal: )?(.+)$/m)?.[1] ?? name
      const plain = title.replace(/`/g, '')
      return { title: plain[0].toUpperCase() + plain.slice(1), file: `proposals/${name}`, status: '' }
    })
}

/** The commit the site is built from, or nothing outside a clone. */
export function commit(): string {
  try {
    return execFileSync('git', ['rev-parse', 'HEAD'], { cwd: root, encoding: 'utf8' }).trim()
  } catch {
    return ''
  }
}

const fence = (language: string, text: string) => {
  const marks = '`'.repeat(Math.max(3, ...[...text.matchAll(/`+/g)].map(([run]) => run.length + 1)))
  return `${marks}${language}\n${text.replace(/\n+$/, '')}\n${marks}\n`
}

const source = (path: string) => `<p class="source"><a href="${github}/blob/master/${path}">${path}</a></p>\n`

/** A section of README.md without its heading, its links pointing into the site. */
function readme(heading: string): string {
  const text = read('README.md').replace(/^\[!\[Tests\].*$/m, '')
  const sections = text.split(/^## /m)
  const section =
    heading === 'Introduction' ? sections[0] : sections.find((s) => s.startsWith(`${heading}\n`))
  if (section === undefined) throw new Error(`README.md has no section "${heading}"`)
  return section
    .slice(section.indexOf('\n') + 1)
    .replace(/\]\(docs\/README\.md/g, '](/docs/index.md')
    .replace(/\]\(docs\//g, '](/docs/')
    .replace(/\]\((?!https?:|\/|#)([^)]+)\)/g, `](${github}/blob/master/$1)`)
    .trim()
}

/**
 * The README's introduction, in its three parts: the paragraph, the program and what it prints. The program is
 * examples/shapes.ag too, which the tests run, and the two have to be the same.
 */
function introduction(part: string): string {
  const [text, program, output] = readme('Introduction').split(/^```.*\n/m).filter((s) => s.trim() !== '')
  if (part === 'text') return text.trim()
  for (const [shown, path] of [[program, 'examples/shapes.ag'], [output.replace(/^\$.*\n/, ''), 'examples/shapes.expected']])
    if (shown !== read(path)) throw new Error(`The README's introduction and ${path} differ`)
  if (part === 'program') return `${fence('silver', program)}\n${fence('txt', output)}`
  throw new Error(`The README's introduction has no "${part}"`)
}

/** A program of examples/ or the conformance tests, with its input and what the tests hold it to printing. */
function program(path: string): string {
  const input = path.replace(/\.ag$/, '.stdin')
  const output = path.replace(/\.ag$/, '.expected')
  return [
    fence('silver', read(path)),
    ...(existsSync(join(root, input)) ? ['Given this input:\n', fence('txt', read(input))] : []),
    'It prints:\n',
    fence('txt', read(output)),
    source(path),
  ].join('\n')
}

/** Some of a test file's declarations, found by the text their first line starts with, after its imports. */
function declarations(path: string, starts: string[]): string {
  const lines = read(path).split('\n')
  const picked = starts.map((start) => {
    const from = lines.findIndex((line) => line.startsWith(start))
    if (from < 0) throw new Error(`${path} has no line that starts with ${start}`)
    if (!lines[from].endsWith('{')) return lines[from]
    const to = lines.indexOf('}', from)
    return lines.slice(from, to + 1).join('\n')
  })
  const imports = lines.filter((line) => line.startsWith('import ')).join('\n')
  return [fence('silver', [imports, ...picked].join('\n\n')), source(path)].join('\n')
}

/**
 * Replaces the directives of the site's own pages with what they name:
 *
 *   <!-- readme: Status -->                       a section of README.md
 *   <!-- readme-introduction: text -->            or `program`
 *   <!-- program: examples/life.ag -->            a program and what it prints
 *   <!-- tests: stdlib/std/range.test.ag          declarations of a test file, one a line
 *   test "flatten"
 *   -->
 */
export function expand(markdown: string): string {
  // The badge that docs/README.md opens with is for GitHub.
  return markdown.replace(/^\[!\[Tests\].*$/m, '').replace(
    /^<!-- (readme|readme-introduction|program|tests): (.*?)\s*-->$/gms,
    (_, kind: string, argument: string) => {
      const [first, ...rest] = argument.split('\n').map((line) => line.trim())
      switch (kind) {
        case 'readme':
          return readme(first)
        case 'readme-introduction':
          return introduction(first)
        case 'program':
          return program(first)
        default:
          return declarations(first, rest.filter((line) => line !== ''))
      }
    },
  )
}
