# A fingerprint of everything a public page can show (spec §6.4; technical
# cleanup spec §4.8). Site-wide rather than per record: a page renders the
# nav, its listings and the footer, so a title change on *any* live page, a
# new post or a settings edit must invalidate every cached page. It is the
# public ETag (`PagesController#show`) and part of the rich-text render cache
# key (`RichText::Document#to_html`): a rendered body bakes in its internal
# links' hrefs and its images' URLs and `srcset`, none of which change the
# document's own digest.
#
# One stored counter (`PublicSite::Version`, one row), moved by
# `bump_version!` when -- and only when -- published output can have
# changed. An autosave of a draft moves nothing, so the public cache
# survives editing. The clock moves it too: a scheduled page, post or change
# comes into force at a moment no row is written at, so that moment is kept
# on the counter's row (`next_change_at`). Its writers lower it when they
# schedule (`Publishable`, `Publishing::Version`, `Trash::Restore`), the first
# reader at or after it moves the counter once and stores the moment after
# it (`PublicSite::Version.current`), and `PublicSite::SyncWentLiveJob`
# notes it again from the rows every few minutes, which catches a schedule
# written around the services. A request reads one row.
#
# WHO BUMPS. The rule is conservative: a change that could be seen bumps,
# and so does one where telling is not cheap. A bump too many costs cache; a
# bump too few serves stale pages and answers 304 for them until something
# else bumps.
# - `Page`, `Post` (`Publishable#bump_public_version_when_live`): every
#   commit of a record whose own `published_at` is in the past before or
#   after the change -- an edit, publish, unpublish, trash, restore, purge,
#   and a `touch` (which is how a block write and a tag-only change reach
#   their page or post). Whatever its ancestors' state and whether or not it
#   is in the trash: more bumps than strictly needed, never fewer.
# - `ContentBlock`: every commit of a block whose owner is live.
# - `public_paths`: `PublicSite::Paths.write_all`, when it wrote a row of a
#   live record (the table has no callbacks; see there for why a draft's rows
#   don't count), `rebuild!`, and `Locales::Disable`.
# - `Media::Asset`: every commit, used or not (whether a live page shows an
#   image is a lookup across heroes, blocks and bodies); and every
#   `ActiveStorage::VariantRecord` commit (`config/initializers/
#   public_site_version.rb`), since a processed variant changes an `<img>`'s
#   `srcset` with no asset row changing.
# - `SiteSetting`: every commit (title, tagline, languages, the default
#   language, social links, the logo -- an attachment touches its record).
# - `Tag`: a rename or a delete; `PostTag`: a join row of a live post.
# - The services that write those tables around the callbacks
#   (`update_all`, `update_columns`, `touch_all`, `insert_all`,
#   `delete_all`) call `bump_version!` themselves.
#   `test/lib/version_bump_test.rb` fails on such a write in a file that
#   neither bumps nor says `# version: none (reason)` on the line.
# `test/models/public_site/version_test.rb` lists every write path with
# whether it moves the counter; a new one belongs in it.
#
# NOT COVERED, by design: a write made around the models and the services
# (the console's `update_columns`, raw SQL). `bin/rails
# public_site:bump_version` is for those. A restored backup is the other
# case: it REWINDS the counter, so the values that follow were already used,
# and a render or an ETag made under one of them before the restore would be
# served for the restored content. `bin/rails public_site:after_restore`
# (`after_restore!`) jumps the counter to the wall clock in microseconds, or
# one past its value if that is greater: every bump adds 1, so the counter is
# then above every value it held before, as long as it never moved faster
# than one bump a microsecond, which no site does. The public render cache
# lives in `Rails.cache`, so the task empties that too; a CDN's stored pages
# are not ours to empty, and the task says so.
module PublicSite
  module_function

  # The counter's digits alone, in one statement while nothing scheduled is
  # due (`PublicSite::Version.current`). The clock's own changes, which write
  # no row when their time comes (a scheduled page or post going live, a
  # change published with a time of its own coming into force), are kept as
  # one moment on the counter's row, `next_change_at`: the schedule's writers
  # lower it (`Publishable`, `Publishing::Version`), the first reader at or
  # after it moves the counter once and stores the moment after it, and
  # `SyncWentLiveJob` notes it again from the rows every few minutes, which
  # catches a schedule written around the services. So a request a second
  # after the time gets the new version, and every other request reads one
  # row.
  def content_version
    PublicSite::Version.current.to_s
  end

  # `content_version`, computed at most once per request (or job, or MCP
  # call): a single page render reaches for it once for its ETag plus once
  # per rich-text body it renders (`RichText::RenderContext`, in preview and
  # CS Studio too). Memoised on `Current`, which Rails resets around every
  # request and job, and which `bump_version!` clears -- so a render that
  # follows a committed write in the same request reads the new version.
  # Outside the executor (a bare `bin/rails runner` script) `Current` is
  # never reset, so a long-running script keeps its value until it bumps --
  # acceptable for scripts, which don't serve pages.
  def current_content_version
    Current.content_version ||= content_version
  end

  # Moves the counter: one atomic statement, `INSERT ... ON CONFLICT (id) DO
  # UPDATE SET counter = counter + 1` (`PublicSite::Version.bump!`), so the
  # first bump of a database without the row counts like every later one.
  #
  # After the commit of whatever transaction is open *when it is called*
  # (`ActiveRecord.after_all_transactions_commit`, the same deferral
  # `PublicSite::Paths.announce` uses); with none open it bumps at once. A
  # model's `after_commit` has none open; a service calling this next to an
  # `update_all`, or a sync running inside another record's `after_save`,
  # is deferred. So:
  # - a rolled-back write bumps nothing;
  # - the counter row is never locked for the length of a save, and two
  #   saves can't deadlock on it;
  # - a reader can't see the new counter before the rows it stands for --
  #   PROVIDED the caller bumps from inside the transaction that writes
  #   them, or after it has committed. A bump called with no transaction
  #   open and *followed* by the write moves the counter first: a page
  #   rendered in between is cached under the new version with the old
  #   rows, and nothing bumps again. So every explicit call sits inside its
  #   write's transaction (`PublicSite::Paths.write_all` opens its own for
  #   that reason). The other order is harmless: a page rendered between a
  #   commit and its bump is cached under the old version, which the bump
  #   then retires.
  #
  # A bump can still be lost one way: an `after_commit` callback that raises
  # stops the callbacks queued behind it, a deferred bump among them, after
  # the data has committed. `bin/rails public_site:bump_version` is the
  # remedy.
  #
  # One bump per call, not one per transaction: a branch purge bumps once
  # per live page. Each is a single-row update; de-duplicating them would
  # need state that survives a rollback correctly, and a lost bump is the
  # one failure this must not have.
  def bump_version!
    ActiveRecord.after_all_transactions_commit do
      PublicSite::Version.bump!
      Current.content_version = nil
    end
    nil
  end

  # The restore's end: the counter past every value it held (see "NOT
  # COVERED" above), the render cache emptied, and the request-scoped copy of
  # the version dropped. Returns the counter. Not deferred to a commit: it
  # runs from a task, outside any transaction.
  def after_restore!(now: Time.current)
    counter = PublicSite::Version.jump_past!((now.to_r * 1_000_000).to_i)
    Rails.cache.clear
    Current.content_version = nil
    counter
  end
end
