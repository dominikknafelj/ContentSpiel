require "test_helper"
require_relative "../../support/service_calls"
require "rake"

# The public content version (technical cleanup spec §4.8): a stored counter
# that moves when published output can have changed, by a write's bump or, for
# something scheduled, by the first reader at or after the moment kept on the
# version row (`next_change_at`).
#
# One case per write path, each through its service where it has one, each
# saying whether the counter moved. This is the list `app/models/
# public_site.rb` points at: a new write path that can change a public page
# belongs here with "moves", and one that can't with "stays", so that either
# is a decision somebody made.
#
# The failure that matters is a published change that does NOT move the
# counter: the public then gets the old page, and a 304 for it, until
# something else moves it. A bump too many only costs cache -- which is why
# some cases here pin a bump that changes nothing a visitor sees (a library
# image no page uses, a tag no live post carries).
class PublicSite::VersionTest < ActiveSupport::TestCase
  include ServiceCalls::Builders

  # The homepage, which the helpers create (live) the first time they need a
  # parent: made here so no case counts its creation as its own.
  setup { root_page }

  def counter = PublicSite::Version.current

  def ok(result)
    assert result.ok?, result.errors.to_sentence
    result
  end

  def assert_moves(what = nil)
    before = counter
    yield
    assert_operator counter, :>, before, "#{what || 'this change'} must move the public content version"
  end

  def assert_stays(what = nil)
    before = counter
    yield
    assert_equal before, counter, "#{what || 'this change'} must not move the public content version"
  end

  def block_on(page, **attributes)
    ok(ContentBlocks::Save.call(ContentBlock.new(owner: page), attributes: { block_type: "rich_text" }.merge(attributes))).record
  end

  def live_and_trashed(record)
    travel(1.second)
    ok(Trash::Move.call(record))
    record.reload
  end

  # --- The version in one statement ------------------------------------------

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
      assert_equal [ PublicSite::Version.next_change_after(Time.current) ],
        [ PublicSite::Version.find(PublicSite::Version::ROW_ID).next_change_at ]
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

  # A record trashed while scheduled, whose moment a due reader dropped from
  # `next_change_at` meanwhile, is noted again when it comes back.
  test "a restored scheduled post moves the version at its instant" do
    soon = create_post(title: "Soon", published: false)
    far = create_post(title: "Far", published: false)
    ok(Posts::Save.call(soon, attributes: { published_at: 1.hour.from_now }))
    ok(Posts::Save.call(far, attributes: { published_at: 2.hours.from_now }))
    ok(Trash::Move.call(far.reload))
    travel_to(61.minutes.from_now) do
      PublicSite::Version.current
      ok(Trash::Restore.call(far.reload))
    end
    travel_to(119.minutes.from_now) { @before = PublicSite::Version.current }
    travel_to(121.minutes.from_now) { assert_equal @before + 1, PublicSite::Version.current }
  end

  test "a restored scheduled page branch moves the version at its instant" do
    soon = create_post(title: "Soon", published: false)
    ok(Posts::Save.call(soon, attributes: { published_at: 1.hour.from_now }))
    branch = create_page(title: "Branch", published: false)
    child = create_page(title: "Child", parent: branch, published: false)
    ok(Pages::Save.call(child, attributes: { published_at: 2.hours.from_now }))
    ok(Trash::Move.call(branch.reload))
    travel_to(61.minutes.from_now) do
      PublicSite::Version.current
      ok(Trash::Restore.call(branch.reload))
    end
    travel_to(119.minutes.from_now) { @before = PublicSite::Version.current }
    travel_to(121.minutes.from_now) { assert_equal @before + 1, PublicSite::Version.current }
  end

  # --- Drafts: nothing moves ---------------------------------------------------

  test "creating and editing a draft post stays" do
    post = nil
    assert_stays("creating a draft post") { post = create_post(title: "Draft", published: false) }
    assert_stays("a draft post's title") { ok(Posts::Save.call(post, translations: { "en" => { title: "Draft, edited" } })) }
    assert_stays("a draft post's body") { ok(Posts::Save.call(post, translations: { "en" => { body: rich_doc("Text") } })) }
    assert_stays("a draft post's slug") { ok(Posts::Save.call(post, translations: { "en" => { slug: "another-address" } })) }
  end

  test "creating and editing a draft page stays" do
    page = nil
    assert_stays("creating a draft page") { page = create_page(title: "Draft", published: false) }
    assert_stays("a draft page's title") { ok(Pages::Save.call(page, translations: { "en" => { title: "Draft, edited" } })) }
    assert_stays("a draft page's slug") { ok(Pages::Save.call(page, translations: { "en" => { slug: "another-address" } })) }
  end

  test "a draft post that a live listing gives an address still stays" do
    listing = create_page(title: "Blog")
    block_on(listing, block_type: "post_list", settings: { "content_type" => "blog" })
    publish_changes(listing)

    post = nil
    assert_stays("a draft post getting its address") { post = create_post(title: "Listed draft", published: false) }
    assert PublicPath.current.exists?(record: post), "the draft should have an address for the case to mean anything"
    assert_stays("a draft post's address changing") { ok(Posts::Save.call(post, translations: { "en" => { slug: "moved" } })) }
  end

  test "the blocks of a draft page stay: add, edit, reorder, delete" do
    page = create_page(title: "Draft", published: false)
    first = second = nil

    assert_stays("adding a block to a draft") { first = block_on(page) }
    assert_stays("adding a second block to a draft") { second = block_on(page) }
    assert_stays("editing a draft's block") { ok(ContentBlocks::Save.call(first, translations: { "en" => { body: rich_doc("Edited") } })) }
    assert_stays("reordering a draft's blocks") { ok(ContentBlocks::Reorder.call(page, [ second.id, first.id ])) }
    assert_stays("deleting a draft's block") { ok(ContentBlocks::Destroy.call(second)) }
  end

  test "scheduling a draft, changing the schedule and taking it off stay" do
    post = create_post(title: "Later", published: false)
    page = create_page(title: "Later page", published: false)

    assert_stays("scheduling a draft post") { ok(Posts::Save.call(post, attributes: { published_at: 1.day.from_now })) }
    assert_stays("rescheduling a post") { ok(Posts::Save.call(post, attributes: { published_at: 2.days.from_now })) }
    assert_stays("editing a scheduled post") { ok(Posts::Save.call(post, translations: { "en" => { title: "Later still" } })) }
    assert_stays("unscheduling a post") { ok(Posts::Save.call(post, attributes: { published: false })) }
    assert_stays("scheduling a draft page") { ok(Pages::Save.call(page, attributes: { published_at: 1.day.from_now })) }
  end

  test "a draft's trip to the trash and back stays, and so does its purge" do
    post = create_post(title: "Draft", published: false)
    page = create_page(title: "Draft page", published: false)
    create_page(title: "Draft child", parent: page, published: false)

    assert_stays("trashing a draft post") { ok(Trash::Move.call(post)) }
    assert_stays("restoring a draft post") { ok(Trash::Restore.call(post.reload)) }
    assert_stays("trashing a draft branch") { ok(Trash::Move.call(page)) }
    assert_stays("restoring a draft branch") { ok(Trash::Restore.call(page.reload)) }
    ok(Trash::Move.call(post.reload))
    assert_stays("purging a draft post") { ok(Trash::Purge.call(post.reload)) }
  end

  test "a draft post's tags stay" do
    post = create_post(title: "Draft", published: false, tags: [ "one" ])

    assert_stays("a draft gaining a tag") { ok(Posts::Save.call(post, attributes: { tag_names: %w[one two] })) }
    assert_stays("a draft losing a tag") { ok(Posts::Save.call(post, attributes: { tag_names: %w[two] })) }
  end

  # --- Live pages and posts ----------------------------------------------------

  # Drafts of live content: the public reads a published record's COPY, so an
  # edit of its rows changes nothing a visitor sees and leaves the version
  # alone; publishing the changes takes the next copy, which moves it.
  test "creating a live post moves; editing it stays, and publishing the changes moves" do
    post = nil
    assert_moves("creating a live post") { post = create_post(title: "Live") }
    assert_stays("a live post's title") { ok(Posts::Save.call(post, translations: { "en" => { title: "Live, edited" } })) }
    assert_stays("a live post's body") { ok(Posts::Save.call(post, translations: { "en" => { body: rich_doc("Text") } })) }
    assert_moves("publishing the changes") { publish_changes(post) }
  end

  test "creating a live page moves; editing it stays, and publishing the changes moves" do
    page = nil
    assert_moves("creating a live page") { page = create_page(title: "Live") }
    assert_stays("a live page's title") { ok(Pages::Save.call(page, translations: { "en" => { title: "Live, edited" } })) }
    asset = create_media_asset
    assert_stays("a live page's hero") { ok(Pages::Save.call(page, attributes: { hero_media_asset_id: asset.id })) }
    assert_moves("publishing the changes") { publish_changes(page) }
  end

  test "a slug, a move and an unpublish of a live page with a copy still move: they are immediate" do
    page = create_page(title: "Immediate")
    other = create_page(title: "Other")

    assert_moves("a slug") { ok(Pages::Save.call(page, translations: { "en" => { slug: "moved-address" } })) }
    assert_moves("a move") { ok(Pages::Move.call(page, parent: other, position: 0)) }
    assert_moves("an unpublish") { ok(Pages::Save.call(page, attributes: { published: false })) }
  end

  test "a live record with no copy moves on every write, as before: its rows are what the site shows" do
    page = create_page(title: "Bare", published: false)
    page.update_columns(published_at: 1.day.ago) # version: none (a test makes a live page with no copy)

    assert_moves("a title") { ok(Pages::Save.call(page.reload, translations: { "en" => { title: "Bare, edited" } })) }
    assert_moves("a block") { ok(ContentBlocks::Save.call(ContentBlock.new(owner: page), attributes: { block_type: "rich_text" })) }
  end

  test "a scheduled change coming into force by the clock changes the version with no write" do
    page = create_page(title: "Before")
    ok(Pages::Save.call(page, translations: { "en" => { title: "After" } }))
    publish_changes(page, at: 2.days.from_now)
    before = PublicSite.content_version

    travel_to 3.days.from_now do
      assert_not_equal before, PublicSite.content_version
    end
  end

  test "a scheduled change does not move the version when it is taken, and does at its instant, not one second after" do
    page = create_page(title: "Before")
    ok(Pages::Save.call(page, translations: { "en" => { title: "After" } }))
    at = 1.hour.from_now.change(usec: 0)

    assert_stays("taking a copy with a time of its own") { publish_changes(page, at: at) }
    before = PublicSite.content_version
    travel_to(at - 1.second) { assert_equal before, PublicSite.content_version }
    travel_to(at + 1.second) { assert_not_equal before, PublicSite.content_version }
  end

  # `take!` decides between the bump and the note against its transaction's
  # own `now`: a `live_at` that passes before the commit is noted all the
  # same, and is due at the next read.
  test "a scheduled change whose time passes before its copy commits moves the version at the next read" do
    page = create_page(title: "Before")
    ok(Pages::Save.call(page, translations: { "en" => { title: "After" } }))
    at = 1.minute.from_now.change(usec: 0)
    before = PublicSite::Version.current

    ActiveRecord::Base.transaction do
      Publishing::Version.take!(page.reload, live_at: at)
      travel_to(at + 1.second)
    end

    assert_equal before + 1, PublicSite::Version.current
  ensure
    travel_back
  end

  test "publishing and unpublishing move, for a post and for a page" do
    post = create_post(title: "Post", published: false)
    page = create_page(title: "Page", published: false)

    assert_moves("publishing a post") { ok(Posts::Save.call(post, attributes: { published: true })) }
    assert_moves("unpublishing a post") { ok(Posts::Save.call(post, attributes: { published: false })) }
    assert_moves("publishing a page") { ok(Pages::Save.call(page, attributes: { published: true })) }
    assert_moves("unpublishing a page") { ok(Pages::Save.call(page, attributes: { published: false })) }
    assert_moves("publishing with a time in the past") { ok(Posts::Save.call(post, attributes: { published_at: 3.days.ago })) }
  end

  # The "before" side of "live before or after": the save that takes a
  # record off the site leaves it a draft, and must still count.
  test "a save that unpublishes and edits at once moves" do
    post = create_post(title: "Post")

    assert_moves { ok(Posts::Save.call(post, attributes: { published: false }, translations: { "en" => { title: "Withdrawn" } })) }
  end

  test "trashing, restoring and purging a live post each move" do
    post = create_post(title: "Live")

    assert_moves("trashing a live post") { ok(Trash::Move.call(post)) }
    assert_moves("restoring a live post") { ok(Trash::Restore.call(post.reload)) }
    ok(Trash::Move.call(post.reload))
    assert_moves("purging a live post") { ok(Trash::Purge.call(post.reload)) }
  end

  test "trashing, restoring and purging a live page each move" do
    page = create_page(title: "Live")

    assert_moves("trashing a live page") { ok(Trash::Move.call(page)) }
    assert_moves("restoring a live page") { ok(Trash::Restore.call(page.reload)) }
    ok(Trash::Move.call(page.reload))
    assert_moves("purging a live page") { ok(Trash::Purge.call(page.reload)) }
  end

  # A form has no published copy: every write that
  # changes what a placed form draws moves the version, a save that changes
  # nothing does not.
  test "saving, trashing, restoring and purging a form each move" do
    form = forms(:contact)
    mail = [ { kind: "mail", settings: { recipients: "office@example.com" }, secrets: {} } ]

    assert_moves("saving a form") { ok(Forms::Save.call(form, attributes: { name: "Contact us" }, fields: form.fields.map(&:to_h), destinations: mail)) }
    assert_stays("saving a form unchanged") { ok(Forms::Save.call(form.reload, attributes: { name: "Contact us" }, fields: form.fields.map(&:to_h), destinations: mail)) }
    assert_moves("trashing a form") { ok(Trash::Move.call(form.reload)) }
    assert_moves("restoring a form") { ok(Trash::Restore.call(form.reload)) }
    ok(Trash::Move.call(form.reload))
    assert_moves("purging a form") { ok(Trash::Purge.call(form.reload)) }
  end

  # The members of a branch are flagged with `update_all`, around their own
  # callbacks, and the root here is a draft whose own save bumps nothing.
  test "a draft branch with a live page inside moves on its way to the trash and back" do
    root = create_page(title: "Draft root", published: false)
    create_page(title: "Live inside", parent: root)

    assert_moves("trashing a branch with a live member") { ok(Trash::Move.call(root)) }
    assert_moves("restoring a branch with a live member") { ok(Trash::Restore.call(root.reload)) }
  end

  test "moving a live page and reordering live siblings move" do
    target = create_page(title: "Target")
    first = create_page(title: "First")
    create_page(title: "Second")

    assert_moves("reordering live siblings") { ok(Pages::Move.call(first, parent: root_page, position: 2)) }
    assert_moves("moving a live page under another") { ok(Pages::Move.call(first, parent: target, position: 0)) }
  end

  # `Page::TreeRanking` (and closure_tree before it) renumber the siblings
  # around their callbacks. Placing a draft changes no live page's place
  # relative to another, so nothing a visitor sees: it stays -- and the live
  # pages' order is asserted, since that is what the claim rests on.
  test "a draft placed among live siblings stays, and leaves their order alone" do
    one = create_page(title: "Live one")
    two = create_page(title: "Live two")
    three = create_page(title: "Live three")
    live_order = -> { Page.kept.published.where(parent_id: root_page.id).order(:position).pluck(:id) }
    draft = nil

    assert_stays("a draft appended after live siblings") { draft = create_page(title: "Draft", published: false) }
    assert_stays("a draft placed ahead of live siblings") { ok(Pages::Move.call(draft, parent: root_page, position: 0)) }
    assert_stays("a draft placed between live siblings") { ok(Pages::Move.call(draft, parent: root_page, position: 2)) }
    assert_equal [ one.id, two.id, three.id ], live_order.call

    ok(Trash::Move.call(draft))
    ok(Pages::Move.call(three, parent: root_page, position: 0))
    assert_stays("a draft restored among live siblings") { ok(Trash::Restore.call(draft.reload)) }
    assert_equal [ three.id, one.id, two.id ], live_order.call
  end

  test "the blocks of a live page stay: add, edit, reorder, delete; publishing them moves once" do
    page = create_page(title: "Live")
    first = second = nil

    assert_stays("adding a block to a live page") { first = block_on(page) }
    assert_stays("adding a second block") { second = block_on(page) }
    assert_stays("editing a live page's block") { ok(ContentBlocks::Save.call(first, translations: { "en" => { body: rich_doc("Edited") } })) }
    assert_stays("reordering a live page's blocks") { ok(ContentBlocks::Reorder.call(page, [ second.id, first.id ])) }
    assert_stays("an order resubmitted unchanged") { ok(ContentBlocks::Reorder.call(page, [ second.id, first.id ])) }
    assert_stays("deleting a live page's block") { ok(ContentBlocks::Destroy.call(second)) }

    before = counter
    publish_changes(page)
    assert_equal before + 1, counter, "publishing the blocks moves the version once"
  end

  # A move is written with `update_columns` and a duplicate through saves
  # and a reorder: each touches the page. The touch moves the version only of
  # a live page that has no copy in force; with one, the site shows the copy
  # and the next publish moves it.
  test "a live page's block moved between containers or duplicated stays, as a draft's does" do
    [ create_page(title: "Live"), create_page(title: "Draft", published: false) ].each do |page|
      expectation = :assert_stays
      block = block_on(page)
      section = ok(ContentBlocks::Save.call(ContentBlock.new(owner: page), attributes: { block_type: "section" })).record

      send(expectation, "moving a block into a column") do
        ok(ContentBlocks::Reorder.call(page, [ block.id ], section: section.id, column: 1, moved_from: { block.id => { section_id: nil, column: nil } }))
      end
      send(expectation, "duplicating a block in a column") { ok(ContentBlocks::Duplicate.call(block.reload)) }
      send(expectation, "duplicating a section") { ok(ContentBlocks::Duplicate.call(section.reload)) }
    end
  end

  # Without the services' owner touch: the block's own `after_commit`.
  test "a block of a live page saved or destroyed without its service stays on a live page that has a copy and on a draft, and moves on a live page that has none" do
    live = block_on(create_page(title: "Live"))
    draft = block_on(create_page(title: "Draft", published: false))
    bare_page = create_page(title: "Bare")
    bare = block_on(bare_page)
    Publishing::Version.of(bare_page).delete_all # version: none (a test takes the copy away: this page is served from its rows)

    assert_stays("a copied live page's block, saved directly") { live.update!(position: 5) }
    assert_stays("a draft's block, saved directly") { draft.update!(position: 5) }
    assert_moves("a live page with no copy, its block saved directly") { bare.update!(position: 5) }
    assert_stays("a copied live page's block, destroyed directly") { live.destroy! }
    assert_stays("a draft's block, destroyed directly") { draft.destroy! }
    assert_moves("a live page with no copy, its block destroyed directly") { bare.destroy! }
  end

  # `Posts::Bulk` writes nothing itself: each post goes through `Posts::Save`
  # or `Trash::Move`, whose model callbacks bump.
  test "a bulk publish and a bulk trash move, and neither does for drafts that stay drafts" do
    drafts = Array.new(2) { |index| create_post(title: "Draft #{index}", published: false) }
    untouched = create_post(title: "Stays a draft", published: false)

    as_owner do
      assert_stays("a bulk trash of a draft") { Posts::Bulk.call(action: "trash", ids: [ untouched.id ]) }
      assert_moves("a bulk publish") { Posts::Bulk.call(action: "publish", ids: drafts.map(&:id)) }
      assert drafts.all? { |post| post.reload.live? }
      assert_moves("a bulk trash of live posts") { Posts::Bulk.call(action: "trash", ids: drafts.map(&:id)) }
      assert drafts.all? { |post| post.reload.trashed? }
    end
  end

  test "a live post's tags stay until its changes are published" do
    post = create_post(title: "Live", tags: [ "one" ])

    assert_stays("a live post gaining a tag") { ok(Posts::Save.call(post, attributes: { tag_names: %w[one two] })) }
    assert_stays("a live post losing a tag") { ok(Posts::Save.call(post, attributes: { tag_names: %w[two] })) }
    assert_stays("a tag put on a live post around the service") { post.tags << Tag.create!(name: "three") }
    assert_moves("publishing the changes") { publish_changes(post) }
  end

  test "a tag put on a live post that has no copy moves, around the service too" do
    post = create_post(title: "Bare", tags: [ "one" ])
    Publishing::Version.of(post).delete_all # version: none (a test takes the copy away: this post is served from its rows)

    assert_moves("a tag put on a live post with no copy") { post.tags << Tag.create!(name: "four") }
  end

  # A change published with a time on a record that had no copy leaves it
  # shown from its rows until that time: its autosaves are still public.
  test "a live record whose only copy is pending still moves on every write" do
    page = create_page(title: "Waiting")
    Publishing::Version.of(page).delete_all # version: none (a test takes the copy away)
    publish_changes(page, at: 2.days.from_now)
    assert_not Publishing.in_force?(page)
    assert Publishing.pending(page)

    assert_moves("a title") { ok(Pages::Save.call(page.reload, translations: { "en" => { title: "Waiting, edited" } })) }
    assert_moves("a block") { block_on(page) }
  end

  # --- Addresses ---------------------------------------------------------------

  # A draft listing page that changes its address takes the live posts it
  # lists with it; the page's own save bumps nothing.
  test "a live post whose address changes through a draft page's save moves" do
    listing = create_page(title: "Blog", published: false)
    block_on(listing, block_type: "post_list", settings: { "content_type" => "blog" })
    post = create_post(title: "Hello")
    assert_equal "/blog/hello", post.full_path("en")

    assert_moves { ok(Pages::Save.call(listing, translations: { "en" => { slug: "journal" } })) }
    assert_equal "/journal/hello", post.full_path("en")
  end

  # The statements that change `public_paths`, and the one that moves the
  # counter, by their place in `statements`.
  def path_writes(statements) = statements.each_index.select { |i| statements[i].match?(/\A(INSERT INTO|UPDATE|DELETE FROM) "public_paths"/) }
  def counter_writes(statements) = statements.each_index.select { |i| statements[i].match?(/\AINSERT INTO "public_site_versions"/) }

  # The order that matters when the caller has no transaction open: the rows
  # first, the counter after their commit. The other way round, a request in
  # between renders the old addresses under the new version and nothing
  # bumps again.
  #
  # "No transaction open" is what production sees here, although the test
  # itself runs inside the suite's wrapping transaction: that one is not
  # joinable, `ActiveRecord.after_all_transactions_commit` does not count
  # it (asserted below), and so a bump called outside `write_all`'s own
  # transaction runs at once in this test exactly as it would in production.
  test "a sync called with no transaction open writes the rows before it moves the counter" do
    listing = create_page(title: "Blog")
    block_on(listing, block_type: "post_list", settings: { "content_type" => "blog" })
    publish_changes(listing)
    post = create_post(title: "Hello")
    post.update_columns(slug: { "en" => "renamed" }) # around the callbacks, so the sync below is the only writer of its address
    assert_empty ActiveRecord.all_open_transactions, "the case needs no joinable transaction open"

    before = counter
    statements = capture_sql { PublicSite::Paths.refresh(posts: [ post.reload ]) }

    assert_equal "/blog/renamed", post.full_path("en")
    assert_equal before + 1, counter
    assert_not_empty path_writes(statements)
    assert_equal 1, counter_writes(statements).size, statements.join("\n")
    assert_operator counter_writes(statements).first, :>, path_writes(statements).last, statements.join("\n")
  end

  # The same order for the callers that sync after their own commit.
  test "a tag service's sync after its commit moves a live post, rows before the counter" do
    post = tagged_post_with_listing("old")
    other = create_page(title: "Everything")
    block_on(other, block_type: "post_list", settings: { "content_type" => "blog" })
    # Judged by their rows, where a tag's rename moves an address at once
    # (with their copies it moves none until they are published again).
    follow_rows!
    assert_equal "/listing-old/tagged-old", post.full_path("en")

    before = counter
    statements = capture_sql { ok(Tags::Rename.call(tag_named("old"), name: "new")) }

    assert_equal "/everything/tagged-old", post.full_path("en"), "the tag-filtered listing lost the post to the unfiltered one"
    assert_operator counter, :>, before
    assert_operator counter_writes(statements).last, :>, path_writes(statements).last, statements.join("\n")
  end

  test "a join row's sync after its commit moves a live post" do
    post = create_post(title: "Hello")
    listing = create_page(title: "Tagged")
    block_on(listing, block_type: "post_list", settings: { "content_type" => "blog", "tag" => "news" })
    tag = Tag.create!(name: "news")
    # A live post with no copy is judged by its rows' tags; one that has a
    # copy by the copy's, and a join row then moves nothing.
    follow_rows!
    assert_nil post.full_path("en")

    statements = capture_sql { post.tags << tag }

    assert_equal "/tagged/hello", post.full_path("en")
    assert_operator counter_writes(statements).last, :>, path_writes(statements).last, statements.join("\n")
  end

  # A scheduled listing page whose time has come: the sweep moves the live
  # posts it lists, and that is a write.
  test "the went-live sweep moving a live post moves" do
    listing = create_page(title: "Journal", published: false)
    block_on(listing, block_type: "post_list", settings: { "content_type" => "blog" })
    fallback = create_page(title: "Archive")
    post = create_post(title: "Hello")
    ok(Pages::Save.call(listing, attributes: { published_at: 1.hour.from_now }))
    # The live listing wins while the other is only scheduled.
    block_on(fallback, block_type: "post_list", settings: { "content_type" => "blog" })
    publish_changes(fallback)
    assert_equal "/archive/hello", post.full_path("en")

    travel_to 2.hours.from_now do
      before = counter
      statements = capture_sql { PublicSite::Paths.refresh }

      assert_equal "/journal/hello", post.full_path("en")
      assert_operator counter, :>, before
      assert_operator counter_writes(statements).last, :>, path_writes(statements).last, statements.join("\n")
    end
  end

  test "a sync that finds nothing to write stays, and a rebuild moves" do
    page = create_page(title: "Live")

    assert_stays("a sync with nothing to change") { PublicSite::Paths.sync_subtree(page) }
    assert_moves("a rebuild") { PublicSite::Paths.rebuild! }
  end

  # --- Library images ----------------------------------------------------------

  # An image moves the version only when a live page can show it
  # (`Media::Asset#shown_publicly?`; `test/models/media/asset_version_test.rb`).
  test "uploading, editing, trashing and purging a library image no page shows stay" do
    asset = nil
    assert_stays("an upload") { asset = ok(Media::Upload.call(file: png_upload)).record }
    assert_stays("an image's alt") { ok(Media::Save.call(asset, translations: { "en" => { alt: "A picture" } })) }
    assert_stays("an image's title") { ok(Media::Save.call(asset, attributes: { title: "Renamed" })) }
    assert_stays("trashing an image") { ok(Trash::Move.call(asset)) }
    assert_stays("restoring an image") { ok(Trash::Restore.call(asset.reload)) }
    ok(Trash::Move.call(asset.reload))
    assert_stays("purging an image") { ok(Trash::Purge.call(asset.reload)) }
  end

  test "editing an image a live page shows moves" do
    asset = create_media_asset
    page = create_page(title: "Live")
    page.update!(hero_media_asset: asset)
    publish_changes(page)

    assert_moves("an image's alt") { ok(Media::Save.call(asset, translations: { "en" => { alt: "A picture" } })) }
    assert_moves("an image's title") { ok(Media::Save.call(asset, attributes: { title: "Renamed" })) }
  end

  test "an image's file replaced moves when a live page shows it" do
    asset = create_media_asset
    page = create_page(title: "Live")
    page.update!(hero_media_asset: asset)
    publish_changes(page)

    assert_moves do
      asset.file.attach(io: File.open(file_fixture("wide.png")), filename: "wide.png", content_type: "image/png")
      assert asset.save
    end
  end

  # `Trash::Restore` brings a page's trashed images back with `update_all`,
  # around `Media::Asset`'s own callback; the page here is a draft.
  test "an image restored together with a draft page moves" do
    page, _child, asset = draft_branch_with_image
    ok(Trash::Move.call(page))
    ok(Trash::Move.call(asset.reload))

    assert_moves { ok(Trash::Restore.call(page.reload)) }
    assert_not asset.reload.trashed?
  end

  test "a variant record of any other blob moves, one of a library image does not (the job bumps once)" do
    logo = ActiveStorage::Blob.create_and_upload!(io: File.open(file_fixture("tiny.png")), filename: "logo.png", content_type: "image/png")
    record = nil

    assert_moves("a processed variant of a blob the library does not hold") { record = ActiveStorage::VariantRecord.create!(blob: logo, variation_digest: "w480-digest") }
    assert_moves("that variant removed") { record.destroy! }

    asset = create_media_asset
    assert_stays("a processed variant of a library image") { record = ActiveStorage::VariantRecord.create!(blob: asset.file.blob, variation_digest: "w480-digest") }
    assert_stays("a library image's variant removed") { record.destroy! }
  end

  # --- Settings and languages --------------------------------------------------

  test "saving the settings moves" do
    assert_moves("the site title") { ok(Settings::Save.call(Current.site, translations: { "en" => { title: "Renamed" } })) }
    assert_moves("the time zone") { ok(Settings::Save.call(Current.site, attributes: { time_zone: "Berlin" })) }
  end

  # The logo is an attachment: no column of the settings row changes, and
  # the attachment touches the row.
  test "a logo attached to the settings, and taken off, moves" do
    site = Current.site

    assert_moves("a logo attached") { site.logo.attach(io: File.open(file_fixture("tiny.png")), filename: "logo.png", content_type: "image/png") }
    assert_moves("a logo removed") { SiteSetting.instance.logo.purge }
  end

  test "enabling, disabling and changing the default language each move" do
    two_locales
    create_page(title: "Something translated")

    assert_moves("enabling a language") { ok(Locales::Enable.call("es")) }
    assert_moves("making a language the default") { ok(Locales::MakeDefault.call("de")) }
    assert_moves("disabling a language") { ok(Locales::Disable.call("es")) }
    assert_moves("reordering the languages") { ok(Locales::Configure.call([ { code: "en" }, { code: "de", fallbacks: [ "en" ] } ])) }
  end

  # --- Tags --------------------------------------------------------------------

  test "renaming, merging and deleting a tag a live post carries each move" do
    tagged_post_with_listing("old")
    create_post(title: "Other", tags: [ "into" ])

    assert_moves("a rename") { ok(Tags::Rename.call(tag_named("old"), name: "new")) }
    assert_moves("a merge") { ok(Tags::Merge.call(tag_named("new"), into: tag_named("into"))) }
    assert_moves("a delete") { ok(Tags::Destroy.call(tag_named("into"))) }
  end

  # --- What no public page shows -----------------------------------------------

  test "groups, users, tokens and sessions stay" do
    group = nil
    assert_stays("a group") { group = ok(Groups::Save.call(AccessControl::Group.new, attributes: { name: "Writers", grants: [ { permission: "posts.read", scope: {} } ], member_ids: [] })).record }
    assert_stays("a group's members") { ok(Groups::Save.call(group, attributes: { name: "Writers", grants: [ { permission: "posts.read", scope: {} } ], member_ids: [ users(:author).id ] })) }
    user = nil
    assert_stays("a new user") { user = ok(Users::Save.call(attributes: { email_address: "new@example.com", password: ServiceCalls::PASSWORD, password_confirmation: ServiceCalls::PASSWORD, group_ids: [ group.id ] })).record }
    assert_stays("a user's name") { ok(Users::Save.call(user, attributes: { name: "Somebody" })) }
    assert_stays("a token") { ok(ApiTokens::Issue.call(users(:one), group: access_control_groups(:admin), name: "Laptop")) }
    assert_stays("a session") { Session.start(user: users(:one), method: "password", user_agent: "test", ip_address: "127.0.0.1") }
    assert_stays("a user deleted") { ok(Users::Destroy.call(user)) }
    assert_stays("a group deleted") { ok(Groups::Destroy.call(group)) }
  end

  test "an audit event stays" do
    post = create_post(title: "Draft", published: false)

    assert_stays { Audit.record("post.updated", subject: post) }
  end

  test "a translation confirmed stays, on a draft and on a live page alike" do
    two_locales
    draft = create_page(title: "Hello", published: false, translations: { "de" => { title: "Hallo" } })
    live = create_page(title: "World", translations: { "de" => { title: "Welt" } })
    [ draft, live ].each { |page| ok(Pages::Save.call(page, translations: { "en" => { title: "#{page.title} again" } })) }

    assert_stays("a draft's translation confirmed") { ok(Translations::Confirm.call(draft, field: "title", locale: "de")) }
    assert_stays("a live page's translation confirmed") { ok(Translations::Confirm.call(live, field: "title", locale: "de")) }
  end

  test "a refused write and a rolled-back one stay" do
    post = create_post(title: "Live")

    assert_stays("a refused save") do
      assert as(users(:reader)) { Posts::Save.call(post, translations: { "en" => { title: "No" } }) }.denied?
    end
    assert_stays("a rolled-back save") do
      Post.transaction do
        ok(Posts::Save.call(post, translations: { "en" => { title: "Never" } }))
        ok(Tags::Rename.call(Tag.create!(name: "gone"), name: "never"))
        raise ActiveRecord::Rollback
      end
    end
  end

  # --- The version itself ------------------------------------------------------

  test "the version read costs exactly one query" do
    create_post(title: "Live")
    PublicSite::Version.current # the first read of a model loads its schema

    statements = capture_sql { PublicSite.content_version }

    assert_equal 1, statements.size, statements.join("\n")
    assert_match(/public_site_versions/, statements[0])
  end

  test "the per-request memo is one read, and a bump clears it" do
    first = PublicSite.current_content_version
    assert_empty capture_sql { assert_equal first, PublicSite.current_content_version }

    PublicSite.bump_version!

    assert_not_equal first, PublicSite.current_content_version
  end

  test "a bump inside a transaction waits for the commit" do
    before = counter

    ActiveRecord::Base.transaction(requires_new: true) do
      PublicSite.bump_version!
      assert_equal before, counter, "the counter must not move, or be locked, inside the transaction"
    end

    assert_equal before + 1, counter
  end

  test "a database with no version row reads 0, and two bumps from there give 2 in one row" do
    PublicSite::Version.delete_all
    assert_equal 0, counter

    statements = capture_sql do
      PublicSite.bump_version!
      PublicSite.bump_version!
    end

    assert_equal 2, counter
    assert_equal [ PublicSite::Version::ROW_ID ], PublicSite::Version.pluck(:id)
    assert_equal 2, statements.size, "one statement a bump, row or no row:\n#{statements.join("\n")}"
    assert statements.all? { |sql| sql.match?(/\AINSERT INTO "public_site_versions" .* ON CONFLICT \("id"\) DO UPDATE SET counter = public_site_versions.counter \+ 1/) }, statements.join("\n")
  end

  # No write happens when a scheduled record's time comes: the first read at
  # or after the noted instant moves the counter, once.
  test "a scheduled post going live by the clock changes the version with no write" do
    create_post(title: "Already live")
    ok(Posts::Save.call(create_post(title: "Later", published: false), attributes: { published_at: 1.hour.from_now }))
    before_version, before_counter = PublicSite.content_version, counter

    travel_to 59.minutes.from_now do
      assert_equal before_version, PublicSite.content_version, "nothing has gone live yet"
    end
    travel_to 61.minutes.from_now do
      assert_not_equal before_version, PublicSite.content_version
      assert_equal before_counter + 1, counter, "the first read past the instant moved the counter once"
    end
  end

  test "a scheduled page going live by the clock changes the version with no write" do
    ok(Pages::Save.call(create_page(title: "Later", published: false), attributes: { published_at: 1.hour.from_now }))
    before = PublicSite.content_version

    travel_to(61.minutes.from_now) { assert_not_equal before, PublicSite.content_version }
  end

  # A scheduled record in the trash does not go live, and is not counted.
  test "a trashed scheduled post's time passing changes nothing" do
    post = create_post(title: "Later", published: false)
    ok(Posts::Save.call(post, attributes: { published_at: 1.hour.from_now }))
    ok(Trash::Move.call(post.reload))
    before = PublicSite.content_version

    # The noted instant stays (one extra bump there is harmless), but nothing
    # is waiting after it: the trashed post is not counted.
    travel_to(61.minutes.from_now) do
      assert_operator PublicSite.content_version.to_i, :<=, before.to_i + 1
      assert_nil PublicSite::Version.next_change_after(Time.current)
      settled = PublicSite.content_version
      assert_equal settled, PublicSite.content_version
    end
  end

  test "the rake task bumps and prints the new counter" do
    Rails.application.load_tasks unless Rake::Task.task_defined?("public_site:bump_version")
    before = counter

    out, = capture_io { Rake::Task["public_site:bump_version"].execute }

    assert_equal before + 1, counter
    assert_includes out, (before + 1).to_s
  end

  test "jump_past! moves a small counter to the floor and a larger one by one" do
    PublicSite::Version.upsert({ id: PublicSite::Version::ROW_ID, counter: 5 }, unique_by: :id)

    assert_equal 1_000, PublicSite::Version.jump_past!(1_000)
    assert_equal 1_000, counter
    assert_equal 1_001, PublicSite::Version.jump_past!(10)
    assert_equal 1_001, counter
  end

  test "jump_past! creates the row when there is none" do
    PublicSite::Version.delete_all

    assert_equal 42, PublicSite::Version.jump_past!(42)
    assert_equal 42, counter
  end

  test "jump_past! deletes a stray row of another id" do
    PublicSite::Version.insert({ id: 99, counter: 3 })

    PublicSite::Version.jump_past!(10)

    assert_equal [ PublicSite::Version::ROW_ID ], PublicSite::Version.pluck(:id)
  end
end

# The increment is `counter = counter + 1` in the database, so two writers
# at once both count. Outside the test transaction, where the two threads
# hold a connection each (inside it they would share one, and the test would
# pass for a read-then-write in Ruby too).
class PublicSite::VersionConcurrencyTest < ActiveSupport::TestCase
  self.use_transactional_tests = false

  setup { @rows = PublicSite::Version.pluck(:id, :counter) }

  teardown do
    PublicSite::Version.delete_all
    @rows.each { |id, counter| PublicSite::Version.create!(id: id, counter: counter) }
  end

  # From no row at all: the first bumps race for the insert, and the loser's
  # becomes the update.
  test "bumps from several threads at once all count, the first ones included" do
    PublicSite::Version.delete_all
    before = 0

    threads = Array.new(4) do
      Thread.new do
        ActiveRecord::Base.connection_pool.with_connection { 25.times { PublicSite.bump_version! } }
      end
    end
    threads.each(&:join)

    # Uncached: the test runs inside the executor, whose query cache holds
    # this thread's earlier read and is not cleared by another connection's
    # writes.
    assert_equal before + 100, PublicSite::Version.uncached { PublicSite::Version.current }
  end
end
