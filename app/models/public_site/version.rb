# The stored half of the public site's content version (technical cleanup
# spec §4.8): one row, one counter, and the next moment something scheduled
# comes into force. `PublicSite.bump_version!` is the only caller of `bump!`,
# and `PublicSite.content_version` the only reader a request needs; see `app/models/public_site.rb` for what moves it and why.
#
# The row is the one with `ROW_ID`. A database built from `db/schema.rb`
# rather than by the migration (every test database, `db:schema:load`) has
# no row: that reads as 0, and the first bump creates it.
module PublicSite
  class Version < ApplicationRecord
    self.table_name = "public_site_versions"

    ROW_ID = 1

    # The counter, in one statement while nothing scheduled is due
    # (`next_change_at` nil or after `now`). A scheduled page, post or change
    # comes into force with no write, so the clock moves the counter here: the
    # first reader at or after `next_change_at` runs, in one transaction,
    # (a) `UPDATE ... SET counter = counter + 1 WHERE next_change_at <= now
    # RETURNING counter`, which takes the row's lock; (b) only if it matched,
    # `next_change_after(now)`, read under that lock; (c) the row's
    # `next_change_at` set to it. A reader whose UPDATE matched nothing (another
    # reader moved `next_change_at` past `now` first) reads the counter again,
    # so two readers of one instant move it once. The order is what keeps a
    # schedule from being lost: a note (`note_change_at!`) runs after its
    # record's commit, so it is either already visible to (b) or waits for the
    # lock and applies its `LEAST` afterwards. Called inside a caller's write
    # transaction (a render in a service), the lock is held until that commit:
    # other due readers and notes wait for it, once per instant, and the
    # counter's move is rolled back with the transaction rather than
    # answered without being stored.
    def self.current(now: Time.current)
      counter, due = where(id: ROW_ID).pick(:counter, :next_change_at)
      return counter || 0 if due.nil? || due > now

      transaction do
        # sql: `UPDATE ... RETURNING` conditional on the row's own column; Arel's update_all returns no value
        moved = connection.select_values(sanitize_sql_array([
          "UPDATE public_site_versions SET counter = counter + 1, updated_at = ? " \
          "WHERE id = ? AND next_change_at <= ? RETURNING counter",
          now, ROW_ID, now
        ])).first
        if moved
          where(id: ROW_ID).update_all(next_change_at: next_change_after(now)) # version: none (the version row's own bookkeeping; the counter moved above)
          moved
        else
          where(id: ROW_ID).pick(:counter) || 0
        end
      end
    end

    # The earliest moment after `now` at which something scheduled comes into
    # force: a kept page's or post's `published_at`, or a copy's `live_at`.
    # nil when nothing is waiting.
    def self.next_change_after(now)
      [
        Page.kept.where(Page.arel_table[:published_at].gt(now)).minimum(:published_at),
        Post.kept.where(Post.arel_table[:published_at].gt(now)).minimum(:published_at),
        Publishing::Version.pending(now).minimum(:live_at)
      ].compact.min
    end

    # Lowers `next_change_at` to `time` when `time` is earlier or nothing was
    # noted, and never moves the counter: a schedule changes nothing a visitor
    # sees until its instant. One upsert; the conflict branch keeps the lesser
    # (`LEAST` ignores a NULL). A schedule taken back or moved later leaves
    # the early moment where it was: that costs one extra bump at it, never a
    # missed one.
    def self.note_change_at!(time)
      upsert({ id: ROW_ID, counter: 0, next_change_at: time }, unique_by: :id,
        # sql: `upsert`'s ON CONFLICT ... DO UPDATE SET takes SQL text; Arel has no node for the `excluded` row or LEAST
        on_duplicate: Arel.sql("next_change_at = LEAST(public_site_versions.next_change_at, excluded.next_change_at), updated_at = excluded.updated_at"))
      nil
    end

    # One statement, with no "is there a row" branch in Ruby: `INSERT ...
    # ON CONFLICT (id) DO UPDATE SET counter = counter + 1`. The database
    # counts, so two writers committing at once both count -- each waits for
    # the other's row lock for the length of this statement -- and that
    # holds for the very first bumps too: of two inserts racing for the
    # missing row, the loser's becomes the update.
    def self.bump!
      upsert({ id: ROW_ID, counter: 1 }, unique_by: :id,
        # sql: `upsert`'s ON CONFLICT ... DO UPDATE SET takes SQL text; Arel has no node for the `excluded` row
        on_duplicate: Arel.sql("counter = public_site_versions.counter + 1, updated_at = excluded.updated_at"))
    end

    # A restored backup rewinds the counter, so the values that follow were
    # already used and a render or an ETag made under one of them would be
    # served for the restored content. Every bump adds 1 and a jump sets the
    # counter to `floor`, the wall clock in microseconds, so after a jump
    # the counter is above every value it held before, as long as it never
    # moved faster than one bump a microsecond. `GREATEST(counter + 1,
    # floor)` keeps a jump from ever moving the counter back. One statement,
    # like `bump!`: a new row's counter is `floor`, an existing row's the
    # greater of the two, read from `excluded`, so nothing is interpolated.
    # A row of another id is no counter anyone reads: it goes, so the table
    # holds the one row. Returns the new counter.
    def self.jump_past!(floor)
      transaction do
        where.not(id: ROW_ID).delete_all # version: none (the counter's own table; this write is the jump)
        upsert({ id: ROW_ID, counter: floor }, unique_by: :id, returning: :counter,
          # sql: `upsert`'s ON CONFLICT ... DO UPDATE SET takes SQL text; Arel has no node for the `excluded` row or GREATEST
          on_duplicate: Arel.sql("counter = GREATEST(public_site_versions.counter + 1, excluded.counter), updated_at = excluded.updated_at")).rows.first.first
      end
    end
  end
end
