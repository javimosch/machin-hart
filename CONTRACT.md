# The hart publish contract

hart hosts **finished, self-contained pages**. You submit body content; the daemon wraps it in a
`<!doctype>…<head>…</head><body>…</body>` skeleton and serves it under a strict, sandboxed CSP.
This is the same envelope that wraps Claude's own artifacts: it renders the page while neutering
it as an attack or exfiltration vector.

## What you submit

- **One file, everything inlined.** Write the page content directly — no `<!doctype>`, `<html>`,
  `<head>`, or `<body>` wrapper (hart injects those). A leading `<title>` / `<style>` / `<script>`
  is fine (artifact convention).
- **Inline all CSS and JS.** Embed images/fonts as `data:` URIs.
- **No network.** `fetch` / `XMLHttpRequest` / `WebSocket` are blocked by CSP (`connect-src`
  absent ⇒ `default-src 'none'`).

## The CSP (served on every artifact)

```
default-src 'none';
img-src data: blob:; media-src data: blob:; font-src data:;
style-src 'unsafe-inline'; script-src 'unsafe-inline' 'unsafe-eval';
base-uri 'none'; form-action 'none'; frame-ancestors 'self'
```

Plus `X-Content-Type-Options: nosniff`, `X-Frame-Options: SAMEORIGIN`, `Referrer-Policy:
no-referrer`. Private artifacts also get `Cache-Control: no-store`. JSX artifacts add `'self'` to
`script-src` (only) so the same-origin React/Babel runtime can load — still no external host, still
no network.

*(A future hardening step is serving artifacts from a dedicated origin distinct from the control-
plane API, so a hostile page can't reach same-origin API routes. Today both share one origin;
the default-deny CSP + no API cookies on the artifact path keep the blast radius small.)*

## Publish-time lint

`hart publish` runs the linter before storing. Findings are `{level, rule, note}`:

| Rule | Level | Trigger |
|---|---|---|
| `external-script` | **error** | `<script src="http…">` |
| `network-fetch` | **error** | `fetch(` |
| `network-xhr` | **error** | `XMLHttpRequest` |
| `network-ws` | **error** | `new WebSocket` |
| `external-css` | warn | `<link rel="stylesheet" href="http…">` |
| `external-import` | warn | `@import url(http…)` |
| `external-img` | warn | `<img src="http…">` — will never load (`img-src data: blob:`); embed as a `data:` URI |
| `external-asset` | warn | `src="http…"` |
| `nested-document` | warn | body contains `<!doctype` or `<html` |
| `unclosed-tag` | warn | more opening than closing tags for `div span section ul ol table main header footer nav article button form script style` |

**Errors block publish** (HTTP 422) — inline the offending resource, or pass `--force` to publish
anyway (escape hatch; the page's external refs will simply fail under CSP). Warnings never block.
`hart publish --dry-run` (API: `dry_run=1`) returns `{would_block, lint}` and stores nothing, so an agent can
self-correct before shipping.

*(The linter is a cheap substring scan — good enough to catch the common cases and teach the
contract. A DOM-accurate pass is a later hardening step.)*

**Content type is not trusted.** The body is classified by its content (must contain `<`, or be a
JSON/form envelope), not by `Content-Type`: `application/octet-stream` with an HTML body is
stored as HTML.

**Full documents are served nested.** A full `<!doctype><html><head><body>` document published as a
body is placed inside the wrapper's `<body>` exactly as submitted (nothing is stripped or moved);
browsers cope, but prefer submitting body content only. This raises the warn-only
`nested-document` lint. The document's `<title>` is read (HTML untouched) and used as the page
title unless an explicit `--title` / `meta name=title` is given; a leading `<title>` in a
fragment counts too.

**Errors are JSON everywhere** — `{"ok":false,"error":…}` — including 404 pages and the 413 body
cap (`{"ok":false,"error":"request body exceeds the limit of N bytes","limit_bytes":N}`).
`GET /v1/artifacts/<owner>/<slug>` returns 404 for missing/deleted artifacts (never 403) and
includes `visibility` and `has_read_key`.

## Strict parameters (`POST /v1/publish`)

Publish never silently coerces or ignores a parameter — a typo on the privacy control must not
downgrade to public-by-URL. Failures are `400` with a structured body and **nothing is stored**:

- **Unknown param** (query string, JSON envelope key, or form field) →
  `{"ok":false,"code":"unknown_param","unknown":["visibilty"],"accepted":[…]}`.
- **Invalid enum value** → `{"ok":false,"code":"invalid_param","param":"visibility","value":"privte","accepted":[…]}`.
  Enums: `visibility` = `unlisted|public|private|team`, `csp_mode` = `strict|landing|custom`,
  `format` = `html|jsx` (an empty value means the default).
- **Accepted params:** `owner artifact id title format visibility read_key csp_mode csp_policy agent
  run parent tags meta fresh unguessable force live no_chrome dry_run` (`dry` / `dry-run` are aliases
  of `dry_run`). JSON/form bodies additionally take `html` (or `content` / `body`) for the page.
- **`owner` / `artifact` are never normalized.** They must already match `^[a-z0-9]+(-[a-z0-9]+)*$`
  (lowercase ASCII letters/digits, single inner hyphens; no uppercase, `_`, `.`, spaces, unicode,
  leading/trailing/double hyphens). Otherwise `400 {"ok":false,"error":…,"param":"owner","pattern":"^[a-z0-9]+(-[a-z0-9]+)*$"}`
  and nothing is stored, so `Bad_Slug` can never collide with `bad-slug`. The same check applies to
  every owner/artifact param (list, stale, team, admin mv `to`, CLI flags, MCP). Ids already stored
  are unchanged and keep working.
- **Extra params are rejected.** Clients sending params outside this list (e.g. `chrome=`, cache busters like `_=123`) get `400 unknown_param` with the accepted list. Every occurrence of a repeated enum/dry param is validated, not just the last.
- **`dry_run`** (`1`/`true`; also `?dry=1`, `?dry-run=1`, JSON `{"dry_run":true}`) lints and returns
  `{ok, dry_run:true, would_block, bytes, lint}` without storing anything. Any other value than
  `0|1|true|false` is `400`.

## Versioning

Every publish to the same artifact (`--owner/--artifact`, or `--id`) mints the next version;
`latest` always tracks the newest.
- `/a/<owner>/<artifact>` and `…/latest` → newest
- `…/v<n>` → **immutable pin** (content + title frozen at that version)

Workflow: `hart publish x.html --owner a --artifact p` (→ v1) → re-publish the same (→ v2).
`hart rollback <id> <v>` re-points `latest` at an older version (non-destructive; the next publish
still appends `MAX(version)+1`).

## Data (template + live data)

An artifact carries a mutable **data slot** separate from its versioned HTML. Publish a template
once; update the data with `hart data <id> '<json>'` and the page re-renders — no re-upload. The
data reaches the page two ways:

- **`{{key}}`** placeholders in the markup are substituted with top-level values, **HTML-escaped**; `{{{key}}}` is the explicit raw opt-in. Data must be valid JSON (object/array) — `POST /v1/data` returns 422 `invalid_json` otherwise.
- **`window.HART_DATA`** is injected as a JS global for scripts / JSX / charts to read (`<`, `>`, `&`, U+2028/9 are `\u`-escaped so data cannot close the script tag). Pinned `/v<n>` versions keep the data they had; only the newest-published version tracks data pushes. A rollback serves that version's own frozen data; `data.json` stays live. `{{key}}` also escapes space/`=`/backtick (safe in unquoted attributes), but URL attributes (`href="{{u}}"`) are not sanitized.

Data is a pointer, not a version (updating it doesn't mint a new version).

## JSX

`hart publish app.jsx --format jsx` — author React/JSX. The daemon serves a **same-origin** runtime
(`/_hart/runtime/{react,react-dom,babel}.js`) and transpiles **in the browser** via
`Babel.transform` (classic runtime — the automatic runtime emits `import` statements that fail
outside a module). `React`/`ReactDOM` are globals; render into `#root`. Keeps pages small (runtime
cached per-origin) and inside the sandbox (`script-src` gains `'self'` for the runtime only,
`'unsafe-eval'` for the transform). No build step, no CDN.

## Visibility

Set with `--visibility` at publish (or `hart visibility <id> <mode>` later):

| Mode | Read | Listed |
|---|---|---|
| **unlisted** *(default)* | public (anyone with the URL) | no |
| **public** | public | yes — `/explore` and `/o/<owner>` |
| **private** | **gated** — password | no |

A **private** artifact requires a read key: a browser is shown a password **unlock page**
(`POST /a/<id>/unlock` → an HMAC-signed cookie), and an agent sends an **`X-Hart-Read-Key`** header.
**`private` without a read key is refused**: `POST /v1/publish` and `/v1/visibility` return `422`
`{"ok":false,"code":"private_requires_read_key"}` and change nothing — a publish never reports
`"visibility":"private"` unless it is actually gated. (Legacy private rows that have no key fail
closed: only the admin token / owner key can read them, and they never appear in search.)
Reads are otherwise always public (unlisted ≠ secret — the URL is just not advertised).

**Discovery is not reading.** `/v1/search`, `/v1/artifacts`, `/v1/skills/<owner>` and `/v1/stale`
return only `public` artifacts unless the request proves more: the owner key (that owner's
everything), a team member key, a read key (search: what it unlocks), or the admin token. An owner
that never set a key can be enumerated only by the admin. The owner key and admin token can also
download the stored body (`/v1/artifacts/<id>/html`) of a private artifact.

## Ownership

The first write to a new `--owner` claims the namespace. Pass `--owner-key <secret>` (header
`X-Hart-Owner-Key`) to claim it with a key; afterwards every write to that owner requires the key
(else `403`). This protects a namespace even on a free/tokenless instance.
