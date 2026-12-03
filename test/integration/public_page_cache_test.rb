require "test_helper"

# The whole-page cache (`PublicSite::PageCache`): a page drawn once per change
# and served from the cache store afterwards, under the same parts as its ETag.
# On a real store, since the suite's null store would hide all of it, and with
# `perform_caching` on, as production has it.
class PublicPageCacheTest < ActionDispatch::IntegrationTest
  setup do
    site_settings(:default).update!(setup_completed_at: Time.current)
    @original_cache = Rails.cache
    Rails.cache = ActiveSupport::Cache::MemoryStore.new
    @original_perform_caching = ActionController::Base.perform_caching
    ActionController::Base.perform_caching = true
    @page = create_page(title: "Cached page")
    add_block(:rich_text, body: rich_doc("Some words"))
    add_block(:code, settings: { "language" => "ruby", "code" => "def top; end" })
    add_block(:form, settings: { "form_id" => forms(:contact).id.to_s })
    publish_changes(@page)
  end

  teardown do
    Rails.cache = @original_cache
    ActionController::Base.perform_caching = @original_perform_caching
  end

  def add_block(type, body: nil, settings: nil, owner: @page)
    translations = body ? { "en" => { body: body } } : {}
    attributes = { block_type: type.to_s }
    attributes[:settings] = settings if settings
    result = ContentBlocks::Save.call(ContentBlock.new(owner: owner), attributes: attributes, translations: translations)
    assert result.ok?, result.errors.to_sentence
    result.record
  end

  def path(record = @page, locale = "en") = PublicSite::Urls.new.path_for(record.reload, locale)

  # Every key the store holds that the page cache wrote.
  def page_keys = Rails.cache.instance_variable_get(:@data).keys.select { |key| key.to_s.start_with?("page/") }

  test "the second visit is answered from the store and draws no block" do
    get path
    assert_response :ok
    first = response.body
    assert_equal 1, page_keys.size
    statements = capture_sql { get path }
    assert_response :ok
    assert_equal first, response.body
    assert_no_match(/content_blocks/, statements.join("\n"))
  end

  test "a publish is a miss at once" do
    get path
    assert Pages::Save.call(@page, translations: { "en" => { title: "Changed" } }).ok?
    publish_changes(@page)
    get path
    assert_includes response.body, "Changed"
  end

  test "a settings save is a miss" do
    get path
    assert_includes response.body, site_settings(:default).title
    assert Settings::Save.call(site_settings(:default), translations: { "en" => { title: "A brand new title" } }).ok?
    get path
    assert_includes response.body, "A brand new title"
  end

  test "the two languages of a page are two entries" do
    with_locales(%w[en de], default: "en")
    assert Pages::Save.call(@page, translations: { "de" => { title: "Zwischengespeichert", slug: "zwischen" } }).ok?
    publish_changes(@page)
    en = path(@page, "en")
    de = path(@page, "de")
    2.times do
      get en
      assert_includes response.body, "Cached page"
      get de
      assert_includes response.body, "Zwischengespeichert"
      assert_not_includes response.body, "Cached page</h1>"
    end
    assert_equal 2, page_keys.size
  end

  test "a search, a 404 and a redirect are never stored" do
    get path, params: { q: "words" }
    get "/no-such-page"
    assert_response :not_found
    with_locales(%w[en de], default: "en")
    get "/en#{path}"
    assert_response :redirect
    assert_empty page_keys
  end

  test "a page whose code ran out of time is not stored" do
    with_singleton_override(CodeHighlight, :late?, -> { true }) { get path }
    assert_response :ok
    assert_empty page_keys
  end

  test "with perform_caching off the store is neither read nor written" do
    ActionController::Base.perform_caching = false
    2.times do
      get path
      assert_response :ok
    end
    assert_empty page_keys
  end

  # The nonce would be served to every visitor after the first.
  test "a page drawn for a request with a CSP nonce generator is not stored" do
    env = Rails.application.env_config
    key = "action_dispatch.content_security_policy_nonce_generator"
    original = env[key]
    env[key] = ->(_request) { SecureRandom.base64(16) }
    get path
    assert_response :ok
    assert_empty page_keys
  ensure
    env[key] = original
  end

  test "a deploy is a miss" do
    get path
    assert_equal 1, page_keys.size
    with_singleton_override(RichText, :code_revision, -> { "another-deploy" }) { get path }
    assert_response :ok
    assert_equal 2, page_keys.size
  end

  test "a theme change is a miss" do
    get path
    assert_equal 1, page_keys.size
    with_singleton_override(Theme.current, :fingerprint, -> { "another-theme" }) { get path }
    assert_response :ok
    assert_equal 2, page_keys.size
  end

  test "a HEAD and a request with an unrelated query get the GET's status and headers" do
    get path
    get_headers = response.headers.slice("ETag", "Cache-Control", "Content-Type")
    get path # a hit: the same headers as the miss
    assert_equal get_headers, response.headers.slice("ETag", "Cache-Control", "Content-Type")
    get path, params: { utm_source: "x" }
    assert_response :ok
    assert_equal get_headers, response.headers.slice("ETag", "Cache-Control", "Content-Type")
    head path
    assert_response :ok
    assert_equal get_headers["ETag"], response.headers["ETag"]
    assert_equal get_headers["Cache-Control"], response.headers["Cache-Control"]
    assert_empty response.body
  end

  test "a scheduled post appears in a cached listing at its instant" do
    switch_on_content_types("blog")
    listing = create_page(title: "Blog listing")
    add_block(:post_list, settings: { "content_type" => "blog" }, owner: listing)
    publish_changes(listing)
    post = create_post(title: "Scheduled arrival", published: false)
    assert Posts::Save.call(post, attributes: { published_at: 1.hour.from_now }).ok?

    get path(listing)
    assert_not_includes response.body, "Scheduled arrival"
    travel_to 1.hour.from_now + 1.second do
      get path(listing)
      assert_includes response.body, "Scheduled arrival"
    end
  end

  test "a 304 still answers before the store is read" do
    get path
    etag = response.headers["ETag"]
    reads = []
    subscriber = ->(name, *, payload) { reads << payload[:key] if payload[:key].to_s.start_with?("page/") }
    ActiveSupport::Notifications.subscribed(subscriber, /\Acache_(read|read_multi)\.active_support\z/) do
      get path, headers: { "If-None-Match" => etag }
    end
    assert_response :not_modified
    assert_empty reads
  end
end
