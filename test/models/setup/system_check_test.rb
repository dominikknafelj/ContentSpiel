require "test_helper"

# Probes are injected rather than stubbed: Minitest 6 ships no `stub`, and the
# real probes touch the disk, libvips and Solid Queue.
class Setup::SystemCheckTest < ActiveSupport::TestCase
  test "reports every check, in order" do
    labels = run_check.map(&:label)

    assert_equal [ "Site address", "Single sign-on", "Theme", "File storage", "Image processing", "Images", "Background jobs", "Search", "Backups", "Mail", "Forms" ], labels
  end

  test "the search row while the index is built is a warning with the progress and no command" do
    row = result("Search", run_check(search: search_status(state: :building, done: 340, total: 1200, count: nil)))

    assert_equal :warning, row.status
    assert_equal "Building the search index: 340 of 1,200 records.", row.message
    assert_nil row.command
  end

  test "a build stopped for an hour offers search:reindex" do
    row = result("Search", run_check(search: search_status(state: :stopped, done: 340, total: 1200, count: nil)))

    assert_equal :warning, row.status
    assert_equal "The search index stopped building at 340 of 1,200 records. Run this to finish it:", row.message
    assert_equal "bin/rails search:reindex", row.command
  end

  test "the built-in ready says how many records it finds" do
    assert_equal "Search finds 1,200 pages and posts (built-in).", result("Search", run_check(search: search_status)).message
    one = result("Search", run_check(search: search_status(count: 1)))
    assert_equal "Search finds 1 page or post (built-in).", one.message
    assert one.ok?
  end

  test "an outside backend ready names it, and one that does not answer in time is a warning" do
    ready = result("Search", run_check(search: search_status(label: "Typesense", count: nil)))
    assert ready.ok?
    assert_equal "Typesense answers.", ready.message

    late = result("Search", run_check(search: search_status(label: "Typesense", state: :timeout, count: nil)))
    assert_equal :warning, late.status
    assert_equal "Typesense did not answer in 3 seconds. Visitors see “Search isn't available right now.”", late.message
  end

  test "an outside backend's own warning is its sentence, cut to one line, and without one says no more" do
    health = SiteSearch::Health.new(status: :failed, detail: "The collection is missing.\nSecond line.")
    row = result("Search", run_check(search: search_status(label: "Typesense", state: :unhealthy, count: nil, health: health)))

    assert_equal :warning, row.status
    assert_equal "Typesense reports a problem: The collection is missing.", row.message

    bare = SiteSearch::Health.new(status: :warn)
    plain = result("Search", run_check(search: search_status(label: "Typesense", state: :unhealthy, count: nil, health: bare)))
    assert_equal :warning, plain.status
    assert_equal "Typesense reports a problem but says no more. Check the engine itself.", plain.message
  end

  test "an outside backend that is OK and says something shows it, and the built-in shows its count" do
    health = SiteSearch::Health.new(status: :ok, detail: "3 nodes")
    row = result("Search", run_check(search: search_status(label: "Typesense", count: nil, health: health)))

    assert row.ok?
    assert_equal "Typesense answers: 3 nodes", row.message
  end

  test "an index never built, and one built for other languages, are warnings that offer search:reindex" do
    missing = result("Search", run_check(search: search_status(state: :not_built, count: nil)))
    assert_equal :warning, missing.status
    assert_equal "The search index isn't built yet, so search finds nothing. Run this to build it:", missing.message
    assert_equal "bin/rails search:reindex", missing.command

    old = result("Search", run_check(search: search_status(state: :out_of_date, count: nil)))
    assert_equal :warning, old.status
    assert_equal "The search index is out of date: the site's languages or ContentSpiel's search rules changed since it was built. Run this to rebuild it:", old.message
    assert_equal "bin/rails search:reindex", old.command
  end

  test "the limited note names only those of Japanese, Chinese, Thai and Korean switched on, and only with the built-in" do
    row = result("Search", run_check(search: search_status(limited: %w[ja ko])))

    assert_equal :ok, row.status
    assert_equal "Search in Japanese and Korean finds the text a page contains, with no stemming and no correction.", row.note

    assert_nil result("Search", run_check(search: search_status)).note

    Locales::Enable.call("ja")
    SiteSearch::Fake.new.installed do
      SiteSearch::IndexState.start!(SiteSearch::Fake::NAME, total: 0)
        .ready!(SiteSearch::IndexState.fingerprint(SiteSearch::Fake::NAME), languages: [], done: 0)
      status = SiteSearch::Status.read
      assert_empty status.limited
      assert_nil result("Search", run_check(search: status)).note
    end
  end

  test "an outside backend with no suggest has a note that suggestions offer tags only, and one with suggest none" do
    row = result("Search", run_check(search: search_status(label: "Typesense", count: nil, tags_only: true)))
    assert_equal :ok, row.status
    assert_equal "Suggestions while typing offer tags only: Typesense offers no title suggestions.", row.note

    [ SiteSearch::Fake.new(suggests: false), SiteSearch::Fake.new ].each do |fake|
      fake.installed do
        SiteSearch::IndexState.start!(SiteSearch::Fake::NAME, total: 0)
          .ready!(SiteSearch::IndexState.fingerprint(SiteSearch::Fake::NAME), languages: [], done: 0)
        status = SiteSearch::Status.read
        assert_equal !fake.respond_to?(:suggest), status.tags_only
        note = result("Search", run_check(search: status)).note
        status.tags_only ? assert_equal("Suggestions while typing offer tags only: Fake offers no title suggestions.", note) : assert_nil(note)
      end
    end
    assert_not SiteSearch::Status.read.tags_only, "the built-in suggests titles"
  end

  test "in production with the request's facts, HTTPS comes second" do
    labels = run_check(production: true, request_ssl: true).map(&:label)

    assert_equal [ "Site address", "Single sign-on", "HTTPS", "Theme", "File storage", "Image processing", "Images", "Background jobs", "Search", "Backups", "Mail", "Forms" ], labels
  end

  test "a configured site address is named by its origin" do
    check = result("Site address", run_check(address: SiteAddress.parse("https://www.example.org/")))

    assert check.ok?
    assert_equal "This site answers at https://www.example.org.", check.message
    assert_nil check.command
  end

  test "no site address is a warning that says what follows from it, with the variable to set" do
    check = result("Site address", run_check(address: SiteAddress.parse(nil), reset_link_from_request: false))

    assert_equal :warning, check.status
    assert_equal "No site address is set. Any host name is accepted, addresses in pages follow the request, " \
      "and password reset mails are not sent until it is set.", check.message
    assert_equal "PUBLIC_HOST=https://www.example.org", check.command
  end

  # Development and test: the reset mail IS sent there, with the request's
  # origin in its link (`PasswordsMailer.request_origin_used?`), so the
  # sentence that it is not would be false.
  test "where a reset mail takes its link from the request, the warning says that and not that none is sent" do
    check = result("Site address", run_check(address: SiteAddress.parse(nil), reset_link_from_request: true))

    assert_equal :warning, check.status
    # No word of which hosts are accepted: test answers any, development keeps
    # Rails' own list (localhost, .test, IP addresses).
    assert_equal "No site address is set. Addresses in pages and in password reset mails follow the request.", check.message
    assert_equal "PUBLIC_HOST=https://www.example.org", check.command
  end

  test "nobody having said, the warning is the one that fails closed: reset mails are not sent" do
    check = result("Site address", Setup::SystemCheck.run(address: SiteAddress.parse(nil)))

    assert_includes check.message, "password reset mails are not sent until it is set"
  end

  test "a configured address reads the same wherever the reset link comes from" do
    [ true, false ].each do |from_request|
      check = result("Site address", run_check(reset_link_from_request: from_request))

      assert_equal "This site answers at https://cms.example.org.", check.message
    end
  end

  # A proxy ends TLS and the address still says http: the pages' canonical
  # links, the sitemap and the reset mail carry http, no cookie is Secure and
  # no HSTS is sent, while the HTTPS row beside this one says OK.
  test "an http address reached over HTTPS is a warning that says which to change, and names the address" do
    check = result("Site address", run_check(address: SiteAddress.parse("http://docs.example.org"), request_ssl: true))

    assert_equal :warning, check.status
    assert_equal "This site answers at http://docs.example.org. The address is http but this page was reached over HTTPS: " \
      "set PUBLIC_HOST to the https address.", check.message
    assert_equal "PUBLIC_HOST=https://www.example.org", check.command
  end

  test "the address is OK as it is when it is https, when the page came over plain HTTP, and when nobody said how it came" do
    [ [ "https://docs.example.org", true ], [ "https://docs.example.org", false ],
      [ "http://docs.example.org", false ], [ "http://docs.example.org", nil ] ].each do |address, request_ssl|
      check = result("Site address", run_check(address: SiteAddress.parse(address), request_ssl: request_ssl))

      assert check.ok?, [ address, request_ssl ].inspect
      assert_equal "This site answers at #{address}.", check.message
      assert_nil check.command
    end
  end

  test "the address defaults to the site's own" do
    with_site_address("https://docs.example.org") do
      assert_equal "This site answers at https://docs.example.org.", result("Site address", Setup::SystemCheck.run).message
    end
    with_site_address(nil) do
      assert_equal :warning, result("Site address", Setup::SystemCheck.run).status
    end
  end

  test "with an admin address the CS Studio address row says where CS Studio answers" do
    with_site_address("https://docs.example.org") do
      with_admin_address("https://studio.example.org") do
        check = result("CS Studio address", Setup::SystemCheck.run)

        assert_equal :ok, check.status
        assert_equal "CS Studio answers at https://studio.example.org alone. The public address answers no CS Studio page.", check.message
      end
    end
  end

  test "without an admin address there is no CS Studio address row" do
    with_admin_address(nil) do
      assert_nil Setup::SystemCheck.run.find { |row| row.label == "CS Studio address" }
    end
  end

  test "HTTPS in production: an encrypted request is ok" do
    check = result("HTTPS", run_check(production: true, request_ssl: true))

    assert check.ok?
    assert_equal "This page was reached over an encrypted connection.", check.message
  end

  test "HTTPS in production: a plain request is a warning that says what to set" do
    check = result("HTTPS", run_check(production: true, request_ssl: false))

    assert_equal :warning, check.status
    assert_equal "This page was reached over plain HTTP. Passwords and sessions can be read on the way. " \
      "Set PUBLIC_HOST to an https address.", check.message
    assert_nil check.command
  end

  test "HTTPS is left out when nobody said how the page was reached, and outside production" do
    assert_nil result("HTTPS", run_check(production: true, request_ssl: nil))
    assert_nil result("HTTPS", run_check(production: true))
    assert_nil result("HTTPS", run_check(production: false, request_ssl: false))
    assert_nil result("HTTPS", run_check(production: false, request_ssl: true))
    # The default is the environment's, and the tests do not run in production.
    assert_nil result("HTTPS", Setup::SystemCheck.run(request_ssl: false))
  end

  test "with the request's address the Visitor address row stands after HTTPS, and without it there is none" do
    labels = run_check(production: true, request_ssl: true, remote_ip: "203.0.113.5").map(&:label)

    assert_equal [ "Site address", "Single sign-on", "HTTPS", "Visitor address", "Theme" ], labels.first(5)
    assert_nil result("Visitor address", run_check)
  end

  test "Visitor address is OK without Cloudflare's header" do
    [ nil, "", " " ].each do |header|
      check = result("Visitor address", run_check(remote_ip: "203.0.113.5", cf_connecting_ip: header))

      assert check.ok?
      assert_equal "Each visitor counts by the address their request comes from.", check.message
      assert_nil check.docs
    end
  end

  test "Visitor address is OK when Cloudflare's header is the address the request is counted by, however IPv6 is written" do
    [ %w[203.0.113.5 203.0.113.5], %w[2001:db8::1 2001:0db8:0:0::1] ].each do |remote_ip, header|
      check = result("Visitor address", run_check(remote_ip:, cf_connecting_ip: header))

      assert check.ok?, header
      assert_equal "Requests come through Cloudflare, and the visitor's own address is read.", check.message
    end
  end

  test "Visitor address warns when Cloudflare's header differs from the address counted, and links the hosting reference" do
    [ "203.0.113.5", "not an address" ].each do |header|
      check = result("Visitor address", run_check(remote_ip: "173.245.48.10", cf_connecting_ip: header))

      assert_equal :warning, check.status
      assert_equal "Requests come through Cloudflare, but the visitor's own address is not read: every visitor counts as " \
        "Cloudflare's. Set TRUSTED_PROXIES to Cloudflare's ranges.", check.message
      assert_equal Setup::SystemCheck::VISITOR_ADDRESS_DOCS, check.docs
      assert_nil check.command
    end
  end

  test "the Visitor address link points at the hosting reference's section that says how to fill TRUSTED_PROXIES" do
    path, anchor = Setup::SystemCheck::VISITOR_ADDRESS_DOCS.delete_prefix("https://github.com/dominikknafelj/ContentSpiel/blob/v#{ContentSpiel::VERSION}/").split("#")
    headings = Rails.root.join(path).read.scan(/^## (.+)$/).flatten
    slugs = headings.map { |heading| heading.downcase.gsub(/[^a-z0-9 _-]/, "").tr(" ", "-") }

    assert_includes slugs, anchor
  end

  test "without a theme folder the row says the default theme draws the site" do
    check = result("Theme", run_check(theme: Theme.new))

    assert check.ok?
    assert_equal "The default theme draws the site (THEME_PATH is not set).", check.message
    assert_nil check.command
  end

  test "with a theme folder the row names it, its templates and the start of its fingerprint, and not its path" do
    theme = Theme.load(ThemeFolder.new(ThemeTestHelper::PLAIN))
    check = result("Theme", run_check(theme: theme))

    assert check.ok?
    assert_equal "The theme “plain” draws the site (#{theme.template_count} templates, fingerprint #{theme.fingerprint[0, 8]}).", check.message
    assert_not_includes check.message, ThemeTestHelper::PLAIN.dirname.to_s
  end

  test "in production a stylesheet built for another theme is a warning that says to build again" do
    theme = Theme.load(ThemeFolder.new(ThemeTestHelper::PLAIN))
    check = result("Theme", run_check(theme: theme, production: true, request_ssl: true, stylesheet_probe: -> { false }))

    assert_equal :warning, check.status
    assert_equal "The theme “plain” is set, but the stylesheet was built for another theme, so the site is drawn with the wrong styles. " \
      "Build the site's image again: assets:precompile with THEME_PATH set.", check.message
    assert_nil check.command
  end

  test "in production the default theme under a stylesheet built with a theme is the same warning, the other way round" do
    check = result("Theme", run_check(theme: Theme.new, production: true, request_ssl: true, stylesheet_probe: -> { false }))

    assert_equal :warning, check.status
    assert_equal "The default theme is set, but the stylesheet was built for another theme, so the site is drawn with the wrong styles. " \
      "Build the site's image again: assets:precompile without THEME_PATH.", check.message
  end

  # Outside production no boot refuses a stylesheet built for another theme
  # (a development server starts under anything), so this row is the one
  # place that says it, with the command that builds it.
  test "outside production a stylesheet built for another theme is a warning with the command that builds it" do
    theme = Theme.load(ThemeFolder.new(ThemeTestHelper::PLAIN))
    check = result("Theme", run_check(theme: theme, production: false, stylesheet_probe: -> { false }))

    assert_equal :warning, check.status
    assert_equal "The theme “plain” is set, but the stylesheet was built for another theme or for an earlier state of this one, " \
      "so the site is drawn with the wrong styles. A test run does that, also while bin/dev runs: it builds the default " \
      "theme's stylesheet into the same place. Build the theme's again with THEME_PATH set as the server has it: " \
      "run this command, or start bin/dev again.", check.message
    assert_equal "bin/rails tailwindcss:build", check.command
    assert Setup::SystemCheck::STYLESHEET_COMMAND.frozen?

    default = result("Theme", run_check(theme: Theme.new, production: false, stylesheet_probe: -> { false }))
    assert_equal :warning, default.status
    assert_includes default.message, "The default theme is set, but the stylesheet was built for another theme"
    assert_equal "The default theme is set, but the stylesheet was built for another theme, so the site is drawn with the wrong " \
      "styles. Build it again without THEME_PATH: run this command, or start bin/dev again.", default.message
    assert_no_match(/keeps it built/, check.message + default.message)
  end

  # R3 of the re-review. A build takes the stamp away before it starts and
  # writes it after it succeeded (`ThemeCss.build`), and a fresh checkout
  # has none: with no stamp nothing "was built for another theme". The probe
  # answers nil for that, and the row says what is so, with the same command.
  test "with no stamp at all the row says the stylesheet was not built or its build failed, for either theme, with the command" do
    default = result("Theme", run_check(theme: Theme.new, production: false, stylesheet_probe: -> { nil }))

    assert_equal :warning, default.status
    assert_equal "The default theme is set, but the public stylesheet has not been built, or its last build failed, so the site " \
      "is drawn with an earlier build's styles or with none. Build it without THEME_PATH: run this command, or start bin/dev " \
      "again. If the build fails, it says why where it runs.", default.message
    assert_equal "bin/rails tailwindcss:build", default.command
    assert_no_match(/another theme/, default.message)

    theme = Theme.load(ThemeFolder.new(ThemeTestHelper::PLAIN))
    themed = result("Theme", run_check(theme: theme, production: false, stylesheet_probe: -> { nil }))

    assert_equal "The theme “plain” is set, but the public stylesheet has not been built, or its last build failed, so the site " \
      "is drawn with an earlier build's styles or with none. Build it with THEME_PATH set as the server has it: run this " \
      "command, or start bin/dev again. If the build fails, it says why where it runs.", themed.message
    assert_equal "bin/rails tailwindcss:build", themed.command

    production = result("Theme", run_check(theme: theme, production: true, request_ssl: true, stylesheet_probe: -> { nil }))
    assert_equal "The theme “plain” is set, but the public stylesheet has not been built, or its last build failed, so the site " \
      "is drawn with an earlier build's styles or with none. Build the site's image again: assets:precompile with THEME_PATH set.",
      production.message
    assert_nil production.command
  end

  test "the row's own probe tells no stamp from another theme's" do
    Dir.mktmpdir("root") do |root|
      probe = Setup::SystemCheck.stylesheet_probe(Theme.new, root: root)
      assert_nil probe.call, "no stamp"

      ThemeCss.stamp!(ThemeFolder.new(nil), root: root)
      assert_equal true, probe.call

      ThemeCss.stamp!(ThemeFolder.new(ThemeTestHelper::PLAIN), root: root)
      assert_equal false, probe.call, "another theme's"
    end
  end

  test "a probe that raises is a stylesheet that was not built for the theme, and never a path" do
    check = result("Theme", run_check(theme: Theme.new, stylesheet_probe: -> { raise Errno::EACCES, "/rails/app/assets/builds/theme.stamp" }))

    assert_equal :warning, check.status
    assert_not_includes check.message, "/rails"
  end

  # A theme refused on a development reload has no path (it brings nothing),
  # so the row said "The default theme draws the site (THEME_PATH is not
  # set)", OK, while a theme was set and every public page raised.
  test "a theme that was refused when it was last read is a warning that says so, and never the folder's path or the reason's words" do
    with_theme_copy do |dir|
      dir.join("views/pages/shwo.html.erb").write("x")
      refused = Theme.prepare(ThemeFolder.new(dir), reload: true)
      check = result("Theme", run_check(theme: refused, production: false))

      assert_equal :warning, check.status
      assert_equal "The theme folder was refused when it was last read, and the public site answers with the reason until the " \
        "folder is corrected. bin/rails theme:check says what is wrong with it.", check.message
      assert_not_includes check.message, dir.to_s
      assert_not_includes check.message, "shwo"
    end
  end

  test "the row's own probe reads the build's stamp: this suite's stylesheet is the default theme's" do
    assert_equal "default", ThemeFolder.stamp(Rails.root), "bin/rails tailwindcss:build stamps the stylesheet the tests read"
    assert result("Theme", Setup::SystemCheck.run(theme: Theme.new)).ok?

    theme = Theme.load(ThemeFolder.new(ThemeTestHelper::PLAIN))
    assert_equal :warning, result("Theme", Setup::SystemCheck.run(theme: theme)).status
  end

  test "the real storage probe works against the test disk service" do
    assert_no_difference "ActiveStorage::Blob.count" do
      assert result("File storage", Setup::SystemCheck.run).ok?
    end
  end

  test "a storage failure is a warning, not an exception" do
    check = result("File storage", run_check(storage_probe: -> { raise Errno::EACCES }))

    assert_equal :warning, check.status
    assert_includes check.message, "writable"
  end

  test "a missing libvips is a warning" do
    check = result("Image processing", run_check(image_probe: -> { raise LoadError }))

    assert_equal :warning, check.status
    assert_includes check.message, "libvips"
  end

  test "jobs are fine when an in-process adapter runs them" do
    assert result("Background jobs", run_check(queue_adapter: "async")).ok?
  end

  test "Solid Queue without a recent worker heartbeat is a warning" do
    check = result("Background jobs", run_check(queue_adapter: "solid_queue", worker_alive_probe: -> { false }))

    assert_equal :warning, check.status
    assert_includes check.message, "SOLID_QUEUE_IN_PUMA"
  end

  test "Solid Queue with a live worker is ok" do
    assert result("Background jobs", run_check(queue_adapter: "solid_queue", worker_alive_probe: -> { true })).ok?
  end

  include MailState

  # The Mail row is `MailSettings#state` in the state's own words
  # (`admin.mail.states.*`), the same line the Settings card shows. It is
  # the model's data: the link to Settings is a symbol the row's component
  # resolves, never a path.
  test "the Mail row answers each state with its words" do
    expected = {
      not_set_up: [ :warning, "Not set up. Password resets and invites are off." ],
      untested: [ :warning, "Saved, not tested. Send a test mail to turn on resets and invites." ],
      working: [ :ok, /\AWorking\. Last mail sent \d+ \w+, \d\d:\d\d\.\z/ ],
      failed: [ :warning, /\ALast send failed \d+ \w+, \d\d:\d\d: the server refused the login\.\z/ ]
    }

    expected.each do |state, (status, message)|
      with_mail_state(state) do
        check = result("Mail", Setup::SystemCheck.run(address: SiteAddress.parse("https://cms.example.org")))

        assert_equal status, check.status, state.to_s
        assert_match message.is_a?(String) ? Regexp.new("\\A#{Regexp.escape(message)}") : message, check.message, state.to_s
        if state.in?(%i[not_set_up untested])
          assert_equal Setup::SystemCheck::MAIL_FALLBACK_COMMAND, check.command, state.to_s
          assert_includes check.message, Setup::SystemCheck::MAIL_FALLBACK_MESSAGE
        else
          assert_nil check.command, state.to_s
        end
      end
    end
  end

  test "in production without a site address the Mail row says the address is what is missing" do
    with_mail_state(:untested) do
      check = result("Mail", Setup::SystemCheck.run(address: SiteAddress.parse(nil), production: true,
        mail_settings: MailSettings.current(env: {}, production: true, address: SiteAddress.parse(nil))))

      assert_equal :warning, check.status
      assert_equal "Not set up: the site's address (PUBLIC_HOST) is missing, so no link can be mailed. " \
        "#{Setup::SystemCheck::MAIL_FALLBACK_MESSAGE}", check.message
    end
  end

  test "a host's sender address that is not one address is Not set up, and the row names the variable" do
    with_mail_state(:untested) do
      check = result("Mail", Setup::SystemCheck.run(address: SiteAddress.parse("https://cms.example.org"),
        mail_settings: MailSettings.current(env: { "MAIL_SENDER_ADDRESS" => "no-reply@" })))

      assert_equal :warning, check.status
      assert_equal "Not set up: the sender address the host sets (MAIL_SENDER_ADDRESS) is not one address, like no-reply@example.com. " \
        "#{Setup::SystemCheck::MAIL_FALLBACK_MESSAGE}", check.message
    end
  end

  test "System status shows a failure's sentence and never the server's line" do
    with_mail_state(:failed) do
      Current.site.update_columns(mail_failure: { "key" => "connect", "line" => "Connection refused - connect(2) for smtp.example.test:587" }) # version: none (a test)
      Current.site = nil

      check = result("Mail", Setup::SystemCheck.run(address: SiteAddress.parse("https://cms.example.org")))

      assert_includes check.message, "could not reach the server"
      assert_not_includes check.message, "Connection refused"
      assert_not_includes check.message, "smtp.example.test"
    end
  end

  test "the fallback command is a fixed string that sets a password, ends the sessions and is audited" do
    user = users(:reader)
    Session.start(user: user, method: "password", user_agent: nil, ip_address: nil)
    ruby = Setup::SystemCheck::MAIL_FALLBACK_COMMAND[/runner '(.*)'\z/, 1]
      .sub("you@example.com", user.email_address).gsub("a new password", "a brand new pass 1")

    output, = capture_io { assert_equal true, eval(ruby) }
    assert_equal "true\n", output
    assert user.reload.authenticate("a brand new pass 1")
    assert_equal 0, user.sessions.count
    assert Setup::SystemCheck::MAIL_FALLBACK_COMMAND.frozen?
    assert_equal 2, Setup::SystemCheck::MAIL_FALLBACK_COMMAND.scan("a new password").size
  end

  test "the Mail row links to Settings only for a viewer who holds settings.manage, and as data" do
    with_mail_state(:failed) do
      address = SiteAddress.parse("https://cms.example.org")

      assert_equal :mail_settings, result("Mail", Setup::SystemCheck.run(address: address, mail_settings_link: true)).link
      assert_nil result("Mail", Setup::SystemCheck.run(address: address)).link
      assert_nil result("Mail", Setup::SystemCheck.run(address: address, mail_settings_link: false)).link
    end
  end

  test "the Images row is OK when every kept image is made with the current settings, and warns with the counts otherwise" do
    ok = result("Images", run_check(image_progress: progress(total: 4, made: 4, failed: 0)))
    assert ok.ok?
    assert_equal "All images are ready.", ok.message

    none = result("Images", run_check(image_progress: progress(total: 0, made: 0, failed: 0)))
    assert none.ok?

    behind = result("Images", run_check(image_progress: progress(total: 10, made: 7, failed: 0)))
    assert_not behind.ok?
    assert_equal "3 images are still being made.", behind.message
    assert_nil behind.command
  end

  test "a failed image is counted as could not be made" do
    only_failed = result("Images", run_check(image_progress: progress(total: 10, made: 8, failed: 2)))
    assert_equal "2 images could not be made.", only_failed.message
    assert_not only_failed.ok?

    both = result("Images", run_check(image_progress: progress(total: 10, made: 7, failed: 2)))
    assert_not both.ok?
    assert_equal "1 image is still being made. 2 images could not be made.", both.message

    one_failed = result("Images", run_check(image_progress: progress(total: 10, made: 9, failed: 1)))
    assert_equal "1 image could not be made.", one_failed.message
  end

  test "waiting images are total minus made minus failed, and one image is singular" do
    one = result("Images", run_check(image_progress: progress(total: 5, made: 4, failed: 0)))
    assert_equal "1 image is still being made.", one.message
    assert_not one.ok?

    eight = result("Images", run_check(image_progress: progress(total: 10, made: 2, failed: 0)))
    assert_equal "8 images are still being made.", eight.message
  end

  test "a count that raises leaves the Images row out and logs its class, and every other row is there" do
    failing = Object.new
    def failing.counts = raise(ActiveRecord::StatementInvalid, "PG::QueryCanceled: the counts' statement")

    results = nil
    logged = capture_log { results = run_check(image_progress: failing) }

    assert_equal [ "Site address", "Single sign-on", "Theme", "File storage", "Image processing", "Background jobs", "Search", "Backups", "Mail", "Forms" ], results.map(&:label)
    assert_includes logged, "ActiveRecord::StatementInvalid"
    assert_not_includes logged, "PG::QueryCanceled"
  end

  test "the Images row links to Settings only when the caller says the viewer may manage them, and as data" do
    behind = progress(total: 2, made: 1, failed: 0)

    assert_equal :image_settings, result("Images", run_check(image_progress: behind, image_settings_link: true)).link
    assert_nil result("Images", run_check(image_progress: behind)).link
  end

  test "the Image processing warning says pages show previews and no longer names the original" do
    message = result("Image processing", run_check(image_probe: -> { false })).message

    assert_match(/so images can't be made and pages show their previews\.\z/, message)
    assert_no_match(/variant|original/i, message)
  end

  test "a Result built without a command or docs link has neither" do
    check = Setup::SystemCheck::Result.new(label: "x", status: :ok, message: "fine")

    assert_nil check.command
    assert_nil check.docs
  end

  # A command is shown to anyone who may view the status page and, in the
  # wizard, before anyone is signed in: each is a fixed string.
  test "only the site address, the not-ready mail and the stopped search warnings carry a command, each a fixed string" do
    results = with_mail_state(:not_set_up) do
      run_check(address: SiteAddress.parse(nil), production: true, request_ssl: false,
        remote_ip: "173.245.48.10", cf_connecting_ip: "203.0.113.5",
        storage_probe: -> { false }, image_probe: -> { false }, queue_adapter: "solid_queue", worker_alive_probe: -> { false },
        stylesheet_probe: -> { false }, image_progress: progress(total: 3, made: 0, failed: 1),
        search: search_status(state: :stopped, done: 1, total: 3, count: nil))
    end

    # Every row that can warn does. The theme's carries no command in
    # production, where the build is the image's and no one command.
    assert results.none?(&:ok?)
    assert_equal({ "Site address" => Setup::SystemCheck::SITE_ADDRESS_COMMAND, "Mail" => Setup::SystemCheck::MAIL_FALLBACK_COMMAND,
        "Search" => Setup::SystemCheck::SEARCH_REINDEX_COMMAND },
      results.select(&:command).to_h { |check| [ check.label, check.command ] })
    assert Setup::SystemCheck::SITE_ADDRESS_COMMAND.frozen?
  end

  test "the Forms row warns for missing keys, for mail that is not set up with a mailing form and for undelivered submissions, and is ok otherwise" do
    with_mail_state(:working) do
      assert_equal [ :ok, "Forms are working." ], result("Forms", run_check).then { |row| [ row.status, row.message ] }
    end

    without_encryption_keys do
      check = result("Forms", run_check)
      assert_equal :warning, check.status
      assert_equal "This site has no encryption keys, so its forms can't take answers.", check.message
    end

    with_mail_state(:not_set_up) do
      check = result("Forms", run_check)
      assert_equal :warning, check.status
      assert_equal "Mail isn't set up, so 1 form doesn't send its mail.", check.message
      Forms::Destination.create!(form: forms(:newsletter), kind: "mail", settings: { "recipients" => "a@example.com" })
      assert_equal "Mail isn't set up, so 2 forms don't send their mail.", result("Forms", run_check).message
    end

    with_mail_state(:untested) do
      assert_equal :ok, result("Forms", run_check).status, "mail that is set up is tried, tested or not"
    end

    with_mail_state(:working) do
      failed_submission(forms(:contact))
      failed_submission(forms(:contact))
      check = result("Forms", run_check(forms_link: true))
      assert_equal :warning, check.status
      assert_equal "2 submissions weren't delivered.", check.message
      assert_equal :forms, check.link
      assert_nil result("Forms", run_check).link
    end
  end

  test "a submission with one failed and one waiting delivery counts once as undelivered" do
    failed_submission(forms(:contact))
    submission = Forms::Submission.last
    Forms::Delivery.create!(submission: submission, kind: "mail", state: "waiting")
    with_mail_state(:working) do
      assert_equal "1 submission wasn't delivered.", result("Forms", run_check).message
    end
  end

  test "when several warnings hold they are one row, the keys first, then mail, then undelivered submissions" do
    failed_submission(forms(:contact))
    without_encryption_keys do
      with_mail_state(:not_set_up) do
        assert_equal "This site has no encryption keys, so its forms can't take answers. " \
          "Mail isn't set up, so 1 form doesn't send its mail. 1 submission wasn't delivered.", result("Forms", run_check).message
      end
    end
  end

  test "a trashed form's failed deliveries and mail destination are not counted" do
    failed_submission(forms(:contact))
    forms(:contact).update_columns(trashed_at: Time.current) # version: none (a test)

    with_mail_state(:not_set_up) do
      assert_equal [ :ok, "Forms are working." ], result("Forms", run_check).then { |row| [ row.status, row.message ] }
    end
  end

  test "with no forms it says so and is ok" do
    Forms::Form.update_all(trashed_at: Time.current) # version: none (a test)

    without_encryption_keys do
      with_mail_state(:not_set_up) do
        check = result("Forms", run_check)
        assert_equal [ :ok, "No forms yet." ], [ check.status, check.message ]
      end
    end
  end

  test "with a provider that answers the row is ok and names the provider and the full issuer URL" do
    with_fake_idp do |idp|
      check = result("Single sign-on", run_check)

      assert check.ok?
      assert_equal "#{OidcHelper::NAME} (#{idp.issuer}) answers.", check.message
      assert_no_match(/#{OidcHelper::CLIENT_SECRET}/, check.message)
      assert_equal 1, idp.requests.count { |request| request.path.end_with?("openid-configuration") }
      result("Single sign-on", run_check)
      assert_equal 1, idp.requests.count { |request| request.path.end_with?("openid-configuration") }, "the second run reads the cache"
    end
  end

  test "required adds its sentence" do
    with_fake_idp(required: true) do |idp|
      assert_equal "#{OidcHelper::NAME} (#{idp.issuer}) answers. Required for everyone but owners.", result("Single sign-on", run_check).message
    end
  end

  test "a provider that doesn't answer is a warning with the reason as a phrase, not the code" do
    with_fake_idp do |idp|
      idp.down!
      check = result("Single sign-on", run_check)

      assert_equal :warning, check.status
      assert_equal "#{OidcHelper::NAME} (#{idp.issuer}) didn't answer: it could not be reached. Nobody can sign in with it until it does.", check.message
      assert_no_match(/unreachable|#{OidcHelper::CLIENT_SECRET}/, check.message)
    end
  end

  test "every reason of an unreachable provider has a phrase, and a status is named" do
    provider = Struct.new(:name, :issuer, :error) { def configuration = raise(error) }
    reasons = %w[unreachable not_json issuer_mismatch missing_endpoint http_503]
    reasons.each do |reason|
      error = SignIn::Sso::Unavailable.new("x", reason: reason)
      message = result("Single sign-on", run_check(sso_provider: provider.new("Okta", "https://id.example.com/tenant/v2.0", error))).message
      assert_no_match(/translation missing|#{reason}/, message)
    end
    assert_includes result("Single sign-on", run_check(sso_provider: provider.new("Okta", "https://id.example.com/tenant/v2.0", SignIn::Sso::Unavailable.status(503)))).message, "HTTP status 503"
  end

  test "without a provider the row is off, which is neither ok nor a failure" do
    check = result("Single sign-on", run_check(sso_provider: nil))

    assert_equal :off, check.status
    assert check.off?
    assert_not check.ok?
    assert_equal "Not set up. The hosting reference lists its variables.", check.message
  end

  # Backups

  test "Backups: a good backup under 26 hours is ok with its age and size" do
    travel_to Time.utc(2026, 11, 18, 12) do
      row = result("Backups", run_check(backup_status: backup_status(last_ok_at: 5.hours.ago, database_bytes: 100 * 1024 * 1024, files_bytes: 330 * 1024 * 1024)))

      assert_predicate row, :ok?
      assert_equal "Last backup 5 hours ago, 430 MB.", row.message
    end
  end

  test "Backups: no status file warns that none are configured, with the reference's link" do
    row = result("Backups", run_check(backup_status: :none))

    assert_equal :warning, row.status
    assert_equal "No backup has run on this site. The backups reference says how to set them up.", row.message
    assert_equal Setup::SystemCheck::BACKUPS_DOCS, row.docs
  end

  test "Backups: an unreadable status file is a warning that says so" do
    row = result("Backups", run_check(backup_status: ContentSpiel::Backup::Status.unreadable))

    assert_equal :warning, row.status
    assert_equal "The backup status file can't be read, so the state of the backups is unknown.", row.message
  end

  test "Backups: 26 hours or older warns with the age" do
    travel_to Time.utc(2026, 11, 18, 12) do
      at26 = result("Backups", run_check(backup_status: backup_status(last_ok_at: 26.hours.ago)))
      at50 = result("Backups", run_check(backup_status: backup_status(last_ok_at: 50.hours.ago)))

      assert_equal :warning, at26.status
      assert_equal "The last good backup was 26 hours ago.", at26.message
      assert_equal "The last good backup was 2 days ago.", at50.message
    end
  end

  test "Backups: no good backup yet says so" do
    row = result("Backups", run_check(backup_status: backup_status(last_ok_at: nil)))

    assert_equal "No backup has succeeded yet.", row.message
  end

  test "Backups: a failed run warns with its reason, and a stale one says both" do
    travel_to Time.utc(2026, 11, 18, 12) do
      fresh = result("Backups", run_check(backup_status: backup_status(outcome: "failed", error: "wrong_password", last_ok_at: 2.hours.ago)))
      stale = result("Backups", run_check(backup_status: backup_status(outcome: "failed", error: "wrong_password", last_ok_at: 30.hours.ago)))

      assert_equal "The last backup failed: the repository's password is wrong.", fresh.message
      assert_equal "The last backup failed: the repository's password is wrong. The last good backup was 30 hours ago.", stale.message
    end
  end

  test "Backups: a failed monthly check warns with its reason even when the backup is fresh" do
    travel_to Time.utc(2026, 11, 18, 12) do
      row = result("Backups", run_check(backup_status: backup_status(last_ok_at: 1.hour.ago, last_check_outcome: "failed", check_error: "other")))

      assert_equal :warning, row.status
      assert_equal "The monthly check of the backups failed: an unexpected error; the backup accessory's log says more.", row.message
    end
  end

  test "Backups: another CMS version warns and offers the reboot command" do
    travel_to Time.utc(2026, 11, 18, 12) do
      row = result("Backups", run_check(backup_status: backup_status(last_ok_at: 1.hour.ago, cms_version: "0.0.1")))

      assert_equal "The backup accessory runs ContentSpiel 0.0.1 and the site #{ContentSpiel::VERSION}. Reboot it to move it to the site\'s version:", row.message
      assert_equal "kamal accessory reboot backup", row.command
    end
  end

  test "Backups: the accessory's own version wins over the status's, so a reboot clears the warning before the next run" do
    travel_to Time.utc(2026, 11, 18, 12) do
      rebooted = ContentSpiel::Backup::RunningVersion.new(cms_version: ContentSpiel::VERSION, started_at: 10.minutes.ago, every_hours: 24)
      row = result("Backups", run_check(backup_status: backup_status(last_ok_at: 1.hour.ago, cms_version: "0.0.1"), running_version: rebooted))

      assert_predicate row, :ok?
      assert_nil row.command

      behind = ContentSpiel::Backup::RunningVersion.new(cms_version: "0.0.2", started_at: 10.minutes.ago, every_hours: 24)
      row = result("Backups", run_check(backup_status: backup_status(last_ok_at: 1.hour.ago), running_version: behind))

      assert_equal "The backup accessory runs ContentSpiel 0.0.2 and the site #{ContentSpiel::VERSION}. Reboot it to move it to the site\'s version:", row.message
      assert_equal "kamal accessory reboot backup", row.command
    end
  end

  test "Backups: without the accessory's file (none, or unreadable) the status's version is compared" do
    travel_to Time.utc(2026, 11, 18, 12) do
      row = result("Backups", run_check(backup_status: backup_status(last_ok_at: 1.hour.ago, cms_version: "0.0.1"), running_version: :none))

      assert_equal "The backup accessory runs ContentSpiel 0.0.1 and the site #{ContentSpiel::VERSION}. Reboot it to move it to the site\'s version:", row.message
    end
  end

  test "Backups: BACKUPS=off is an off row with the reference's link, with a status file or without" do
    travel_to Time.utc(2026, 11, 18, 12) do
      [ :none, backup_status(outcome: "failed", error: "other", last_ok_at: 90.hours.ago), backup_status(last_ok_at: 1.hour.ago) ].each do |status|
        row = result("Backups", run_check(backup_status: status, backups_off: true))

        assert_equal :off, row.status
        assert_predicate row, :off?
        assert_equal "Switched off with BACKUPS=off: this site keeps no backups.", row.message
        assert_equal Setup::SystemCheck::BACKUPS_DOCS, row.docs
        assert_nil row.command
      end
    end
  end

  # `false` is what Kamal hands the container for an unquoted `off` in
  # config/deploy.yml (YAML reads it as false).
  test "Backups: BACKUPS is off for off or false in any case, stripped, and a misspelt value keeps the warning" do
    [ "off", "OFF", " Off\n", "false", "False" ].each { |value| assert ContentSpiel::Backup.off?({ "BACKUPS" => value }), value.inspect }
    [ nil, "", "of", "no", "0", "true", "disabled", "off please" ].each do |value|
      assert_not ContentSpiel::Backup.off?({ "BACKUPS" => value }), value.inspect
    end

    row = result("Backups", run_check(backup_status: :none, backups_off: ContentSpiel::Backup.off?({ "BACKUPS" => "of" })))
    assert_equal :warning, row.status
    assert_equal "No backup has run on this site. The backups reference says how to set them up.", row.message
  end

  test "Backups: the row warns at the accessory's cadence plus 2 hours, and at 26 hours with a day's or no file" do
    travel_to Time.utc(2026, 11, 18, 12) do
      every6 = ContentSpiel::Backup::RunningVersion.new(cms_version: ContentSpiel::VERSION, started_at: 3.days.ago, every_hours: 6)
      assert_predicate result("Backups", run_check(backup_status: backup_status(last_ok_at: (8.hours - 1.minute).ago), running_version: every6)), :ok?
      at8 = result("Backups", run_check(backup_status: backup_status(last_ok_at: 8.hours.ago), running_version: every6))
      assert_equal :warning, at8.status
      assert_equal "The last good backup was 8 hours ago.", at8.message

      daily = ContentSpiel::Backup::RunningVersion.new(cms_version: ContentSpiel::VERSION, started_at: 3.days.ago, every_hours: 24)
      [ daily, :none ].each do |running|
        assert_predicate result("Backups", run_check(backup_status: backup_status(last_ok_at: (26.hours - 1.minute).ago), running_version: running)), :ok?
        assert_equal :warning, result("Backups", run_check(backup_status: backup_status(last_ok_at: 26.hours.ago), running_version: running)).status
      end
    end
  end

  test "Backups: no message names the snapshot or the repository" do
    travel_to Time.utc(2026, 11, 18, 12) do
      status = backup_status(outcome: "failed", error: "destination_unreachable", last_ok_at: 60.hours.ago, snapshot: "deadbeef1234", last_check_outcome: "failed", check_error: "other", cms_version: "0.0.1")
      row = result("Backups", run_check(backup_status: status))

      assert_no_match(/deadbeef|repo:|s3:/, row.message)
    end
  end

  private
    def failed_submission(form)
      submission = Forms::Submission.create!(form: form, locale: "en", answers: [])
      Forms::Delivery.create!(submission: submission, kind: "mail", state: "failed")
    end

    def progress(**counts) = Struct.new(:counts).new(counts)

    def capture_log
      io = StringIO.new
      previous = Rails.logger
      Rails.logger = ActiveSupport::Logger.new(io)
      yield
      io.string
    ensure
      Rails.logger = previous
    end

    def backup_status(**overrides)
      ContentSpiel::Backup::Status.new(**{ finished_at: Time.current, outcome: "ok", snapshot: "abc123", database_bytes: 1, files_bytes: 1,
        duration_seconds: 5, first_run_at: 90.days.ago, last_ok_at: Time.current, last_check_at: nil, last_check_outcome: nil,
        check_error: nil, error: nil, cms_version: ContentSpiel::VERSION }.merge(overrides))
    end

    def search_status(**overrides)
      SiteSearch::Status.new(**{ name: "postgres", label: "Built-in", state: :ready, done: nil, total: nil, count: 1200,
        health: nil, limited: [], tags_only: false }.merge(overrides))
    end

    def run_check(**overrides)
      defaults = {
        search: search_status,
        storage_probe: -> { true }, image_probe: -> { true }, worker_alive_probe: -> { true },
        queue_adapter: "async", address: SiteAddress.parse("https://cms.example.org"), stylesheet_probe: -> { true },
        backups_off: false
      }
      Setup::SystemCheck.run(**defaults.merge(overrides))
    end

    def result(label, results) = results.find { |r| r.label == label }
end
