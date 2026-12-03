# The next moment something scheduled comes into force (a page's or post's
# `published_at`, a copy's `live_at`), kept on the content version's row so a
# request reads the version in one statement (`PublicSite::Version.current`).
# Filled once from the rows; nil means nothing is waiting. The fill inserts
# the version row (id 1, `PublicSite::Version::ROW_ID`, counter 0) when a
# database has none yet, so a schedule that exists at the migration is noted
# at once and not only by the first bump or the next sweep.
class AddNextChangeAtToPublicSiteVersions < ActiveRecord::Migration[8.1]
  def up
    add_column :public_site_versions, :next_change_at, :datetime

    now = Time.current
    # sql: one-off insert-or-update from the three tables; the model's own lookup cannot be used in a migration
    execute ActiveRecord::Base.sanitize_sql_array([ <<~SQL.squish, now, now, now, now, now ])
      INSERT INTO public_site_versions (id, counter, next_change_at, created_at, updated_at)
      VALUES (1, 0, (
        SELECT MIN(at) FROM (
          SELECT MIN(published_at) AS at FROM pages WHERE trashed_at IS NULL AND published_at > ?
          UNION ALL
          SELECT MIN(published_at) FROM posts WHERE trashed_at IS NULL AND published_at > ?
          UNION ALL
          SELECT MIN(live_at) FROM published_versions WHERE live_at > ?
        ) AS candidates
      ), ?, ?)
      ON CONFLICT (id) DO UPDATE SET next_change_at = excluded.next_change_at, updated_at = excluded.updated_at
    SQL
  end

  def down
    remove_column :public_site_versions, :next_change_at
  end
end
