# A whole-page cache, and the content version in one statement (#121)

Short design, 2026-12-01. Roadmap "Performance and caching", block step 2 (C1).

## Why

Every public visit that is not a 304 draws the whole page: the resolver, the
blocks, the theme's templates. Only rich text, tables and code are cached, per
block. A site behind Cloudflare with `PUBLIC_SHARED_CACHE_SECONDS` set is
shielded by the CDN; a site **without a CDN** (the owner's question: "does this
consider also a cache without cloudflare") is not shielded at all, and a spike
of visitors is a spike of full renders on a small host. Even a 304 pays four
statements for the content version before it can answer.

The goal: a page is drawn once per change and served from a stored copy after
that, on every site, with or without a CDN, and a published change shows on the
very next request, as it does today.

## Goals

1. **A whole-page cache inside Rails**, in the cache store every site already
   runs (Solid Cache in production; no new service). It stores the rendered
   body of a public page under the ETag `PagesController#show` already
   computes, plus the request's path and format. A hit sends that body with the
   same headers a render would have sent.
2. **The content version in one statement** on a request with nothing due,
   while a scheduled page, post or change still shows at its exact time.
3. **Measured before and after**, locally on the production image: requests per
   second, p50/p95 response time and statements per request, for a 200 and a 304
   on a page with several block types. The figures go in the pull request. The
   Hetzner load test confirms them later.

## Non-goals

- The CDN purge on publish (block step 3, C4) and the "Clear cache" button (C6).
- Caching a search's answer, a 404, a redirect, the preview or anything in CS
  Studio. A search stays `private, no-store`.
- Fragment caching beyond what exists (C5).
- A per-page cache lifetime (C8).

## Anti-goals

- A visitor sees an old page after a publish: never. The key holds the content
  version, so a publish is a miss at once.
- A visitor sees something that was meant for someone else: never. A public page
  is the same answer for everyone (the `Cookieless` wall, `PublicSite::SharedCache`'s
  "why it is safe to share"); nothing the cache stores reads the visitor.
- A theme that does something uncacheable breaks silently. `Theme::Check`
  already refuses a template that caches, reads the clock or queries on its own;
  the cache relies on the same promise the ETag relies on today.

## Approaches

1. **Store the body in Rails under the ETag key (chosen).** The ETag is already
   "everything the response is built from" and is reviewed with every change that
   adds an input. Keying the stored body on it means the cache can never be
   staler than a 304 would be. Cost: a hit still resolves the path and reads the
   version (now one statement), but draws nothing.
2. **Rack-level or proxy cache (Thruster's own cache, `Rack::Cache`, nginx).**
   Cheapest per hit, but it can only follow `Cache-Control`, so a publish would
   show after the lifetime, not at once, which is the anti-goal above, and it
   would need a purge we do not have yet (C4).
3. **Version-only key (path + language + version), no ETag.** Simpler key, but it
   misses every other input the ETag already lists (the settings row, the deploy,
   the theme, the year, encryption keys, the stylesheet), each of which would
   have to be found again.

## The design

### The cache

- **Where:** `PagesController#show`, the `:found` answer, after the ETag is
  computed and only when `stale?` says the client needs a body. On a miss it
  renders, then stores. On a hit it sends the stored body.
- **Key:** `["page", ETag parts…, request.path, format]`. The ETag parts are the
  array already passed to `stale?`, extracted into one method so the key and the
  ETag cannot drift.
- **Stored:** the body and its content type. Headers are not stored: the action
  sets `Cache-Control` and the ETag as today, before the hit or the render.
- **Not stored:** a page whose Code block was left plain because the request's
  highlighting budget ran out (`CodeHighlight.late?`, the case that already drops
  the ETag); a search; anything with the development-only stale-stylesheet
  notice (it is in the key anyway, but there is no reason to keep it).
- **Size and age:** an `expires_in` of one day, so a page nobody visits leaves
  the store, under the store's existing `max_size` (256 MB). A page is tens of
  kilobytes.
- **The test environment** keeps `:null_store`. Tests of the cache use a memory
  store set around them, as `CounterStore` does.
- **Restore and console writes:** `public_site:after_restore` already empties
  `Rails.cache`; `public_site:bump_version` moves the version, so it is a miss.

### The content version

Today: the counter plus three maxima (newest `published_at` of pages, of posts,
newest copy `live_at` in force), because a scheduled thing goes live by the
clock with no write.

New: the version row gets a column, `next_change_at`: the earliest moment
something scheduled comes into force (a page's or post's `published_at` in the
future, a copy's `live_at` in the future). A request reads the row once:

- `next_change_at` empty or in the future: the version is the counter. **One
  statement.**
- `next_change_at` passed: a change came into force. The request bumps the
  counter and recomputes `next_change_at` from the rows in one short statement
  that only one request wins (`UPDATE … WHERE next_change_at <= now()`), then
  uses the new counter. A request a second after the time gets the new page, as
  today.

Every path that schedules something lowers `next_change_at` to its time; they
all go through the services and `bump_version!` already. The five-minute
`SyncWentLiveJob` also recomputes `next_change_at` from the rows, as a safety net
for a schedule written around the services.

## Checks a builder must make

- Every input of the ETag is still in it after the extraction; the existing ETag
  tests pass unchanged.
- A Form block's signed draw time stays valid from a cached page: it has no
  expiry by design (`Forms::Drawn`), so it does.
- A scheduled page, post and change show at their time with the cache on.
- A publish, a settings save, a deploy (code revision) and a theme change are
  each a miss.
- Statements per request, counted with the existing `capture_sql` helpers: a hit
  draws no block and reads one version row.

## Left to the builder

The column's migration and its CHANGELOG entry under `### Migrations`; the
reference text in `docs/reference/page-tree-and-routing.md` (or wherever the
public ETag is described) and `hosting.md`; whether the hit and miss are counted
in telemetry as a span attribute; the guide pages (integrators: how caching
works; administrators: improve a site's speed).
