# Drycc Brand Refresh and Console Restyle Design

**Date:** 2026-12-27  
**Status:** Partially implemented; Dashboard implemented and verified; Passport and GitHub organization identity retain environment/external steps documented in the registry  
**Scope:** `drycc/.github` (`../drycc-github`), `drycc-addons/.github` (`../drycc-addons-github`), `../passport`, `../dashboard`, and the cross-repository brand rule in this repository

## 0. Subsystem Registry

| Subsystem | Responsibility summary | Authoritative component document | Status | Notes |
| --- | --- | --- | --- | --- |
| Website visual authority | Defines the dark token system, typography, and reference brand assets; no website change is required | `../website/docs/specs/2026-12-26-openstor-foundation-design.md` | `no change required` | Existing website implementation satisfies the reference role; its files are copied, not redesigned. |
| GitHub organization identity | Canonical brand kit in `drycc/.github/assets/`, addons banner/avatar in `drycc-addons/.github/assets/`, and both profile READMEs | `../drycc-github/assets/README.md`, `../drycc-addons-github/assets/README.md` | `partially implemented` | Assets, byte-parity checks, SVG/PNG validation, and profile READMEs are complete; GitHub offers no API for organization avatar or repository social-preview uploads, so those remain manual web-UI actions. |
| Passport console identity | Restyle the Passport Vue SPA and user-facing Django pages to the website dark system and new mark/favicon | `../passport/docs/specs/2026-12-27-brand-restyle-design.md` | `partially implemented` | SPA, server pages, test-profile wiring, fonts, favicon, and logo implemented; web Vitest (12 files / 91 tests, including the development Mock Service and website-link tests), build, Django 204 tests (1 skipped), flake8, shellcheck, and bash checks pass; building the updated container image is blocked locally by DNS (download.drycc.cc). |
| Dashboard console identity | Restyle the Dashboard Vue SPA and the sign-in interstitial to the website dark system and new mark/favicon | `../dashboard/docs/specs/2026-12-27-brand-restyle-design.md` | `implemented` | SPA, sign-in interstitial, fonts, favicon, logo, and tests verified; Vitest (72 files / 835 tests), build, oxlint/eslint/vue-tsc, Django 501 tests, Cypress 32 tests, and container test/style profiles pass; Django admin and Mock contracts out of scope. |

Update the affected row in the same commit that completes each subsystem's
implementation and verification.

## 1. Intent

Drycc's current visual identity is defined by `../website`: a dark,
engineering-focused interface with neutral charcoal surfaces, a blue/emerald
accent pair, self-hosted Open Sans and Fira Mono, and a compact rounded-square
mark with a cyan chevron and emerald bar.

The GitHub organization profiles and the two user-facing consoles still carry
the older visual identity (light slate/white consoles with `#409eff` primary
and the four-color diamond logo). This change makes the website's visual system
the single reference for the brand:

1. Store the canonical brand asset family in the `drycc/.github` organization
   repository and use it on the `drycc` and `drycc-addons` GitHub profiles and
   organization avatars.
2. Restyle the Passport and Dashboard web interfaces to the website's dark
   design tokens, typography, focus treatment, and product mark.
3. Replace all old Drycc logo and favicon assets in those surfaces.

The website itself is the reference and is not redesigned.

## 2. Goals

- One canonical, versioned brand asset family under `drycc/.github/assets/`
  covering the mark, favicon, banner, social banner PNG, and square avatar PNG.
- `drycc/.github` and `drycc-addons/.github` profile pages display the new
  banner and brand lockup, and provide the avatar images to upload as the two
  GitHub organization logos.
- Passport (`rootfs/web` Vue SPA and user-facing Django templates) and Dashboard
  (`rootfs/web` Vue SPA and the `api/passport_login.html` interstitial) use the
  same visual tokens, typography, dark surfaces, and logo family as the website.
- Visual behavior stays faithful to existing product flows: routes, data,
  keyboard behavior, permissions, Mock Service contracts, and API calls do not
  change.
- Verification proves the old palette and old logo are gone from the affected
  surfaces and that the existing test profiles pass.

## 3. Non-goals

- Redesigning the website templates, Sass, content, or navigation.
- Rebuilding the Dashboard or Passport information architecture, navigation
  grouping, density, or responsive layout. This is a token/theme and brand
  asset migration, not a page-layout redesign.
- Restyling Django's built-in admin site (`dashboard/rootfs/api/templates/admin/`)
  or Passport transactional email templates (`*/email*.html`). Those are not
  the website-style product console and dark HTML emails are unreliable across
  mail clients.
- Adding a dark/light theme toggle. The website has one dark presentation; both
  consoles adopt that single dark presentation.
- Adding logos, banners, or brand files to every sibling product repository.
  Product-level README banners follow the OpenStor option later if requested;
  this delivery covers the two organization `.github` repositories and the two
  consoles.
- Changing external links (for example existing `drycc.cc` links or Terms URLs)
  while restyling.

## 4. Constraints

- All tracked text, comments, commit messages, and documentation are English.
- `../website` is the visual authority. Values and treatments are copied from
  `website/sass/_site.scss` and `website/sass/_typography.scss`, not invented.
- Passport and Dashboard are Tailwind CSS 4 applications. They define equivalent
  semantic tokens in their own CSS because they cannot compile the website's
  Sass, but token names and values must map directly to the website tokens.
- Self-hosted fonts only; no runtime CDN or network font loading. Copy the
  website's font files into each application's asset pipeline, and add the
  license texts obtained from the upstream font projects for the matching font
  versions; the repository and local system packages do not ship those license
  files, and the website's Apache-2.0 `NOTICE` covers only its own assets.
- The website sets `html { font-size: 10px }`, so its raw `rem` lengths are
  10px-based. Console CSS uses Tailwind's 16px root: convert website lengths to
  pixels/Tailwind equivalents (for example website `1.6rem` = 16px =
  `rounded-2xl`, `0.6rem` = 6px) and never copy raw website `rem` values.
- Preserve all existing product behavior and tests except assertions that pin
  the old light-theme class names or old brand assets.
- No new runtime dependencies for styling or tests. PNG rasterization for the
  GitHub avatars uses tooling already available on the host (for example the
  Playwright browser in `website/node_modules`) and produces tracked assets;
  no generator dependency is added to a product repository.
- Accessibility is not relaxed: keep visible keyboard focus, preserve
  `prefers-reduced-motion`, and maintain readable contrast for body, muted,
  link, and status text on dark surfaces.
- External, user-visible actions (pushing commits, uploading organization
  avatars, editing GitHub organization settings) happen only after explicit
  confirmation.

## 5. Approaches

| Approach | Trade-off | Decision |
| --- | --- | --- |
| A. Store the brand kit in `drycc/.github/assets/`; restyle Passport and Dashboard with explicit semantic dark tokens copied from the website | One discoverable source for the logo family; product themes are intentional and readable; larger but mechanical class migration across UI files | **Selected** |
| B. Only replace logos and favicons, keep the light consoles | Smallest diff but does not satisfy "copy the website style completely"; two competing brand presentations remain | Rejected |
| C. Remap Tailwind's built-in `white`/`slate`/`primary` palettes to dark values so existing class names keep working | Very small class diff and existing class-name tests pass unchanged, but `bg-slate-50`/`bg-white` become semantically false, button `text-white` conflicts need exceptions, and future work is confusing | Rejected |
| D. Store brand assets separately in every product repo `.github/` directory (OpenStor product pattern) | Works for per-product README banners, but does not give the organization profiles or org avatars a canonical home | Rejected for this scope |

The OpenStor pattern is used for the *shape* of the work: tracked SVG assets in
the repository and a README banner rendered from them. Drycc's organization
profile repositories (`drycc/.github` and `drycc-addons/.github`) are the right
home for organization-level brand assets because that is where the profile
README and organization identity live.

## 6. Canonical Brand System

### 6.1 Reference files

Copied byte-for-byte from the website:

- Mark: `website/static/img/drycc-mark.svg` (44x44 viewBox, navy `#0b1b3a`
  rounded tile with `#2d4a6e` border, `#3FB1E5` chevron, `#34D399` bar).
- Favicon: `website/static/img/favicon.svg`.
- Banner: `website/static/img/drycc-banner.svg` (1280x320) and
  `website/static/img/drycc-banner.png`.
- Fonts: `website/static/fonts/open-sans/` and
  `website/static/fonts/fira-mono/` with their `webfont.css` declarations.
  Copies into Passport and Dashboard include the upstream license text for each
  family (for example `LICENSE.txt`/`OFL.txt` in the copied font directory);
  the website's Apache-2.0 `NOTICE` does not cover third-party font files.

The logo itself is not redrawn. The mark is always paired with the text
wordmark `Drycc` in white (`font-weight: 700`, tight tracking), matching the
website header. The old four-color diamond (`#FD2C55` circles, `#3BC569`
triangles, `#3EBAF0` center) is removed from every affected surface.

### 6.2 Design tokens

Both consoles define these tokens in their Tailwind CSS 4 `@theme` block, using
the exact website values and roles:

| Token | Value | Role |
| --- | --- | --- |
| `--color-canvas` / `--color-bg` | `#171717` | Page background, header, footer |
| `--color-canvas-deep` | `#0a0a0a` | Deep gradient edge (hero/backdrops only) |
| `--color-surface` | `#262626` | Popovers, dialogs, menus, selected fills |
| `--color-surface-2` | `#1f1f1f` | Recessed rows, inputs, secondary panels |
| `--color-line` | `#404040` | Borders and dividers |
| `--color-line-soft` | `rgba(64, 64, 64, 0.5)` | Subtle separators |
| `--color-ink` | `#f5f5f5` | Primary text |
| `--color-ink-200` | `#e5e5e5` | Strong secondary text |
| `--color-ink-300` | `#d4d4d4` | Secondary text, nav links |
| `--color-ink-400` | `#a3a3a3` | Muted metadata |
| `--color-ink-500` | `#737373` | Disabled/decorative text only; not body, labels, or placeholders |
| `--color-brand-200` | `#bfdbfe` | Primary text on blue wash |
| `--color-brand-300` | `#93c5fd` | Link hover, eyebrow |
| `--color-brand-400` | `#60a5fa` | Links, focus rings, hover borders |
| `--color-brand-500` | `#3b82f6` | Active indicators, accent fills, icons |
| `--color-brand-600` | `#2563eb` | Solid primary button background (AA override) |
| `--color-brand-700` | `#1d4ed8` | Solid primary button hover/active |
| `--color-success-200/300/400/500` | `#a7f3d0` / `#6ee7b7` / `#34d399` / `#10b981` | Success, positive status, emerald accents |
| `--color-warning-*` | amber dark-theme equivalents | Warning/awaiting states |
| `--color-danger-*` | rose dark-theme equivalents | Error/destructive states |

The old `--color-primary-*` (`#409eff` family) scale is removed, not aliased.
Warning/danger tones use translucent dark-theme treatments
(`bg-amber-500/10 text-amber-300 ring-amber-500/30`, and the rose equivalent)
so error and warning semantics remain distinguishable without introducing a
second brand color.

### 6.2.1 Accessibility floor

The website's solid-button color (`#3b82f6`) with white text measures 3.68:1,
which fails WCAG AA for normal-size text, and `#737373` on `#171717` is also
below 4.5:1. The consoles apply two deliberate, documented overrides so the
section 4 accessibility constraint and the website style can both hold:

- Solid primary buttons use `#2563eb` with white text (5.17:1) and
  `#1d4ed8` for hover/active; `#3b82f6` remains the accent/focus/link-hover
  color.
- Readable secondary text, small labels, and placeholders use `#a3a3a3` or
  lighter on `#171717`/`#262626`; `#737373` is reserved for disabled or purely
  decorative text.

Both tokens and their usage rules are copied into the component specs and
`AGENTS.md`; no other values diverge from the website.

### 6.3 Component treatments copied from the website

- Page: `#171717` canvas, `#f5f5f5` body text, Open Sans stack with the website
  CJK fallbacks; Fira Mono for code/CLI/keys (`text-rendering: optimizeSpeed`,
  common ligatures disabled).
- Header: sticky `rgba(23, 23, 23, 0.95)`, `backdrop-filter: blur(8px)`, 1px
  `#404040` bottom border, brand mark plus white `Drycc` wordmark.
- Navigation: `#d4d4d4` links, `#60a5fa` hover, active/selected uses
  `#262626` fill with white text; focus outline is `2px solid #60a5fa` with
  offset.
- Cards/panels: 1px `#262626` border, radius 16px (website `1.6rem` at its
  10px root; Tailwind `rounded-2xl`), translucent `rgba(23, 23, 23, 0.8)` on
  canvas; hover border `rgba(96, 165, 250, 0.3)` and canvas background. Dense
  console tables and inputs use `#1f1f1f`/`#262626` surfaces with `#404040`
  borders.
- Overlays, dropdowns, dialogs, selects: `#262626` surface, `#404040` border,
  dark shadow, white primary text.
- Buttons: primary `#2563eb` with white text, hover/active `#1d4ed8`;
  secondary/neutral translucent `#262626` with `#525252` border and `#e5e5e5`
  text; danger rose equivalents; focus outline as above.
- Status badges: dark translucent tone backgrounds with `*-200`/`*-300` text
  and `*-500/30` ring; unknown/error states keep their existing semantics.
- Footer: 1px `#404040` top border, `#a3a3a3` text/links, hover `#60a5fa`.
- Inputs: dark surface, `#404040` border, `#f5f5f5` text, placeholder
  `#a3a3a3`, focus border `#60a5fa`, disabled state muted with clear contrast.
- Icons: Lucide icons inherit `currentColor`; blue for active/selected,
  `#a3a3a3` for muted metadata, never low-contrast slate on dark.

### 6.4 Brand repository layout

`drycc/.github` (`../drycc-github`):

```text
.github repo root
  profile/README.md              # organization profile with banner and links
  assets/
    drycc-mark.svg               # canonical mark (identical to website)
    favicon.svg                  # canonical favicon
    drycc-banner.svg             # canonical 1280x320 README/profile banner
    drycc-banner.png             # 1200x630 social-preview image (website copy)
    drycc-avatar.png             # 460x460 square avatar generated from the mark
    README.md                    # asset index, roles, colors, usage and license
```

`drycc-addons/.github` (`../drycc-addons-github`):

```text
  profile/README.md              # Drycc Addons profile with banner and links
  assets/
    drycc-addons-banner.svg      # website banner layout with "Drycc Addons"
    drycc-addons-avatar.png      # 460x460 avatar using the same Drycc mark
    README.md                    # asset index, roles, usage and license
```

The Addons profile uses the same Drycc mark for brand continuity and
differentiates only through the banner/wordmark `Drycc Addons` and a factual
addons subtitle; it does not invent a second logo. Profile README images embed
`drycc-banner.svg` (and the addons banner) through absolute raw GitHub URLs
(`https://raw.githubusercontent.com/drycc/.github/main/assets/...`) so they
render on `github.com/drycc` regardless of how relative profile paths resolve.
`drycc-banner.png` is the 1200x630 social-preview image, not a raster of the
1280x320 SVG; it is used for the `.github` repository social preview when that
optional external setting is updated.

`assets/README.md` records the canonical file set, the token values, the rule
that copies in `website/static/img/`, Passport, and Dashboard stay
byte-identical for mark/favicon/banner, and the Apache-2.0 brand asset license
already stated in the website notice.

### 6.5 Organization profile content

- `drycc/.github/profile/README.md`: keep the existing factual statements
  ("Native to Kubernetes", "Open Source from Day One", x86/ARM64 support),
  display the new banner as a linked image, and link the website
  (`https://drycc.dev`) and GitHub organization.
- `drycc-addons/.github/profile/README.md`: title/wordmark `Drycc Addons`,
  display its banner, keep factual statements, and link `https://drycc.dev`
  and the `drycc-addons` organization. Do not copy the main org's CaaS
  positioning verbatim onto the addons profile.

Organization avatars and repository social preview images are not stored in
git by GitHub. The delivery includes `drycc-avatar.png` and
`drycc-addons-avatar.png` as tracked files and a final external step to upload
them in each organization's GitHub settings once the user authorizes it. The
same external step optionally uploads `drycc-banner.png` as the `drycc/.github`
repository social preview.

## 7. Passport Changes (`../passport`)

### 7.1 Scope inventory

- Vue SPA: `rootfs/web/src/styles/unified.css`, `rootfs/web/index.html`,
  `rootfs/web/public/favicon.ico`, `rootfs/web/src/assets/icons/drycc.svg`, and
  the 15 Vue components/views that currently use light `bg-white`/`slate-*`/
  `primary-*`/gradient classes (`NavBar`, `NavMenu`, `UserMenu`, `Dropdown`,
  `MainFooter`, `AccountSidebar`, `MessageSidebar`, `MessageRightSidebar`,
  `AccessTokenDelete`, and all six views), plus
  `rootfs/web/src/utils/messageContent.ts`, whose `v-html` formatter emits
  hardcoded light classes (`text-slate-800` for bold text and
  `bg-rose-50 text-rose-600 border-rose-100/60` for inline code).
- Server-rendered user pages: `rootfs/api/templates/base/layout.html`,
  `rootfs/api/templates/base/footer.html`, the OAuth authorize and user
  login/registration/password/message templates, `rootfs/api/static/css/main.css`,
  and `rootfs/api/static/icons/logo.svg`.

### 7.2 Implementation

- `rootfs/web/src/styles/unified.css`: replace the `#409eff` `@theme` primary
  scale with the token table in section 6.2; set `color-scheme: dark`, dark
  body background/text, Open Sans and Fira Mono `@font-face` declarations
  (fonts copied from `website/static/fonts/` into the Vite asset pipeline),
  and a focus-visible rule using `#60a5fa`.
- `rootfs/web/index.html`: declare Vite-processed SVG and ICO favicon links
  and `meta name="theme-color" content="#171717"`; keep the existing page
  title. Do not rely on files under `public/`: production sets `STATIC_URL =
  '/assets/'` and `STATIC_ROOT = web/dist/assets` while a catch-all SPA route
  serves `index.html` for unmatched paths, so `/favicon.*` at the root would
  return HTML. Store favicon sources under `src/assets/icons/` so Vite emits
  them into `assets/` (the `STATIC_ROOT` tree) and reference those emitted
  URLs; if a legacy root `/favicon.ico` request is required, add an explicit
  route before the SPA catch-all in the component implementation.
- Replace `src/assets/icons/drycc.svg` with the canonical mark and update
  `NavBar.vue` (the only component referencing the mark, including its compact
  mobile header) to render the mark directly without the blue container tile
  or `brightness-0 invert` filter, next to the white `Drycc` wordmark.
- Regenerate the 32x32 ICO from the canonical favicon and keep it alongside
  the SVG in `src/assets/icons/`; delete the unserved `public/favicon.ico`.
- Convert all SPA surfaces: dark header/footer, dark cards and panels, dark
  dropdown menus, dark message lists and detail panes, dark account/token/
  settings forms, status alerts, tables/tabs, and the overview hero/module
  cards. Remove light-only gradients and shadows; preserve layout grouping,
  responsive behavior, and all copy.
- Update `messageContent.ts`'s bold and inline-code classes to dark tokens
  (readable strong text and dark translucent rose code treatment) while
  preserving its escaping, allowed-format whitelist, and existing unit-test
  semantics; extend `messageContent.spec.ts` to assert the new classes.
- Server pages: update the CSS variables and rules in `main.css` to the same
  dark tokens; include `@font-face` declarations and copied Open Sans/Fira
  Mono files under `rootfs/api/static/fonts/` so server pages render the same
  typography as the SPA; wrap the page in the website-style dark canvas with a
  compact brand lockup (mark + `Drycc`) above the panel in `base/layout.html`;
  style panels, inputs, buttons, OAuth provider buttons, alerts, links, and
  the footer (`footer.html` loses the legacy gradient divider). Add the
  favicon link using `{% static 'icons/favicon.svg' %}` and `theme-color` to
  `layout.html`, replacing `static/icons/logo.svg` with the canonical mark.
  Set `data-theme="dark"` on the registration page's `.h-captcha` widget so
  the captcha matches the dark canvas. Email templates stay unchanged.

### 7.3 Passport tests

- Update existing Vitest component tests where they depend on changed DOM or
  class names.
- Add a focused unit test asserting the header renders the new mark asset and
  wordmark, and that `index.html` declares the SVG favicon and dark
  `theme-color`; add or extend a Django template test asserting the rendered
  login/authorize layout loads the new logo/favicon and dark stylesheet.
- Wire the existing web Vitest suite into the Passport test profile, following
  the Dashboard sibling implementation: install the node stack in
  `rootfs/Dockerfile.test` (test image omits the frontend build stage like
  Dashboard) and run the web unit suite from `rootfs/bin/test-unit`. Passport
  tracks `package-lock.json` and has no `yarn.lock`, so test-time
  `node_modules` bootstrapping uses `npm ci` against the tracked lockfile (not
  `yarn`), matching Dashboard and avoiding dependency drift.
- Align the Passport container build with that package manager choice:
  `rootfs/Dockerfile` uses `npm ci` + `npm run build` in its `build-app` stage
  instead of the lockfile-free `yarn install`; add `rootfs/.dockerignore`
  mirroring Dashboard (excluding `web/node_modules`, `web/dist`,
  `web/coverage`, `.venv`, caches, Dockerfiles/Makefile) so host test artifacts
  never enter image builds; add `web` to the `[flake8] exclude` list in
  `rootfs/setup.cfg` so style checks never scan `web/node_modules`. The
  existing `.woodpecker/test-linux.yml` already calls `make test`, so no
  separate pipeline step is added.
- Run `make test` (style + unit, now including web Vitest) and the web
  production build; run the repository's browser/e2e checks if the local test
  profile provides them.

## 8. Dashboard Changes (`../dashboard`)

### 8.1 Scope and ownership

The global design states only the cross-repository visual contract and
acceptance gates. Dashboard's internal component, view, and test file inventory
(including existing sidebar/ui-recipe and commercial visual specs that pin old
palette classes) belongs to the closed-source component design at
`dashboard/docs/specs/2026-12-27-brand-restyle-design.md`; do not copy that
inventory into this open-source global document.

In scope for Dashboard:

- `rootfs/web/src/assets/main.css` and the Vue SPA's current light-palette UI
  surfaces (layout, shared primitives, dialogs, commercial and runtime views,
  footer), migrated to section 6.2 tokens and section 6.3 treatments.
- `rootfs/web/index.html`: title `Drycc Dashboard`, `theme-color` `#171717`, and
  Vite-processed SVG/ICO favicon assets under `src/assets/icons/` emitted into
  `assets/` (same production static-routing rule as Passport; the current
  `public/favicon.ico` is not served under `STATIC_URL` `/assets/`).
- Canonical mark and favicon replacing `rootfs/web/src/assets/icons/drycc.svg`;
  header renders mark + white `Drycc` wordmark directly without the old tile.
- Self-hosted Open Sans and Fira Mono with upstream license texts.
- `rootfs/api/templates/api/passport_login.html` as a self-contained page with
  inline dark token CSS and inline SVG/data-URI mark plus system sans stack; no
  Vite-hashed or `STATIC_ROOT` references, no form/action/route change.
- No Mock Service, API client, store, router, or backend behavior changes;
  visual changes must not require fixture changes.

### 8.2 Component requirements

- Replace the `#409eff` primary scale with section 6.2 tokens and the
  section 6.2.1 accessibility overrides; set `color-scheme: dark`, dark
  canvas/text, and the website font stack.
- Rewrite shared component classes and every light-palette surface to the
  website dark treatments while preserving layout density, responsive
  behavior, semantic status colors (success/warning/danger/info/neutral),
  unknown/error states, keyboard behavior, and all `data-test` attributes.
- The component design records the complete file/class mapping and the
  complete list of visual unit specs to update, including `sidebar-visual` and
  `ui-recipes` in addition to the other visual specs.

### 8.3 Dashboard tests

- Update all visual unit specs that pin old classes to assert the new semantic
  classes and dark treatments while retaining structural/accessibility
  assertions; update header/topbar tests for the new mark, wordmark, favicon,
  and `theme-color`.
- Keep Cypress e2e flows unchanged and green over the Mock Service; run
  `make test-style`, `make test-unit`, `npm run build`, and `npm run test:e2e`
  (full profile before claiming completion).

## 9. Documentation Updates

- This workflow spec is the cross-repository brand/theme authority.
- Update `passport/AGENTS.md` and `dashboard/AGENTS.md` in the same commits as
  their implementation to state that the website dark token system, the
  section 6.2.1 accessibility overrides, and the canonical mark from
  `drycc/.github/assets/` are the visual baseline; older component specs that
  describe the light palette are superseded for current UI work (do not edit
  historical dated specs).
- Add the component-local migration/test design documents under
  `passport/docs/specs/2026-12-27-brand-restyle-design.md` and
  `dashboard/docs/specs/2026-12-27-brand-restyle-design.md`; they record only
  repository-local file scope, class mapping, and verification and link here
  instead of duplicating the global design.
- Add a short `assets/README.md` in both `drycc/.github` and
  `drycc-addons/.github` documenting the brand asset family, roles, usage
  rules, and license, so every registry link resolves.
- Update `workflow/AGENTS.md` with the cross-repository brand rule once the
  assets and console restyles land: canonical brand assets live in
  `drycc/.github/assets/`, the website dark token system is the visual
  baseline, consoles copy it with the documented accessibility overrides, and
  this design document is the link target. Do not describe the target as
  implemented before verification.
- No website documentation changes are required because the website is the
  unchanged reference; update `website` only if a verification reveals the
  copied canonical files differ.

## 10. Verification

Per repository, run the declared profile and record every skipped or blocked
check:

1. `drycc/.github` and `drycc-addons/.github`: validate SVG XML and dimensions,
   confirm README image URLs target existing files on the default branch, verify
   marks/favicons are byte-identical to `website/static/img/` sources; for the
   avatar PNGs verify 460x460 PNG dimensions and visual legibility at small
   sizes.
2. Passport: `make test` (style + unit, including the newly wired web Vitest),
   `rootfs/web npm run build`, template response checks, and any repository
   browser/e2e profile; verify production-served favicon URLs resolve to the
   emitted SVG/ICO under `/assets/` (not SPA `index.html`); grep the tracked
   source for `#409eff`, `#FD2C55`, and old logo/favicon references.
3. Dashboard: `make test-style`, `make test-unit`, `npm run build`,
   `npm run test:e2e`; grep the source for the old palette/logo; confirm the
   production build contains no old logo asset, favicon URLs resolve to
   emitted assets under `/assets/`, and fonts load from local assets.
4. Both consoles: verify keyboard focus visibility, contrast of body/muted/
   badge text on dark surfaces, dialogs/inbox/account menus, forms and selects,
   empty states, and reduced-motion behavior; confirm no runtime network
   requests for fonts or images.
5. Cross-repo parity: compare `sha256sum` of the canonical mark, favicon, and
   banner copies across `drycc/.github`, `website`, `passport`, and `dashboard`.
6. External confirmation: after explicit user approval, upload the two avatar
   PNGs in GitHub organization settings, optionally upload `drycc-banner.png`
   as the `drycc/.github` repository social preview, and verify the rendered
   organization profile pages and avatars.

## 11. Delivery Sequence

1. Finalize and commit this design (workflow); update `workflow/AGENTS.md`
   and the registry statuses in the workflow completion commit once the
   subsystems below are implemented and verified.
2. Add canonical assets and brand asset README to `drycc/.github`; update its
   profile README; add the addons banner/avatar and profile README to
   `drycc-addons/.github`. Commit one brand commit per repository.
3. Restyle Passport (SPA + server templates + fonts + favicon + logo) with
   tests, its component design document, `passport/AGENTS.md`, and registry
   status; commit.
4. Restyle Dashboard (SPA + sign-in template + fonts + favicon + logo) with
   tests, its component design document, `dashboard/AGENTS.md`, and registry
   status; commit.
5. Run the full verification above, report any unavailable checks honestly,
   and only then perform authorized git pushes and GitHub organization avatar
   uploads.

## 12. Calls Made for Review

- Canonical home for the brand kit is `drycc/.github/assets/`; website copies
  remain in place and must match. Addons reuses the same mark and only varies
  the banner/wordmark.
- Header wordmark becomes `Drycc` in both consoles to match the website;
  product titles remain in page metadata/content.
- Explicit semantic Tailwind tokens replace the `#409eff` primary scale rather
  than remapping default palette classes.
- Solid primary buttons use the accessible `#2563eb`/`#1d4ed8` override and
  `#737373` is restricted to disabled/decorative text; this is the only
  intentional token divergence from the website, recorded in section 6.2.1.
- Passport's server-rendered login/authorize pages are in scope, and Passport's
  existing Vitest suite is wired into its test profile following Dashboard;
  Dashboard's admin site and transactional email templates are out of scope,
  and the dashboard sign-in page uses inline styles/mark to avoid static wiring.
- Fonts are vendored from the website's self-hosted directories with their
  upstream license texts; no CDN or new font dependency.
- GitHub organization avatar and social settings updates are manual external
  actions and require explicit authorization at delivery time.
- Favicons are emitted by Vite under `assets/` (the production `STATIC_ROOT`
  tree) rather than placed in unserved `public/` root paths.
- Dashboard's internal component/test inventory lives only in its component
  design; the global document keeps the cross-component visual contract and
  acceptance gates.
- Website `rem` values are 10px-based and are converted (16px card radius,
  6px button radius) for Tailwind's 16px root.
- Passport server pages load copied self-hosted fonts and set the hCaptcha
  widget to dark theme; web test bootstrapping uses `npm ci` with the tracked
  `package-lock.json`; Passport gains the Dashboard-equivalent
  `rootfs/.dockerignore`, flake8 `web` exclusion, and `npm ci` Docker builds.
