# The public site. Every request that isn't one of the named routes above the
# catch-all in config/routes.rb lands here with a locale and a path, and is
# answered by the matching `Page`, by a single `Post` rendered inside the page
# that lists it (the permalink fallback), a redirect to a record's current
# URL, or the theme 404 -- exactly the three outcomes `PublicSite::Resolver`
# can produce (spec §6.3). Preview (signed-in editors) is `PreviewController`
# (Task 7), which shares none of this: PublicController is deliberately
# cookie-less, so it can never carry a signed-in session.
class PagesController < PublicController
  include PublicPageRendering

  # A request through the locale-prefixed route (config/routes.rb) whose
  # prefix names the site's *current* default locale has a second URL --
  # the unprefixed one -- that means exactly the same thing. Redirecting
  # keeps one canonical address per page rather than two competing ones.
  # SiteSetting#default_locale is a runtime setting, so this can't be
  # decided in the route itself the way the locale *constraint* is; it's
  # checked here, before rendering, so a link or sitemap entry built from an
  # old default takes effect on the very next request, not after a deploy.
  before_action :redirect_default_locale_prefix

  # After the redirect, so a search sent to its canonical address counts
  # once, there.
  include SiteSearch::QueryLimit

  # `q` as the bytes it came in (`PublicPageRendering#search_requested?`
  # says why).
  param_encoding :show, :q, Encoding::BINARY

  # The content version is read before anything it stands for: ahead of the
  # resolver, the record and the settings row. A write that commits while
  # this request runs is then seen as new content under the old version -- a
  # render cached under a key the bump is about to retire, harmless -- and
  # never as old content under the new version, which would stay cached
  # until some later published change.
  #
  # Prepended, so it runs before every other callback here. The settings row
  # can still have been loaded earlier: the locale-prefixed route's
  # constraint (`LocaleRouteConstraint`) asks which languages are enabled
  # before any controller code runs -- for every URL with a first segment,
  # since the router tries that route first and only the constraint says
  # that "about" in `/about` is no language. That copy is dropped, so the
  # row this response is rendered from is read after the version too: one
  # more query on every URL but `/`, the one address the prefixed route
  # can't match and so the one where nothing has loaded the row yet.
  prepend_before_action :read_content_version_first

  after_action :keep_late_code_out_of_shared_caches

  def show
    result = PublicSite::Resolver.new(scope: :published, urls: public_urls).call(locale: effective_locale, path: requested_path)

    case result.status
    when :found
      # A POST is read and rebuilt first: whether it is shown at all depends on
      # its listing page's blocks (`assign_record` returns false for none).
      # A PAGE is not: its ETag names its copy by id (one light statement,
      # `etag_key_of`) and the copy is read and rebuilt, blocks included, only
      # for a response that is rendered, so a 304 costs that statement and
      # not the page's weight.
      light = result.record.is_a?(Page) # public: rows (the resolver's record is only asked its class here)
      return render(:not_found, status: :not_found) unless light || assign_record(result.record) # public: rows (assign_record reads the copy through as_published)

      # A search is rendered every time, with no ETag and no `stale?`
      # (`answer_search_privately` set its headers): a 304 would be
      # decided before the page's blocks are, and the answer is the
      # visitor's own.
      if search_requested?
        assign_record(result.record) if light # public: rows (assign_record reads the copy through as_published)
        preload_page_images(@page)
        return render(:show, status: search_status)
      end

      # `stale?` answers a matching `If-None-Match` with a bare 304 itself --
      # `render :show` below only ever runs for a genuinely stale request.
      # `cache_for_visitors` plus `stale?(public: true)` together are what
      # turn the response's `Cache-Control` into
      # `public, max-age=0, must-revalidate`: a CDN or browser may cache it,
      # but must always revalidate against the ETag rather than serving a
      # stale copy for up to `max-age` seconds. With
      # PUBLIC_SHARED_CACHE_SECONDS above 0 a shared cache may keep it that
      # long (`PublicSite::SharedCache`); a browser still revalidates. Set
      # before `stale?`, so a 304 carries the same header.
      #
      # The ETag is everything the response is built from that Rails' own
      # template digest (of `pages/show` alone) doesn't cover:
      # - the resolved record and the site's content version (`PublicSite`,
      #   one statement while nothing scheduled is due, already read by
      #   `read_content_version_first`);
      # - the settings row, which every page prints (title, tagline, footer)
      #   and whose `stylesheet_mode` decides whether the stylesheet is drawn
      #   in or linked (Settings → Page speed): its `updated_at` is in the
      #   key, so the ETag is right even in the instant between a settings
      #   commit and its bump, and a changed mode is a 200 with the new head;
      # - `RichText.code_revision`, the deployed revision: the version moves
      #   only with published content, so without it a deploy that changed a
      #   component, the layout or the stylesheet's digest would keep being
      #   answered 304 until somebody published something;
      # - the theme's fingerprint (`Theme.current.fingerprint`, theming spec
      #   §6): a site's image rebuilt on the same CMS image with a changed
      #   theme moves none of the revision's three sources in a way that is
      #   promised, and a template the theme replaced is as much "what the
      #   response is built from" as one of the CMS's;
      # - the built stylesheet's digest (`Theme::Stylesheet`), whose CSS a
      #   small stylesheet's page holds: a development rebuild moves no other
      #   key, and a 304 would confirm the old styles (or, linked, the old
      #   digested address);
      # - the year, which the footer prints: a 304 on 1 January would
      #   otherwise confirm last year's copyright line;
      # - in development, the stale-stylesheet notice, which changes the body
      #   (`stale_stylesheet_etag_key`: nothing at all otherwise, so a
      #   production ETag is what it was);
      # - with no site address configured, the request's origin
      #   (`origin_etag_key`): the head's addresses then follow the host the
      #   request named, and nothing else here does;
      # - whether the site has encryption keys (`Forms::Encryption.available?`):
      #   without them a Form block is drawn disabled
      #   under a line that it cannot take answers, and keys added or lost
      #   are a restart that moves no content version.
      #
      # What the ETag says of the record is its copy's id (`etag_key_of`): the
      # copy never changes once taken, so the id names its content, and a
      # change that comes into force by the clock is a different id AND a
      # different content version (`PublicSite::Version.current`). The images
      # and their variants are loaded only past `stale?`, for a response that
      # is actually rendered.
      #
      # The same parts, with the language, path and format, key the page's
      # stored HTML (`PublicSite::PageCache`): past `stale?` a page whose
      # parts have not moved is one read of the store and draws no block.
      # Only while `perform_caching` is on (production, and development after
      # `bin/rails dev:cache`): the key holds no template digest, so in
      # development an edited template would be served from the store.
      cache_for_visitors
      keys = light ? [ etag_key_of(result.record) ] : [ @page, @post ].map { |record| etag_key_of(record) } # public: rows (the ETag names the copy's id, not content)
      etag_parts = public_etag_parts(keys)
      if stale?(etag: etag_parts, public: true)
        page_key = PublicSite::PageCache.key(etag_parts, path: "#{effective_locale}#{requested_path}", format: request.format.to_s) if perform_caching
        stored = page_key && PublicSite::PageCache.read(page_key)
        if stored
          page_cache_attribute("hit")
          render html: stored.html_safe, layout: false # stored: the whole page, layout included, drawn by an earlier miss
        else
          page_cache_attribute("miss") if page_key
          assign_record(result.record) if light # public: rows (assign_record reads the copy through as_published)
          preload_page_images(@page)
          render :show
          # A page whose Code block ran out of time is drawn plain, and a page
          # drawn with a per-request CSP nonce holds that nonce: neither is
          # stored (`PublicSite::PageCache`, "What is never stored").
          PublicSite::PageCache.write(page_key, response.body) if page_key && !CodeHighlight.late? && !request.content_security_policy_nonce_generator
        end
      end
    when :redirect
      redirect_to result.location, status: result.http_status
    else
      render :not_found, status: :not_found
    end
  end

  private

  # What the ETag is made of, and the stored page's key with it: the part
  # list above, in one place so the two never differ.
  def public_etag_parts(keys)
    [ *keys, PublicSite.current_content_version, Current.site, RichText.code_revision, Theme.current.fingerprint, Theme::Stylesheet.current&.digest, Time.current.year, Forms::Encryption.available?, *origin_etag_key, *stale_stylesheet_etag_key ]
  end

  def page_cache_attribute(outcome)
    OpenTelemetry::Trace.current_span.set_attribute("content_spiel.page_cache", outcome)
  end

  # Only the `:found` answer of `show` calls this: a search, a 404 and a
  # redirect never do, and keep the header Rails or
  # `answer_search_privately` gives them.
  def cache_for_visitors
    if PublicSite::SharedCache.on?
      # Both as extras, which Rails writes in this order after `public`
      # (its own `stale_while_revalidate:` would come before `s-maxage`).
      expires_in 0, public: true, "s-maxage": PublicSite::SharedCache.seconds,
        "stale-while-revalidate": PublicSite::SharedCache::STALE_WHILE_REVALIDATE
    else
      expires_in 0, public: true, must_revalidate: true
    end
  end

  # A page drawn with a Code block left plain because the request's budget
  # was spent loses its ETag (`PublicPageRendering#forget_late_code`), since
  # the next request draws it coloured; a shared cache must not keep it
  # either, so it says what it says with the variable unset.
  def keep_late_code_out_of_shared_caches
    return unless CodeHighlight.late? && response.cache_control[:extras]&.any? { |extra| extra.start_with?("s-maxage=") }

    response.cache_control.replace(max_age: 0, public: true, must_revalidate: true)
  end

  def as_published(record) = Publishing.published(record)

  # By the page's copy and the post's (`Publishing::Listing`).
  def lists_post?(block, post) = Publishing::Listing.lists?(block, post)

  # What of a record the ETag depends on: its copy's id, or, for a record
  # served from its rows (a draft or one with no copy), the row. The rows'
  # `updated_at` moves with every autosave, which the public does not see.
  # A record already rebuilt from its copy names it; a row is asked once,
  # without the copy's content (the id and the time only).
  def etag_key_of(record)
    version = record.published_version
    if version.nil? && record.published_at.present?
      version = Publishing::Version.current_for([ record ], columns: %w[id record_type record_id live_at])[[ record.class.polymorphic_name, record.id ]]
    end
    version ? [ record.class.name, record.id, version.id ] : record
  end

  def read_content_version_first
    PublicSite.current_content_version
    Current.site = nil
  end

  # The location is a path, which `redirect_to` answers on the request's own
  # host: its leading slashes and backslashes taken off, each decoded
  # segment percent-encoded again, and the query rebuilt from the query
  # parameters. `/en/%2Fevil.com` decodes to the path "/evil.com", and
  # "//evil.com" (or "/\evil.com", which a browser reads alike) is another
  # host; a decoded space, tab, quote, brace, line break or letter outside
  # ASCII (`/en/caf%C3%A9`) is a location Rails cannot parse. Rails refuses
  # both with an error whose message holds the location and so the query.
  # Encoded, the path names the same page: the router decodes it again.
  def redirect_default_locale_prefix
    return unless public_urls.redundant_prefix?(params[:locale])

    segments = params[:path].to_s.sub(%r{\A[/\\]+}, "").sub(%r{/+\z}, "").split("/", -1)
    path = "/#{segments.map { |segment| ERB::Util.url_encode(segment) }.join("/")}"
    query = request.query_parameters.to_query
    redirect_to "#{path}#{"?#{query}" if query.present?}", status: :found
  end
end
