# The next moment something scheduled comes into force (a page's or post's
# `published_at`, a copy's `live_at`), kept on the content version's row so a
# request reads the version in one statement (`PublicSite::Version.current`).
# Filled once from the rows; nil means nothing is waiting.
class AddNextChangeAtToPublicSiteVersions < ActiveRecord::Migration[8.1]
  def up
    add_column :public_site_versions, :next_change_at, :datetime

    # sql: one-off fill from the three tables; the model's own lookup cannot be used in a migration
    execute <<~SQL.squish
      UPDATE public_site_versions SET next_change_at = (
        SELECT MIN(at) FROM (
          SELECT MIN(published_at) AS at FROM pages WHERE trashed_at IS NULL AND published_at > now()
          UNION ALL
          SELECT MIN(published_at) FROM posts WHERE trashed_at IS NULL AND published_at > now()
          UNION ALL
          SELECT MIN(live_at) FROM published_versions WHERE live_at > now()
        ) AS candidates
      )
    SQL
  end

  def down
    remove_column :public_site_versions, :next_change_at
  end
end
