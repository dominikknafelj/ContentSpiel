require "test_helper"
require "tmpdir"

load Rails.root.join("bin/test-seconds").to_s

# `bin/test-seconds RUN_ID` measures the shard tables again from a green run's
# logs (`gh run view --log`): each `-v` line is a test's class, name and
# seconds, led by its job's name, and a class finds its file. A line of the
# other suite's jobs, a line that is no test's, and a class no file declares
# must not reach a table.
class TestSecondsTest < ActiveSupport::TestCase
  def with_suites
    Dir.mktmpdir do |root|
      FileUtils.mkdir_p(File.join(root, "test/system/admin"))
      FileUtils.mkdir_p(File.join(root, "test/models"))
      File.write(File.join(root, "test/system/admin/viewer_test.rb"), "class Admin::ViewerSystemTest < X\nend\n")
      File.write(File.join(root, "test/models/page_test.rb"), "class PageTest < X\nend\nclass PageOtherTest < X\nend\n")
      yield root
    end
  end

  LOG = [
    "system-test-shard (3)\tRun System Tests\t2026-11-29T21:09:24.3Z Admin::ViewerSystemTest#test_a_slow_picture_shows_Loading_after_400_ms = 4.57 s = .\n",
    "system-test-shard (0)\tRun System Tests\t2026-11-29T21:09:25.3Z Admin::ViewerSystemTest#test_one_=_two = 1.03 s = F\n",
    "system-test-shard (0)\tRun System Tests\t2026-11-29T21:09:25.4Z Gone::SystemTest#test_x = 9.00 s = .\n",
    "test-shard (1)\tRun tests\t2026-11-29T21:17:03.3Z PageTest#test_a_slug = 0.25 s = .\n",
    "test-shard (1)\tRun tests\t2026-11-29T21:17:03.4Z PageOtherTest#test_b = 0.50 s = E\n",
    "test-shard (1)\tRun tests\t2026-11-29T21:17:03.5Z Finished in 576.12s, 10.07 runs/s\n"
  ].freeze

  test "each suite sums its own jobs' test seconds by file, and names a class no file declares" do
    with_suites do |root|
      assert_equal [ { "test/system/admin/viewer_test.rb" => 5.6 }, 2, [ "Gone::SystemTest" ] ], TestSeconds.measure("system", LOG, root)
      assert_equal [ { "test/models/page_test.rb" => 0.8 }, 2, [] ], TestSeconds.measure("unit", LOG, root)
    end
  end

  test "the table is its header with the run, then one line per file that bin/test-shard reads back" do
    with_suites do |root|
      text = TestSeconds.table("unit", { "test/models/page_test.rb" => 0.8 }, run: "123", date: "2026-11-30", tests: 2)
      assert_match(/measured on 2026-11-30 from the run of actions\n# 123, 2 tests/, text)
      File.write(File.join(root, "test/unit_test_seconds.yml"), text)
      assert_equal({ "test/models/page_test.rb" => 0.8 }, TestShard.measured("unit", root))
    end
  end
end
