require "test_helper"
require_relative "../support/service_calls"
require Rails.root.join("db/migrate/20261005150000_create_public_site_versions").to_s
require Rails.root.join("db/migrate/20261203120000_add_next_change_at_to_public_site_versions").to_s

# The migration leaves exactly one version row, counting from 0, so a
# migrated database never depends on the first bump to create it. The table
# exists on the test database (without the row: it is built from
# `db/schema.rb`), so the test rolls the migration back inside its own
# transaction (Postgres DDL is transactional) and runs `up` again.
class CreatePublicSiteVersionsMigrationTest < ActiveSupport::TestCase
  include ServiceCalls::Builders

  setup do
    ActiveRecord::Migration.suppress_messages do
      AddNextChangeAtToPublicSiteVersions.new.migrate(:down)
      CreatePublicSiteVersions.new.migrate(:down)
    end
    PublicSite::Version.reset_column_information
  end

  # The column information the test reset describes the table as it stood
  # inside the rolled-back transaction: read it again from the real one.
  def after_teardown
    super
    PublicSite::Version.reset_column_information
  end

  def migrate_up
    previous = ActiveRecord::Migration.verbose
    ActiveRecord::Migration.verbose = false
    CreatePublicSiteVersions.new.migrate(:up)
    AddNextChangeAtToPublicSiteVersions.new.migrate(:up)
    PublicSite::Version.reset_column_information
  ensure
    ActiveRecord::Migration.verbose = previous
  end

  test "down drops the table" do
    assert_not ActiveRecord::Base.connection.table_exists?(:public_site_versions)
  end

  test "up creates the table with its one row, at 0, and the first bump counts from there" do
    migrate_up

    assert_equal [ [ PublicSite::Version::ROW_ID, 0 ] ], PublicSite::Version.pluck(:id, :counter)
    assert_equal 0, PublicSite::Version.current

    PublicSite.bump_version!

    assert_equal [ 1 ], PublicSite::Version.pluck(:counter)
  end

  # A schedule that exists when `next_change_at` is added is noted by the
  # migration's fill: on the row when there is one, and on a row it inserts,
  # at 0, when a database has none (one built without the first migration's
  # insert, or whose row went).
  test "the fill notes an existing schedule, inserting the row when there is none" do
    ActiveRecord::Migration.suppress_messages { CreatePublicSiteVersions.new.migrate(:up) }
    PublicSite::Version.reset_column_information
    PublicSite::Version.delete_all
    schedule_a_post

    ActiveRecord::Migration.suppress_messages { AddNextChangeAtToPublicSiteVersions.new.migrate(:up) }
    PublicSite::Version.reset_column_information

    assert_equal [ [ PublicSite::Version::ROW_ID, 0 ] ], PublicSite::Version.pluck(:id, :counter)
    assert_due_moment
  end

  test "the fill notes an existing schedule on the row there is, and keeps its counter" do
    ActiveRecord::Migration.suppress_messages { CreatePublicSiteVersions.new.migrate(:up) }
    PublicSite::Version.reset_column_information
    PublicSite::Version.where(id: PublicSite::Version::ROW_ID).update_all(counter: 5)
    schedule_a_post

    ActiveRecord::Migration.suppress_messages { AddNextChangeAtToPublicSiteVersions.new.migrate(:up) }
    PublicSite::Version.reset_column_information

    assert_equal [ [ PublicSite::Version::ROW_ID, 5 ] ], PublicSite::Version.pluck(:id, :counter)
    assert_due_moment
  end

  # A draft, given a time around the callbacks: the migration's fill is what
  # is under test, not `Publishable#note_schedule`.
  def schedule_a_post
    @at = 1.minute.from_now.change(usec: 0)
    create_post(title: "Scheduled before the migration", published: false).update_columns(published_at: @at)
  end

  def assert_due_moment
    noted = PublicSite::Version.pick(:next_change_at)
    assert noted, "a schedule existed, so a moment is noted"
    assert_operator noted, :<=, @at
    assert_equal PublicSite::Version.next_change_after(Time.current), noted
  end
end
