# issuez.io

The website of git-native-issuez, built with [Zine](https://zine-ssg.io) and
styled with the Staffinity design system.
It started from the staffinity-zine-template: a landing page, a quickstart,
sectioned docs, a changelog with an RSS feed and a community page.

## Development

- `mise install`: installs Zine
- `mise dev`: runs the Zine dev server with live reload (http://127.0.0.1:1990/)
- `mise build`: builds the site into `public/`
- `mise run screens`: tints the screenshots from `../docs/` in the brand's
  ink and teal into `assets/screens/` (ImageMagick; committed, so run it
  after a screenshot changes)
- `mise run brand`: refreshes the committed `assets/brand/` from a checkout
  of the design system at `design/` (gitignored; the design system isn't
  public, so the site builds without it)

From the repository root: `mise site` (the dev server), or
`mise //site:<task>` for any task here.

## Editing

1. Project links live in `zine.ziggy` (`.custom`), and so does the latest
   release the hero shows (`release`): update it with every release, and
   the pinned tag in `content/docs/library/index.smd`.
2. The landing page is `content/index.smd`: the hero text in `.custom`, the
   proof strip in the `proof` section, each feature card in a `feature-*`
   section (`.data('icon','zap')` picks the icon), the closing text in
   `about` and each supporter card in a `supporter-*` section.
3. Docs live under `content/docs/` and are listed in `assets/docs-nav.ziggy`,
   which defines the docs sidebar order. The specifications (format, JSON,
   design) stay in the repository's `docs/` and are linked, not copied.
4. Add releases to `content/log.smd` as `# [vX.Y.Z]($section.id('vX.Y.Z').data('date','YYYY-MM-DD'))`,
   a short summary of the release's `CHANGELOG.md` entry.
5. Images take a site asset with the alt text in angle brackets:
   `[alt](<$image.siteAsset('screens/x.png').size(1600, 900).alt('alt text')>)`.
   Without the brackets, a space in the alt text breaks the link; the size
   keeps the page from shifting while the image loads.

## Layout

| Path | Content |
| --- | --- |
| `zine.ziggy` | Site config and project links |
| `content/` | SuperMD pages: landing, quickstart, docs, changelog, community |
| `layouts/` | SuperHTML layouts: `templates/base.shtml`, `index` (+ `sitemap.xml` and `404.shtml`, alternatives of the landing page), `page`, `docs`, `log` (+ `log.xml` RSS) |
| `assets/style.css` | Site styles, built only on design-system tokens |
| `assets/highlight.css` | Syntax highlighting with the data-palette tokens |
| `assets/site.js` | Theme toggle, mobile menu, copy buttons |
| `assets/icons/` | Vendored [lucide](https://lucide.dev) icons (ISC) |
| `assets/docs-nav.ziggy` | Docs sidebar |
| `assets/brand/` | The design system's tokens, Ubuntu fonts (with their licence, `UFL.txt`) (copied by `mise run brand`) |
| `assets/screens/` | Every screenshot the site shows: those of `../docs/`, tinted in ink and teal by `mise run screens`, and `og.png`, the link preview |
| `assets/robots.txt` | Points crawlers to the sitemap |
| `assets/hero.ziggy` | The landing page's carousel: its screenshots in order, with titles and alt texts |
| `assets/favicon/` | The project mark: lucide's git-branch in brand teal on ink (`favicon.svg`, PNGs made with `rsvg-convert`) |

## Design system

Colors, type, radii and spacing come from `assets/brand/system/variables.css`,
a copy of the Staffinity design system's tokens, with its Ubuntu fonts. The design system isn't public, so the copy is
committed. To pick up a new version, check the design system out at
`design/` (gitignored), run `mise run brand` and commit `assets/brand/`.

Writing new content:

- Headings in content start at `#`, which renders as `<h2>` (the layout owns
  the `<h1>`). Give headings an id, e.g. `# [Install]($heading.id('install'))`,
  to list them in the docs "On this page" table of contents.
- Notes: `>[]($block.attrs('note'))`, also `warning` and `danger`.
- Use `<ctx :if="...">` wrappers in layouts: `:if` on a regular element leaves
  an empty element behind when false.
