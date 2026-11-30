require "test_helper"

# The public stylesheet's entry file (theming spec §4): the default theme's
# styles, then the theme's stylesheet, then where the theme's templates are
# for the utility scan. Text only: the build itself is tried once in CI
# (`bin/theme-build-check`), because it writes app/assets/builds, which
# every other test reads.
class ThemeCssTest < ActiveSupport::TestCase
  PLAIN = ThemeTestHelper::PLAIN
  ROOT = Rails.root

  # Drawn into the page or linked (`ThemeCss::INLINE_LIMIT`): the weighed
  # size is the gzipped one, at or under the limit is drawn in under
  # `automatic`, the default mode, and the line the build prints says which,
  # with both sizes in KB of 1,024 bytes.
  test "a stylesheet at or under the gzipped limit is drawn in, over it linked, and the build's line says which" do
    small = ".a{color:red}" * 10
    size = ThemeCss.compressed_size(small)
    assert_equal Zlib.gzip(small).bytesize, size
    assert ThemeCss.inline_for?(:automatic, size, limit: size)
    assert_not ThemeCss.inline_for?(:automatic, size, limit: size - 1)
    assert ThemeCss.inline_for?(:automatic, 14 * 1024)
    assert_not ThemeCss.inline_for?(:automatic, 14 * 1024 + 1)
    assert_raises(ArgumentError) { ThemeCss.inline_for?(:always, size) }
    assert_raises(ArgumentError) { ThemeCss.inline_for?(nil, size) }
    assert_not ThemeCss.inline_for?(:automatic, ThemeCss.compressed_size(Random.new(1).bytes(20 * 1024))), "20 KB that do not compress are over the limit"
    assert ThemeCss.inline_for?(:automatic, ThemeCss.compressed_size("a" * 200_000)), "a large file that compresses well is weighed by what crosses the wire"
    assert_equal "11.4", ThemeCss.kilobytes(11_674)

    Dir.mktmpdir("root") do |dir|
      root = Pathname(dir)
      assert_nil ThemeCss.inline_sentence(root: root), "nothing built, nothing said"
      root.join(ThemeCss::OUTPUT).dirname.mkpath
      root.join(ThemeCss::OUTPUT).write(small)
      assert_match(/\A\[ContentSpiel\] The public stylesheet \(0\.1 KB, 0\.\d KB gzipped\) is drawn into each public page: it is at or under 14 KB gzipped \(Settings › Page speed: Automatic\)\.\z/,
        ThemeCss.inline_sentence(root: root))
      assert_match(/is linked from each public page: it is over 0 KB gzipped \(Settings › Page speed: Automatic\)\./, ThemeCss.inline_sentence(root: root, limit: 10))
    end
  end

  # Settings → Page speed: "inline" draws in whatever the size, "file" links
  # whatever the size, and a mode may be a String (the stored column) or a
  # Symbol.
  test "the two fixed modes decide alone, whatever the size, and the modes are the column's three" do
    assert_equal %w[automatic inline file], ThemeCss::MODES
    [ 0, 14 * 1024 + 1, 200 * 1024 ].each do |size|
      assert ThemeCss.inline_for?("inline", size)
      assert ThemeCss.inline_for?(:inline, size)
      assert_not ThemeCss.inline_for?("file", size)
    end
    assert ThemeCss.inline_for?("automatic", 14 * 1024)
    assert_not ThemeCss.inline_for?("automatic", 14 * 1024 + 1)
  end

  test "without a theme the entry is the default theme's file, and its folder for the watch, and nothing else" do
    assert_equal <<~CSS, ThemeCss.entry(ThemeFolder.new(nil), root: ROOT)
      @import "../../app/assets/tailwind/themes/default/theme.css";
      @source "../../app/assets/tailwind/themes/default";
    CSS
  end

  # Block types spec, decision 7, and the owner's answer 4: the default
  # theme's own file first (its tokens, prose and sections), then each
  # registered type's stylesheet once, in registration order, then the
  # theme's; a component outside app/components/blocks (an engine's) has its
  # folder scanned, and an outside stylesheet's folder is watched.
  test "the entry imports the default theme, each registered stylesheet once in registration order, then the theme's, and scans an outside component's folder" do
    Dir.mktmpdir("gem") do |dir|
      gem = Pathname(dir)
      gem.join("album.css").write("")
      default = ROOT.join("app/assets/tailwind/themes/default")
      blocks = [
        ThemeCss::Block.new(stylesheet: default.join("code.css"), source: nil),
        ThemeCss::Block.new(stylesheet: nil, source: nil),
        ThemeCss::Block.new(stylesheet: gem.join("album.css"), source: gem),
        ThemeCss::Block.new(stylesheet: default.join("code.css"), source: nil)
      ]
      relative = ->(path) { Pathname(path).realpath.relative_path_from(ROOT.join("tmp/theme")).to_s }

      assert_equal <<~CSS, ThemeCss.entry(ThemeFolder.new(PLAIN), root: ROOT, blocks: blocks)
        @import "../../app/assets/tailwind/themes/default/theme.css";
        @import "../../app/assets/tailwind/themes/default/code.css";
        @import "#{relative.(gem.join("album.css"))}";
        @import "../../test/fixtures/themes/plain/assets/stylesheets/theme.css";
        @source "../../app/assets/tailwind/themes/default";
        @source "#{relative.(gem)}";
        @source "../../test/fixtures/themes/plain/assets/stylesheets";
        @source "../../test/fixtures/themes/plain/views";
        @source "../../test/fixtures/themes/plain/components";
        @source "../../test/fixtures/themes/plain/javascript";
      CSS
    end
  end

  # Review focus 4: a theme re-colours a block by declaring its token again,
  # which works only while the theme's stylesheet comes last.
  test "a theme's stylesheet is imported after every type's, so a block token it declares again wins" do
    imports = ThemeCss.entry(ThemeFolder.new(PLAIN), root: ROOT, blocks: BlockTypes.theme_css_blocks).scan(/^@import "([^"]+)";$/).flatten

    assert_equal "../../test/fixtures/themes/plain/assets/stylesheets/theme.css", imports.last
    assert_equal "../../app/assets/tailwind/themes/default/theme.css", imports.first
  end

  # Task 3 review M3: Tailwind's watcher reports a changed file by its real
  # path and compares it with the path it was told, so a gem reached
  # through a link (a bundle path under a linked home, every temporary
  # folder on macOS) is written by where it really is, as a theme is.
  test "an outside type's stylesheet and folder are written by their real paths" do
    Dir.mktmpdir("gem") do |dir|
      real = Pathname(dir).realpath
      real.join("gem").mkpath
      real.join("gem/album.css").write("")
      File.symlink(real.join("gem"), real.join("linked"))
      linked = real.join("linked")
      blocks = [ ThemeCss::Block.new(stylesheet: linked.join("album.css"), source: linked, type: "gallery/album") ]
      relative = ->(path) { path.relative_path_from(ROOT.join("tmp/theme")).to_s }
      entry = ThemeCss.entry(ThemeFolder.new(nil), root: ROOT, blocks: blocks)

      assert_includes entry, %(@import "#{relative.(real.join("gem/album.css"))}";)
      assert_includes entry, %(@source "#{relative.(real.join("gem"))}";)
      assert_not_includes entry, "linked"
    end
  end

  # Task 6 review M8: the type stylesheets are written by their real paths,
  # so the root is read by its real path too, or a checkout reached through
  # a link wrote the default theme's files out of the link and back in.
  test "an application reached through a link writes the same entry as one that is not" do
    Dir.mktmpdir("link") do |dir|
      linked = Pathname(dir).join("app")
      File.symlink(ROOT, linked)
      blocks = BlockTypes.theme_css_blocks

      assert_equal ThemeCss.entry(ThemeFolder.new(PLAIN), root: ROOT, blocks: blocks), ThemeCss.entry(ThemeFolder.new(PLAIN), root: linked, blocks: blocks)
    end
  end

  # Task 3 review M4: a gem's stylesheet that is gone (an engine being
  # edited, a gem uninstalled under a running watch) is that type's, not
  # "the theme folder cannot be read".
  test "a type's stylesheet that is gone is named as that type's: by the glance, by the entry, and by the watch, which waits for it" do
    Dir.mktmpdir("root") do |root|
      sheet = Pathname(root).join("gem/album.css")
      blocks = [ ThemeCss::Block.new(stylesheet: sheet, source: nil, type: "gallery/album") ]

      assert_equal [ ThemeCss::UNREADABLE, Errno::ENOENT, "gallery/album" ], ThemeCss.sources_glance(ThemeFolder.new(nil), root: ROOT, blocks: blocks)
      error = assert_raises(ThemeCss::MissingStylesheet) { ThemeCss.entry(ThemeFolder.new(nil), root: ROOT, blocks: blocks) }
      assert_includes error.message, "gallery/album"
      assert_includes error.message, sheet.to_s

      script = File.join(root, "tailwind")
      File.write(script, "#!/bin/sh\nexit 0\n")
      File.chmod(0o755, script)
      said = []
      watch = Thread.new { ThemeCss.watch(ThemeFolder.new(nil), root: root, executable: script, blocks: blocks, every: 0.05, log: ->(line) { said << line }) }
      begin
        await { said.any? }
        sleep 0.3 # sleep: six turns of the watch with the stylesheet gone
        assert watch.alive?
        assert_equal 1, said.size, said.inspect
        assert_includes said.first, "theme_css:watch: the stylesheet of the block type gallery/album cannot be read (Errno::ENOENT)"
        assert_not_includes said.first, "theme folder"

        sheet.dirname.mkpath
        sheet.write("")
        await { !watch.alive? }
        assert_not watch.alive?, "the watch builds once the stylesheet is back"
      ensure
        watch.kill
        watch.join
      end
    end
  end

  test "a stylesheet the entry imports is watched: a change to it is a change of the sources" do
    Dir.mktmpdir("gem") do |dir|
      sheet = Pathname(dir).join("album.css")
      sheet.write("a {}")
      blocks = [ ThemeCss::Block.new(stylesheet: sheet, source: Pathname(dir)) ]
      before = ThemeCss.sources_glance(ThemeFolder.new(nil), root: ROOT, blocks: blocks)
      sheet.write("a { color: red; }")

      assert_not_equal before, ThemeCss.sources_glance(ThemeFolder.new(nil), root: ROOT, blocks: blocks)
    end
  end

  # The scripts too: a utility a controller adds (`classList.add("hidden")`)
  # and no template writes would otherwise be built for nobody, in silence.
  test "with a theme the entry imports the default first, then the theme's stylesheet, and scans the theme's templates and scripts" do
    assert_equal <<~CSS, ThemeCss.entry(ThemeFolder.new(PLAIN), root: ROOT)
      @import "../../app/assets/tailwind/themes/default/theme.css";
      @import "../../test/fixtures/themes/plain/assets/stylesheets/theme.css";
      @source "../../app/assets/tailwind/themes/default";
      @source "../../test/fixtures/themes/plain/assets/stylesheets";
      @source "../../test/fixtures/themes/plain/views";
      @source "../../test/fixtures/themes/plain/components";
      @source "../../test/fixtures/themes/plain/javascript";
    CSS
  end

  test "a theme outside the application is named by a relative path that leads back to it" do
    with_theme_copy do |dir|
      entry = ThemeCss.entry(ThemeFolder.new(dir), root: ROOT)
      paths = entry.scan(/"([^"]+)"/).flatten

      assert paths.all? { |path| path.start_with?("../") }, "every path is relative to the entry file: #{paths.inspect}"
      resolved = paths.map { |path| ROOT.join("tmp/theme", path).cleanpath }
      assert_includes resolved, dir.realpath.join("assets/stylesheets/theme.css")
      assert_includes resolved, dir.realpath.join("views")
      assert_includes resolved, dir.realpath.join("components")
    end
  end

  # Tailwind's watcher reports a changed file by its real path and compares
  # it with the path the entry names, so the entry names the real one.
  test "a theme reached through a link is named by where it really is" do
    with_theme_copy do |dir|
      Dir.mktmpdir("link") do |elsewhere|
        link = File.join(elsewhere, "theme")
        File.symlink(dir, link)
        entry = ThemeCss.entry(ThemeFolder.new(link), root: ROOT)
        resolved = entry.scan(/"([^"]+)"/).flatten.map { |path| ROOT.join("tmp/theme", path).cleanpath.to_s }

        assert_includes resolved, dir.realpath.join("views").to_s
        assert_empty resolved.grep(/#{Regexp.escape(File.basename(elsewhere))}/), "no line names the link"
      end
    end
  end

  # Tailwind's watcher watches the entry's own folder and the folders its
  # `@source` lines name, and not the folder of a file the entry imports: so
  # every folder a stylesheet is imported from is a `@source` line too, or
  # `theme_css:watch` builds a changed tokens.css or theme.css never.
  test "every folder a stylesheet is imported from is watched: it is a source too" do
    [ ThemeFolder.new(nil), ThemeFolder.new(PLAIN) ].each do |folder|
      entry = ThemeCss.entry(folder, root: ROOT)
      imported = entry.scan(/@import "([^"]+)"/).flatten.map { |path| File.dirname(path) }
      sources = entry.scan(/@source "([^"]+)"/).flatten

      assert_not_empty imported
      assert_empty imported - sources, "imported from a folder the watch does not watch: #{(imported - sources).inspect}"
    end
  end

  test "a theme with no stylesheet and no components brings only what it has" do
    Dir.mktmpdir("theme") do |dir|
      FileUtils.mkdir_p(File.join(dir, "views/theme"))
      entry = ThemeCss.entry(ThemeFolder.new(dir), root: ROOT)

      assert_equal 3, entry.lines.size
      assert_match(/\A@import ".*themes\/default\/theme\.css";\n@source ".*themes\/default";\n@source ".*\/views";\n\z/, entry)
    end
  end

  test "the entry is written under tmp/theme, and the command builds theme.css from it" do
    Dir.mktmpdir("root") do |root|
      path = ThemeCss.write_entry(ThemeFolder.new(nil), root: root)

      assert_equal Pathname(root).join("tmp/theme/entry.css"), path
      assert_equal ThemeCss.entry(ThemeFolder.new(nil), root: root), path.read
      assert_equal [ "tailwindcss", "-i", File.join(root, "tmp/theme/entry.css"), "-o", File.join(root, "app/assets/builds/theme.css"), "--minify" ],
        ThemeCss.command(root: root, executable: "tailwindcss")
    end
  end

  test "the build's stamp is the theme's fingerprint, and a folder is built when the stamp is its own" do
    Dir.mktmpdir("root") do |root|
      plain = ThemeFolder.new(PLAIN)
      default = ThemeFolder.new(nil)

      assert_nil ThemeFolder.stamp(root)
      assert_not plain.built?(root)
      assert_not default.built?(root), "no stamp is no build, for the default theme too"

      ThemeCss.stamp!(plain, root: root)
      assert_equal plain.fingerprint, ThemeFolder.stamp(root)
      assert plain.built?(root)
      assert_not default.built?(root)

      ThemeCss.stamp!(default, root: root)
      assert_equal "default", ThemeFolder.stamp(root)
      assert default.built?(root)
      assert_not plain.built?(root)
    end
  end

  test "the refusal says which way round it is and how to build" do
    Dir.mktmpdir("root") do |root|
      ThemeCss.stamp!(ThemeFolder.new(nil), root: root)

      themed = ThemeFolder.not_built_message(ThemeFolder.new(PLAIN), root)
      assert_includes themed, "the stylesheet was built for another theme: run assets:precompile with THEME_PATH set"
      assert_includes themed, "SECRET_KEY_BASE_DUMMY=1 ./bin/rails assets:precompile"

      ThemeCss.stamp!(ThemeFolder.new(PLAIN), root: root)
      assert_includes ThemeFolder.not_built_message(ThemeFolder.new(nil), root),
        "the stylesheet was built for another theme: run assets:precompile without THEME_PATH"
    end
  end

  # No stamp is no build (a build that failed takes it away, an image whose
  # last stage left app/assets/builds behind has none): nothing "was built
  # for another theme" then.
  test "with no stamp the refusal says the stylesheet was not built, for a theme and for none, and how to build" do
    Dir.mktmpdir("root") do |root|
      themed = ThemeFolder.not_built_message(ThemeFolder.new(PLAIN), root)
      assert_equal "THEME_PATH: the public stylesheet was not built, or its build failed: there is no stamp of a build " \
        "(app/assets/builds/.theme.stamp). Run assets:precompile with THEME_PATH set " \
        "(SECRET_KEY_BASE_DUMMY=1 ./bin/rails assets:precompile) when the image is built, and keep app/assets/builds in the image.", themed

      default = ThemeFolder.not_built_message(ThemeFolder.new(nil), root)
      assert_includes default, "Run assets:precompile without THEME_PATH"
      assert_no_match(/another theme/, themed + default)
    end
  end

  # The stamp is never served: it is a dot file, which Propshaft leaves out
  # of its load path (`Propshaft::LoadPath#without_dotfiles`), so it is no
  # asset, is not copied to public/assets and is not in the manifest, and
  # System status' eight characters are all anyone is shown of it.
  test "the stamp is a dot file beside the stylesheet, and no asset: not found, not listed, not served" do
    assert_equal "app/assets/builds/.theme.stamp", ThemeFolder::STAMP
    assert Rails.root.join(ThemeFolder::STAMP).file?, "bin/rails tailwindcss:build stamps the stylesheet the tests read"

    load_path = Rails.application.assets.load_path
    assert load_path.find("theme.css"), "the stylesheet beside it is an asset"
    assert_empty load_path.assets.map { |asset| asset.logical_path.to_s }.grep(/stamp/)
    assert_empty load_path.manifest.to_json.scan(/[^"]*stamp[^"]*/)
    assert_not Rails.root.join("app/assets/builds/theme.stamp").exist?, "a stamp under the old name would be served"
  end

  # `ThemeCss.build` is the build both tasks run (lib/tasks/theme_css.rake):
  # the stamp is written AFTER the executable succeeded and taken away
  # before it starts, so a stamp never vouches for a build that failed.
  test "a build stamps after the executable succeeded; a failed one leaves no stamp, an earlier one's included" do
    Dir.mktmpdir("root") do |root|
      plain = ThemeFolder.new(PLAIN)

      ThemeCss.build(plain, root: root, executable: "true")
      assert_equal plain.fingerprint, ThemeFolder.stamp(root)
      assert_equal ThemeCss.entry(plain, root: root), Pathname(root).join(ThemeCss::ENTRY).read

      assert_raises(RuntimeError) { ThemeCss.build(plain, root: root, executable: "false") }
      assert_nil ThemeFolder.stamp(root)
    end
  end

  test "the stamp is the fingerprint read before the build: a file changed while it ran is not vouched for" do
    Dir.mktmpdir("root") do |root|
      with_theme_copy do |dir|
        folder = ThemeFolder.new(dir)
        before = folder.fingerprint
        script = File.join(root, "tailwind")
        File.write(script, "#!/bin/sh\necho changed >> #{dir.join("assets/stylesheets/theme.css")}\n")
        File.chmod(0o755, script)

        ThemeCss.build(folder, root: root, executable: script)

        assert_equal before, ThemeFolder.stamp(root)
        assert_not folder.built?(root)
      end
    end
  end

  # The watch's half (lib/tasks/theme_css.rake). Tailwind's watcher builds
  # on a change by itself, but nobody hears whether it succeeded, so the
  # keeper builds once itself (`build`) and stamps what it built.
  test "while it is kept stamped, a changed theme is built and stamped with its new fingerprint; the default theme needs no keeping" do
    Dir.mktmpdir("root") do |root|
      assert_nil ThemeCss.keep_stamped(ThemeFolder.new(nil), root: root, build: -> { flunk "nothing to build" })

      with_theme_copy do |dir|
        folder = ThemeFolder.new(dir)
        ThemeCss.stamp!(folder, root: root)
        before = folder.fingerprint
        builds = 0

        keeping(folder, root: root, build: -> { builds += 1 }) do |keeper|
          let_it_ask(keeper)
          assert_equal 0, builds, "nothing changed, nothing is built"

          change(dir, ".changed { color: red; }\n")
          assert_not_equal before, folder.fingerprint
          await { folder.built?(root) }

          assert_equal folder.fingerprint, ThemeFolder.stamp(root)
          assert_equal 1, builds

          # A stamp another build wrote since is that build's, and stays.
          ThemeCss.stamp!(ThemeFolder.new(nil), root: root)
          let_it_ask(keeper)
          change(dir, ".changed { color: blue; }\n")
          let_it_ask(keeper)
          assert_equal "default", ThemeFolder.stamp(root)
          assert_equal 1, builds

          # Until somebody builds for the theme again (bin/rails
          # tailwindcss:build with THEME_PATH set): that stamp is the
          # folder's, the keeper takes it for its own and goes on keeping.
          ThemeCss.stamp!(folder, root: root)
          let_it_ask(keeper)
          change(dir, ".changed { color: green; }\n")
          await { folder.built?(root) }
          assert_equal folder.fingerprint, ThemeFolder.stamp(root)
          assert_equal 2, builds
          assert keeper.alive?
        end
      end
    end
  end

  # THE STAMP A TURN REMEMBERS IS THE ONE IT JUDGED. A turn reads the stamp
  # at its top and decides by that reading whose it is. It then remembered
  # a SECOND reading as "seen", so a stamp another build wrote while the
  # turn hashed the folder was remembered without ever having been judged:
  # no later turn looked at it again, the keeper never took it for its own,
  # and from then on no change of the theme was built or stamped (the first
  # CI run of the branch: the stamp stayed the one the test had written,
  # and the wait for the keeper's ran out). Here the other build stamps
  # from inside the keeper's own reading of the fingerprint, which is the
  # middle of a turn every time.
  test "a stamp another build writes in the middle of a keeper's turn is judged at the next turn, and the theme is kept from there" do
    Dir.mktmpdir("root") do |root|
      with_theme_copy do |dir|
        folder = ThemeFolder.new(dir)
        ThemeCss.stamp!(folder, root: root)
        before = folder.fingerprint
        test = Thread.current
        builds = 0
        stamped_meanwhile = false
        real_fingerprint = folder.method(:fingerprint)
        folder.define_singleton_method(:fingerprint) do
          real_fingerprint.call.tap do |value|
            # The keeper's reading of the CHANGED folder, once: a build for
            # the theme (bin/rails tailwindcss:build with THEME_PATH set)
            # ends at this moment and stamps.
            if Thread.current != test && value != before && !stamped_meanwhile
              ThemeCss.stamp!(self, root: root, fingerprint: value)
              stamped_meanwhile = true
            end
          end
        end

        keeping(folder, root: root, build: -> { builds += 1 }) do |keeper|
          # Somebody else's stamp first, so the turn's own reading is not
          # the keeper's and it builds nothing in that turn.
          ThemeCss.stamp!(ThemeFolder.new(nil), root: root)
          change(dir, ".changed { color: blue; }\n")
          await { stamped_meanwhile }
          await { ThemeFolder.stamp(root) == folder.fingerprint }
          let_it_ask(keeper)
          assert_equal 0, builds, "the stylesheet is the other build's, and it is the folder's: nothing to build"

          change(dir, ".changed { color: green; }\n")
          await { builds.positive? && folder.built?(root) }

          assert_equal folder.fingerprint, ThemeFolder.stamp(root), "the keeper took the other build's stamp for its own and keeps it"
          assert_equal 1, builds
        end
      end
    end
  end

  # Two containers that share app/assets/builds (a compose file's `css` and
  # `web` services over one mount) are each pid 1 with a main thread of the
  # same id: a file beside the stamp named for the two was ONE file, and
  # one build renamed the other's half-written stamp into place. So the
  # name is random per write, and it is never left behind.
  test "the file a stamp is written to beside it has a name of its own each time, a dot file there, and is gone afterwards, also when the write fails" do
    Dir.mktmpdir("root") do |root|
      folder = ThemeFolder.new(PLAIN)
      builds = File.join(root, File.dirname(ThemeFolder::STAMP))
      rename = File.method(:rename)
      beside = []
      with_singleton_override(File, :rename, ->(from, to) { beside << from.to_s; rename.call(from, to) }) do
        3.times { ThemeCss.stamp!(folder, root: root) }
      end

      assert_equal 3, beside.uniq.size, "one process and one thread, three names: #{beside.inspect}"
      beside.each do |file|
        assert_equal builds, File.dirname(file), "beside the stamp, so the rename is one step on one filesystem"
        assert_match(/\A\.theme\.stamp\.\h{16}\z/, File.basename(file), "a dot file: anything else there is an asset")
      end
      assert_equal [ ".theme.stamp" ], Dir.children(builds)

      # A write that fails at its last step (here: the stamp's own name is
      # taken by a folder that is not empty) raises and leaves nothing.
      FileUtils.rm_f(File.join(root, ThemeFolder::STAMP))
      FileUtils.mkdir_p(File.join(root, ThemeFolder::STAMP, "taken"))
      assert_raises(SystemCallError) { ThemeCss.stamp!(folder, root: root) }
      assert_equal [ ".theme.stamp" ], Dir.children(builds)
      assert_equal [ "taken" ], Dir.children(File.join(root, ThemeFolder::STAMP))
    end
  end

  # No reader meets half a stamp: it is written beside and renamed into
  # place. A plain write empties the file first, and whoever read it then
  # (the keeper, System status, a boot) read an empty stamp, which is
  # neither "no build" nor anybody's fingerprint.
  test "a stamp is put in place whole: a reader never meets an empty one, and nothing is left beside it" do
    Dir.mktmpdir("root") do |root|
      folder = ThemeFolder.new(PLAIN)
      ThemeCss.stamp!(folder, root: root)
      read = []
      reader = Thread.new { loop { read << ThemeFolder.stamp(root) } }
      begin
        200.times { |turn| ThemeCss.stamp!(folder, root: root, fingerprint: turn.even? ? "default" : folder.fingerprint) }
        await { read.size > 200 }
      ensure
        reader.kill
        reader.join
      end

      assert_equal [ "default", folder.fingerprint ].sort, read.uniq.sort
      assert_equal [ File.basename(ThemeFolder::STAMP) ], Dir.children(File.join(root, File.dirname(ThemeFolder::STAMP)))
    end
  end

  test "a build that fails while the theme is kept takes the stamp away, and the next change that builds puts it back" do
    Dir.mktmpdir("root") do |root|
      with_theme_copy do |dir|
        folder = ThemeFolder.new(dir)
        ThemeCss.stamp!(folder, root: root)
        succeeds = false

        keeping(folder, root: root, build: -> { succeeds }) do
          dir.join("assets/stylesheets/theme.css").write(".broken {\n")
          await { ThemeFolder.stamp(root).nil? }
          assert_nil ThemeFolder.stamp(root)

          succeeds = true
          dir.join("assets/stylesheets/theme.css").write(".mended { color: red; }\n")
          await { folder.built?(root) }
          assert_equal folder.fingerprint, ThemeFolder.stamp(root)
        end
      end
    end
  end

  # A theme that gains its stylesheet or its components folder while the
  # watch runs is in no line of the entry the watch started with.
  test "a theme that gains a folder while it is kept gets its entry written again before the build" do
    Dir.mktmpdir("root") do |root|
      with_theme_copy do |dir|
        FileUtils.rm_r(dir.join("components"))
        folder = ThemeFolder.new(dir)
        ThemeCss.write_entry(folder, root: root)
        ThemeCss.stamp!(folder, root: root)
        entry = Pathname(root).join(ThemeCss::ENTRY)
        assert_no_match(/components/, entry.read)
        at_build = nil

        keeping(folder, root: root, build: -> { at_build = entry.read }) do
          dir.join("components/blocks").mkpath
          dir.join("components/blocks/rich_text_component.html.erb").write("<div></div>\n")
          await { folder.built?(root) }

          assert_match(/@source ".*\/components";/, at_build)
        end
      end
    end
  end

  # The folder is hashed only when a glance at it (names, sizes, times) says
  # something changed: a theme with large images costs a listing a second.
  test "a kept theme is listed every turn and hashed only when the listing changed" do
    Dir.mktmpdir("root") do |root|
      with_theme_copy do |dir|
        folder = ThemeFolder.new(dir)
        ThemeCss.stamp!(folder, root: root)
        hashed = 0
        glanced = 0
        real_fingerprint = folder.method(:fingerprint)
        real_glance = folder.method(:glance)
        folder.define_singleton_method(:fingerprint) { hashed += 1; real_fingerprint.call }
        folder.define_singleton_method(:glance) { glanced += 1; real_glance.call }

        keeping(folder, root: root, build: -> { true }) do |keeper|
          let_it_ask(keeper)
          assert_operator glanced, :>=, 3, "once when it started and once in each of the two turns it has ended since"
          assert_equal 0, hashed

          # Put in place in ONE step (written beside, then renamed): a plain
          # write empties the file first, and a keeper that glances between
          # the two sees two changes and hashes twice, rightly (seen once in
          # sixteen runs).
          Pathname(root).join("mark.svg").write("<svg xmlns=\"http://www.w3.org/2000/svg\"/>\n")
          File.rename(Pathname(root).join("mark.svg"), dir.join("assets/images/plain-mark.svg"))
          await { ThemeFolder.stamp(root) == real_fingerprint.call }
          let_it_ask(keeper)
          assert_equal 1, hashed
        end
      end
    end
  end

  # The stamp written is the fingerprint the keeper READ, not one read a
  # second time: the folder can change between the two (a checkout, a
  # "save all"), and a keeper that remembered one value and wrote another
  # took its own stamp for somebody else's from then on and never wrote
  # again.
  test "the keeper stamps the fingerprint it read, and so still knows its own stamp at the next change" do
    Dir.mktmpdir("root") do |root|
      with_theme_copy do |dir|
        folder = ThemeFolder.new(dir)
        ThemeCss.stamp!(folder, root: root)
        answers = %w[first second third fourth]
        asked = 0
        folder.define_singleton_method(:fingerprint) { answers.fetch(asked).tap { asked += 1 } }

        keeping(folder, root: root, build: -> { true }) do
          change(dir, ".one { color: red; }\n")
          await { asked >= 1 && !ThemeFolder.stamp(root).match?(/\A\h{64}\z/) }
          assert_equal "first", ThemeFolder.stamp(root), "the value read, not a second reading"
          assert_equal 1, asked

          change(dir, ".two { color: blue; } /* longer */\n")
          await { ThemeFolder.stamp(root) == "second" }
          assert_equal "second", ThemeFolder.stamp(root), "the keeper still takes the stamp for its own"
        end
      end
    end
  end

  test "an error of any kind in a turn is said once, without a path, and the keeper goes on" do
    Dir.mktmpdir("root") do |root|
      with_theme_copy do |dir|
        folder = ThemeFolder.new(dir)
        ThemeCss.stamp!(folder, root: root)
        said = []
        raises = true
        build = -> { raises ? raise(IOError, "closed stream #{dir}") : true }

        keeping(folder, root: root, build: build, log: ->(line) { said << line }) do |keeper|
          dir.join("assets/stylesheets/theme.css").write(".one { color: red; }\n")
          await { said.any? }
          let_it_ask(keeper)
          assert keeper.alive?
          assert_equal [ "theme_css:watch: the stylesheet's stamp could not be kept (IOError); it will be tried again" ], said

          raises = false
          dir.join("assets/stylesheets/theme.css").write(".two { color: blue; } /* longer */\n")
          await { folder.built?(root) }
          assert_equal folder.fingerprint, ThemeFolder.stamp(root)
          assert_equal 1, said.size
        end
      end
    end
  end

  # R2 of the re-review. `theme_css:watch` is one of the three processes of
  # bin/dev, and Foreman stops them all when one ends. Its first build
  # raised when the stylesheet did not build (a half-written `@import`), so
  # a person whose theme had a CSS error could not start the server at all.
  # And Tailwind's own watcher is no help there: started on an entry that
  # does not build, it prints the error and EXITS (seen with 4.3.3; one
  # that is running when the stylesheet breaks stays). So the watch says
  # that the build failed and waits for a file to change.
  #
  # The stand-in for the executable fails while the theme's stylesheet holds
  # the word "broken", and as the watcher (`-w`) notes that it was started
  # and ends well at once.
  # The theme's stylesheet mended in one step, as an editor's save by rename
  # is. A write in place first empties the file, and a watch's poll that saw
  # it empty would build it (nothing "broken" in it), stamp that state and
  # end. The new copy is written in `root`, outside the theme, so no poll
  # counts it before the rename.
  def mend(stylesheet, root)
    File.write(File.join(root, "theme.css"), ".mended { color: red; }\n")
    File.rename(File.join(root, "theme.css"), stylesheet)
  end

  test "the watch goes on when the stylesheet does not build: it says so, and builds, stamps and watches once the file is mended" do
    Dir.mktmpdir("root") do |root|
      with_theme_copy do |dir|
        stylesheet = dir.join("assets/stylesheets/theme.css")
        stylesheet.write("broken\n")
        script = File.join(root, "tailwind")
        File.write(script, <<~SH)
          #!/bin/sh
          if grep -q broken "#{stylesheet}"; then exit 1; fi
          for last; do :; done
          if [ "$last" = "-w" ]; then echo watching >> "#{root}/calls"; else echo built >> "#{root}/calls"; fi
        SH
        File.chmod(0o755, script)
        folder = ThemeFolder.new(dir)
        said = []
        calls = -> { File.exist?("#{root}/calls") ? File.readlines("#{root}/calls", chomp: true) : [] }

        before = Thread.list.select(&:alive?)
        watch = Thread.new { ThemeCss.watch(folder, root: root, executable: script, every: 0.01, log: ->(line) { said << line }) }
        begin
          await { said.any? }
          assert_equal [ "theme_css:watch: the public stylesheet did not build; what Tailwind said of it is above. The watch goes on, " \
                         "and builds again when a file of the theme or of the default theme's styles changes." ], said
          assert watch.alive?, "the watch did not end with the failed build"
          assert_nil ThemeFolder.stamp(root), "a build that failed vouches for nothing"
          assert_empty calls.call

          mend(stylesheet, root)
          await { !watch.alive? }

          assert_includes calls.call, "built"
          assert_includes calls.call, "watching", "the watcher is started once the stylesheet builds"
          await { (Thread.list.select(&:alive?) - before).empty? }
          assert_empty Thread.list.select(&:alive?) - before, "the stamp's keeper ends with the watch"
          assert_equal folder.fingerprint, ThemeFolder.stamp(root)
          assert_equal 1, said.size, "said once for one failure"
        ensure
          watch.kill
          watch.join
        end
      end
    end
  end

  # The wait between two tries compared one look at the folder with the
  # next, and a folder that cannot be listed gave a look that is never the
  # last one's (it held the time). So with the stylesheet broken AND the
  # folder gone (renamed, deleted, a file made unreadable) the loop never
  # slept: thousands of rounds and lines a second under bin/dev.
  test "while the theme folder cannot be listed the watch waits a turn at a time and says so once, and goes on when the folder is back" do
    Dir.mktmpdir("root") do |root|
      with_theme_copy do |dir|
        stylesheet = dir.join("assets/stylesheets/theme.css")
        stylesheet.write("broken\n")
        script = File.join(root, "tailwind")
        File.write(script, <<~SH)
          #!/bin/sh
          echo run >> "#{root}/runs"
          if grep -q broken "#{stylesheet}"; then exit 1; fi
        SH
        File.chmod(0o755, script)
        folder = ThemeFolder.new(dir)
        away = "#{dir}-away"
        said = []
        runs = -> { File.exist?("#{root}/runs") ? File.readlines("#{root}/runs").size : 0 }

        watch = Thread.new { ThemeCss.watch(folder, root: root, executable: script, every: 0.05, log: ->(line) { said << line }) }
        begin
          await { said.any? }
          File.rename(dir.to_s, away)
          sleep 0.6 # twelve turns of the watch with the folder gone

          assert watch.alive?
          assert_equal [ "did not build", "cannot be read" ], said.map { |line| line[/did not build|cannot be read/] }, said.inspect
          assert_includes said.last, "theme_css:watch: the theme folder cannot be read (Errno::ENOENT). The watch goes on, and looks again"
          assert_operator runs.call, :<=, 2, "the executable is not started for a folder that is not there"

          File.rename(away, dir.to_s)
          mend(stylesheet, root)
          await { !watch.alive? }

          assert_equal folder.fingerprint, ThemeFolder.stamp(root)
          assert_equal 2, said.size, said.inspect
        ensure
          File.rename(away, dir.to_s) if File.directory?(away)
          watch.kill
          watch.join
        end
      end
    end
  end

  private
    def keeping(folder, root:, build:, **options)
      keeper = ThemeCss.keep_stamped(folder, root: root, build: build, every: 0.01, **options)
      yield keeper
    ensure
      keeper&.kill
      keeper&.join
    end

    # The theme's stylesheet with other content, in ONE step (written
    # beside, then renamed): a plain write empties the file first, and a
    # keeper that looks between the two sees two changes and builds twice,
    # rightly. A test that counts builds makes one change.
    def change(dir, css)
      Dir.mktmpdir("change") do |beside|
        File.write(File.join(beside, "theme.css"), css)
        File.rename(File.join(beside, "theme.css"), dir.join("assets/stylesheets/theme.css"))
      end
    end

    def await
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 5
      sleep 0.01 until yield || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
    end

    # Until the keeper has ended TWO turns since this was called: the one it
    # may have been in the middle of (its reading of the stamp can be older
    # than what the test did just before) and a whole one after it. So what
    # the test did has been looked at, or nothing would ever be. A turn, not
    # a time: this was a third of a second of sleeping, and a keeper that
    # had not had its turn by then (a starved runner) failed the test with
    # the signature of the defect it guards. The limit is for a keeper that
    # is dead or stuck, and then the test fails here and says so.
    def let_it_ask(keeper)
      turns = -> { keeper.thread_variable_get(:turns).to_i }
      asked = turns.call
      deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 30
      until turns.call >= asked + 2
        flunk "the keeper ended no two turns in 30 seconds (alive: #{keeper.alive?})" if !keeper.alive? || Process.clock_gettime(Process::CLOCK_MONOTONIC) > deadline
        sleep 0.01
      end
    end
end
