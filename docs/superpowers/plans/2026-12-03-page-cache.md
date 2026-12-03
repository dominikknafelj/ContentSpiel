# Whole-page cache and one-statement content version Implementation Plan

> **For agentic workers:** REQUIRED SUB-SKILL: Use superpowers:subagent-driven-development (recommended) or superpowers:executing-plans to implement this plan task-by-task. Steps use checkbox (`- [ ]`) syntax for tracking.

**Goal:** A public page is drawn once per change and served from `Rails.cache` after that, on every site with or without a CDN, and the content version costs one statement on a request with nothing due.

**Architecture:** The version row (`public_site_versions`) gains `next_change_at`, the earliest moment something scheduled comes into force; reading the version is one statement unless that moment has passed, when one request moves the counter and recomputes it. `PagesController#show` stores the rendered body under the ETag parts it already computes plus the path and format, and answers later requests from it.

**Tech Stack:** Rails 8.1, Postgres, Solid Cache (production), Minitest.

**Spec:** `docs/superpowers/specs/2026-12-01-page-cache-design.md`

## Global Constraints

- CMS changes are generic for every site; nothing Nordlicht.
- No new service and no new gem.
- Read `docs/reference/writing-tests.md` before writing a test, `docs/reference/page-tree-and-routing.md` and the comments in `app/models/public_site.rb`, `app/models/public_site/version.rb` and `app/controllers/pages_controller.rb` before changing them.
- The clock is Ruby's (`Time.current`), handed to SQL as a bound value, never `now()`/`CURRENT_TIMESTAMP`: the tests travel in time with `travel_to`, which Postgres does not see.
- Queries follow CLAUDE.md "Queries are Active Record, then Arel, then SQL": a SQL string only where Arel has no node (an upsert's `ON CONFLICT`), with `# sql: <reason>`; Arel through `SqlNodes`.
- Every write to the version table carries the `# version: …` mark `test/lib/version_bump_test.rb` asks for.
- A comment states a current invariant, hazard or reason, never history or plan steps; match the surrounding comment density.
- A migration is listed under `### Migrations` in `CHANGELOG.md`'s `## Unreleased` with its version (`bin/changelog-guard`).
- The test environment keeps `:null_store`; a cache test swaps in `ActiveSupport::Cache::MemoryStore` and restores it in `teardown`, as `test/integration/public_render_cache_test.rb` does.
- Commits end with `Co-Authored-By: Claude Opus 5.5 <noreply@anthropic.com>` and `Claude-Session: https://claude.ai/code/session_01B1T44ndwnt9ofQCkDEUcKT`. Never skip hooks. `bin/rubocop` and `bin/rails zeitwerk:check` clean.
- Browser tests run one file at a time, only when `sysctl -n vm.loadavg` is under 6.

## Review Focus

1. A scheduled page, post or change while the cache is on: the stored page must not outlive the instant it comes into force (a listing that should now show the post). Pinned in Task 2's "a scheduled post appears in a cached listing at its instant".
2. Two requests reading the version after `next_change_at` passed: the counter moves once, not twice, and both answer the new value. Pinned in Task 1's "two readers after the instant move the counter once".
3. A schedule written around the services (a console `update_columns`) is caught within five minutes by the sweep. Pinned in Task 1's sweep test.
4. A HEAD request and a request with an unrelated query (`?utm_source=x`) on a cached page get the same headers and status as a GET. Pinned in Task 2.
5. The two languages of one page, and a page and its post at different paths, never share an entry. Pinned in Task 2.

---

### Task 1: The content version in one statement

**Files:**
- Create: `db/migrate/20261203120000_add_next_change_at_to_public_site_versions.rb`
- Modify: `db/schema.rb` (by the migration), `app/models/public_site/version.rb`, `app/models/public_site.rb` (`content_version` and its comment), `app/models/concerns/publishable.rb`, `app/models/publishing/version.rb`, `app/jobs/public_site/sync_went_live_job.rb`, `CHANGELOG.md`
- Test: `test/models/public_site/version_test.rb`, `test/jobs/public_site/sync_went_live_job_test.rb` (create if absent)

**Interfaces:**
- Produces: `PublicSite::Version.current(now: Time.current) -> Integer` (one statement while `next_change_at` is nil or after `now`); `PublicSite::Version.note_change_at!(time) -> nil` (lowers `next_change_at` to `time` when `time` is earlier or the column is nil; never moves the counter); `PublicSite::Version.next_change_after(now) -> Time | nil` (the earliest `published_at > now` of kept pages and posts and `live_at > now` of `Publishing::Version`); `PublicSite.content_version -> String` (now the counter's digits alone). Later tasks use only `PublicSite.current_content_version`, unchanged.

- [ ] **Step 1: Write the failing tests** in `test/models/public_site/version_test.rb`. Keep every existing test; they must pass unchanged in meaning (the version moves at the instant of a scheduled post, page or change, and not one second before).

```ruby
test "reading the version is one statement while nothing is due" do
  create_post(title: "Live")
  PublicSite::Version.bump!
  statements = capture_sql { PublicSite.content_version }
  assert_equal 1, statements.size, statements.join("\n")
end

test "a schedule lowers next_change_at and leaves the counter alone" do
  post = create_post(title: "Later", published: false)
  at = 2.days.from_now.change(usec: 0)
  before = PublicSite::Version.current
  ok(Posts::Save.call(post, attributes: { published_at: at }))
  assert_equal before, PublicSite::Version.current
  assert_equal at, PublicSite::Version.find(PublicSite::Version::ROW_ID).next_change_at
end

test "two readers after the instant move the counter once" do
  post = create_post(title: "Later", published: false)
  at = 1.hour.from_now.change(usec: 0)
  ok(Posts::Save.call(post, attributes: { published_at: at }))
  before = PublicSite::Version.current
  travel_to(at + 1.second) do
    first = PublicSite::Version.current
    second = PublicSite::Version.current
    assert_equal [ before + 1, before + 1 ], [ first, second ]
    assert_nil PublicSite::Version.find(PublicSite::Version::ROW_ID).next_change_at
  end
end

test "the next schedule after a due one is kept" do
  first = create_post(title: "First", published: false)
  second = create_post(title: "Second", published: false)
  ok(Posts::Save.call(first, attributes: { published_at: 1.hour.from_now.change(usec: 0) }))
  later = 3.hours.from_now.change(usec: 0)
  ok(Posts::Save.call(second, attributes: { published_at: later }))
  travel_to(2.hours.from_now) do
    PublicSite::Version.current
    assert_equal later, PublicSite::Version.find(PublicSite::Version::ROW_ID).next_change_at
  end
end
```

In `test/jobs/public_site/sync_went_live_job_test.rb`:

```ruby
test "the sweep finds a schedule written around the services" do
  post = create_post(title: "Console", published: false)
  at = 1.hour.from_now.change(usec: 0)
  post.update_columns(published_at: at) # version: none (the test's write around the services)
  PublicSite::SyncWentLiveJob.perform_now
  assert_equal at, PublicSite::Version.find(PublicSite::Version::ROW_ID).next_change_at
end
```

- [ ] **Step 2: Run them to see them fail**

Run: `bin/rails test test/models/public_site/version_test.rb test/jobs/public_site/sync_went_live_job_test.rb`
Expected: the five new tests FAIL (no column `next_change_at`, four statements).

- [ ] **Step 3: The migration.** `add_column :public_site_versions, :next_change_at, :datetime` (nullable), and in the same migration set it once from the rows (`PublicSite::Version.next_change_after` cannot be used in a migration: write the three `MIN`s through the migration's own small `Class.new(ActiveRecord::Base)` models or an `execute` with `# sql:`). Run `bin/rails db:migrate` and `bin/rails db:test:prepare`. Add the CHANGELOG `### Migrations` line: "`20261203120000` adds `public_site_versions.next_change_at`, the next moment something scheduled comes into force, filled from the rows; no action needed."

- [ ] **Step 4: Implement `PublicSite::Version`**: `current(now:)` reads `counter, next_change_at` in one `pick`; when `next_change_at` is at or before `now`, one `UPDATE … SET counter = counter + 1, next_change_at = <recomputed> WHERE id = ROW_ID AND next_change_at <= :now RETURNING counter` (Arel `update_all` cannot return: an `ON CONFLICT`-free `UPDATE … RETURNING` with `# sql:` is allowed); a reader whose UPDATE matched no row (another reader won) reads the row again. `next_change_after(now)` is `[Page.kept, Post.kept].map { where(published_at: now.next…) }.minimum(:published_at)` and `Publishing::Version.where(arel live_at > now).minimum(:live_at)`, the least of the three, computed in Ruby before the UPDATE and handed to it as a bound value. `note_change_at!(time)` is an upsert whose conflict branch writes `LEAST(COALESCE(next_change_at, excluded.next_change_at), excluded.next_change_at)`. `bump!` and `jump_past!` leave `next_change_at` alone.

- [ ] **Step 5: Call `note_change_at!`** from `Publishable` (an `after_commit` when `published_at` was saved and is after `Time.current`) and from `Publishing::Version` (an `after_create_commit` when `live_at` is after `Time.current`), each through `ActiveRecord.after_all_transactions_commit` like `bump_version!`. An unscheduled or rescheduled-later record leaves an early `next_change_at`; that is harmless (one extra bump) and the comment says so.

- [ ] **Step 6: `PublicSite.content_version`** becomes `PublicSite::Version.current.to_s`; rewrite its comment (what the version now is, why one statement, how the clock's changes are caught: the schedule writers, the reader past the instant, the sweep). `SyncWentLiveJob#perform` also calls `PublicSite::Version.note_change_at!(PublicSite::Version.next_change_after(Time.current))` when that is non-nil, and its comment names the safety net.

- [ ] **Step 7: Run the tests**

Run: `bin/rails test test/models/public_site/ test/jobs/public_site/ test/lib/version_bump_test.rb test/integration/public_render_cache_test.rb test/integration/public_shared_cache_test.rb test/controllers/pages_controller_test.rb`
Expected: 0 failures, 0 errors. Then the whole unit suite `bin/rails test`: 0 failures.

- [ ] **Step 8: Commit** — `perf: the content version is one statement; the next scheduled moment is kept on the version row (#121)`

### Task 2: The whole-page cache

**Files:**
- Create: `app/models/public_site/page_cache.rb`
- Modify: `app/controllers/pages_controller.rb`
- Test: `test/integration/public_page_cache_test.rb`

**Interfaces:**
- Consumes: `PublicSite.current_content_version` (Task 1), unchanged.
- Produces: `PublicSite::PageCache.read(key) -> String | nil`, `PublicSite::PageCache.write(key, body) -> void` (`expires_in: PublicSite::PageCache::KEEP_FOR`, `KEEP_FOR = 1.day`), `PublicSite::PageCache.key(etag_parts, path:, format:) -> Array` (`["page", *etag_parts, path, format.to_s]`). In `PagesController`, a private `public_etag_parts(keys) -> Array` holds the array that `stale?` is given today, used for both the ETag and the key.

- [ ] **Step 1: Write the failing tests** in `test/integration/public_page_cache_test.rb`, on a `MemoryStore` (setup and teardown as in `public_render_cache_test.rb`), with a page holding a rich-text, a code and a form block, published:

```ruby
test "the second visit is answered from the store and draws no block" do
  get path
  assert_response :ok
  first = response.body
  statements = capture_sql { get path }
  assert_equal first, response.body
  assert_no_match(/content_blocks/, statements.join("\n"))
end

test "a publish is a miss at once" do
  get path
  ok(Pages::Save.call(@page, translations: { "en" => { title: "Changed" } }))
  publish_changes(@page)
  get path
  assert_includes response.body, "Changed"
end

test "a settings save is a miss" # the site title changes in the body

test "the two languages of a page are two entries" # de and en bodies differ, each served twice

test "a search, a 404 and a redirect are never stored" # Rails.cache has no "page" key after each

test "a page whose code ran out of time is not stored" # stub CodeHighlight.late? true: no "page" key written

test "a HEAD and a request with an unrelated query get the GET's status and headers" # ?utm_source=x: same ETag, Cache-Control, 200; HEAD body empty

test "a scheduled post appears in a cached listing at its instant" do
  # a listing page cached; a post scheduled 1 hour on; at +1 second the listing body names it
end

test "a 304 still answers before the store is read" # If-None-Match with the ETag: 304, no cache read event
```

Write the five one-line tests as full tests with their assertions; the comment is their assertion.

- [ ] **Step 2: Run them to see them fail**

Run: `bin/rails test test/integration/public_page_cache_test.rb`
Expected: the store and miss tests FAIL (no `page` entry is ever written).

- [ ] **Step 3: Implement `PublicSite::PageCache`** (plain module; a comment block in the style of `PublicSite::SharedCache`: what is stored, under what, why it is safe to share, what is never stored, why a day).

- [ ] **Step 4: Wire `PagesController#show`**: inside `if stale?(etag: public_etag_parts(keys), public: true)`, read the entry; on a hit `render html: body.html_safe, layout: false` with the `text/html` content type and skip `assign_record`/`preload_page_images`; on a miss render as today, then write `response.body` unless `CodeHighlight.late?`. The ETag comment gains one line: the same parts key the stored page. Set the current span's attribute `content_spiel.page_cache` to `"hit"` or `"miss"` (`OpenTelemetry::Trace.current_span.set_attribute`).

- [ ] **Step 5: Run the tests**

Run: `bin/rails test test/integration/public_page_cache_test.rb test/integration/ test/controllers/`
Expected: 0 failures. Then, at load under 6, the browser files `test/system/form_block_test.rb`, `test/system/gallery_block_test.rb` and `test/system/search_test.rb` (whichever exist), one at a time: 0 failures.

- [ ] **Step 6: Commit** — `perf: a public page is drawn once per change and served from the cache store (#121)`

### Task 3: Documentation, measurement and the changelog

**Files:**
- Modify: `docs/reference/page-tree-and-routing.md` (or the reference file that describes the public ETag and `PUBLIC_SHARED_CACHE_SECONDS`; find it with `grep -rln "PUBLIC_SHARED_CACHE_SECONDS" docs/reference`), `docs/reference/hosting.md` if it describes per-request cost, `docs/roadmap.md` (block step 2 and table step 1 marked shipped with the PR), `CHANGELOG.md` (`### Changed`)
- Create: nothing committed for the measurement.

- [ ] **Step 1: Reference text.** Where the public ETag is described, add the whole-page cache: what it stores, its key, what is never stored, `KEEP_FOR`, that the test environment's null store hides it, and the version's one statement with `next_change_at`. Remove any sentence that says the version is four queries.

- [ ] **Step 2: CHANGELOG** `### Changed`: "A public page is drawn once per change and served from the cache store after that (Solid Cache, no new service), with or without a CDN; a publish shows on the next request as before. The content version is one statement instead of four."

- [ ] **Step 3: Measure, before and after.** Build two images locally with `docker build` (allowed; never `docker push`): one from `origin/main`, one from this branch. Run each against a fresh local database `content_spiel_bench` on the compose Postgres (port 5433; never port 3100, never `content_spiel_nordlicht`), on port 3200, with a throwaway `SECRET_KEY_BASE`, `PUBLIC_HOST=http://localhost:3200`, `SETUP_TOKEN`, and content made with the development seed's showcase (load it into the bench database with `RAILS_ENV=development DATABASE_URL=… bin/rails db:prepare db:seed` from the worktree, or the nearest equivalent that gives a page with many block types). With `ab -n 2000 -c 10` record requests per second and the 50% and 95% times for the showcase page, for a 200 (no `If-None-Match`) on each image, and for a 304 (`-H "If-None-Match: <etag>"`). Count statements per request from the production log at `RAILS_LOG_LEVEL=debug` for one request of each kind. Put the table in the task report; the PR description carries it. Remove both containers, both images and the bench database afterwards.

- [ ] **Step 4: Commit** — `docs: the whole-page cache and the one-statement version in the reference and changelog (#121)`
