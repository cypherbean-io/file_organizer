# frozen_string_literal: true

require_relative "helper"

# What is done around the question to Windows, with Windows itself played by
# the test. tests/test_trash.rb asks the real one.
class TestTrashWindows < Minitest::Test
  include OrganizerTest

  Windows = FileOrganizer::Trash::Windows
  Unavailable = FileOrganizer::Trash::Unavailable
  Failed = FileOrganizer::Trash::Failed

  def setup
    super
    @file = write("notes.txt", "keep me\n")
    @bin = mkdir("bin")
  end

  # Stays at work without end if it is +stuck+.
  Program = Struct.new(:windows, :stuck) do
    def ask(question)
      windows.call(question)
    end

    def at_work?
      stuck
    end

    def waiting?
      false
    end
  end

  # Moves the file to the Recycle Bin with +windows+ answering in the place of
  # Windows.
  def put(windows, file: @file, stuck: false)
    asking(-> { Program.new(windows, stuck) }) { ask_windows(file) }
  end

  def asking(program, &block)
    with_constant(Windows, :POWERSHELL, FileOrganizer::Trash::Standby.new(&program), &block)
  end

  def ask_windows(file)
    FileOrganizer::Trash.stub(:system, Windows) { FileOrganizer::Trash.put(file) }
  end

  def recycled
    location = File.join(@bin, "$R1.txt")
    File.rename(@file, location)
    { "location" => location.tr("/", "\\") }
  end

  def assert_untouched
    assert_equal %w[bin notes.txt], Dir.children(@dir).sort
    assert_equal "keep me\n", File.read(@file)
  end

  def test_a_recycled_file_is_only_in_the_recycle_bin
    location = put(->(_) { recycled })

    assert_equal "keep me\n", File.read(location)
    assert_equal 1, File.stat(location).nlink
    assert_equal ["bin"], Dir.children(@dir)
  end

  # What it does with a file too big for the Recycle Bin.
  def test_a_file_that_windows_deleted_for_good_is_put_back
    deletes = lambda do |_|
      File.unlink(@file)
      { "deleted" => true }
    end

    error = assert_raises(Unavailable) { put(deletes) }
    assert_includes error.message, "would have deleted it"
    assert_untouched
  end

  def test_a_file_that_is_lost_without_an_answer_is_put_back
    vanishes = lambda do |_|
      File.unlink(@file)
      raise Failed, "no answer"
    end

    assert_raises(Failed) { put(vanishes) }
    assert_untouched
  end

  def test_a_file_is_put_back_if_it_is_not_where_windows_says
    invents = lambda do |_|
      File.unlink(@file)
      { "location" => File.join(@bin, "$R1.txt") }
    end

    assert_raises(Failed) { put(invents) }
    assert_untouched
  end

  def test_a_file_that_windows_left_alone_stays_as_it_was
    assert_raises(Unavailable) { put(->(_) { { "unavailable" => "no Recycle Bin" } }) }
    assert_untouched
    assert_equal 1, File.stat(@file).nlink
  end

  # A new file may have come to its place in the meantime.
  def test_putting_a_file_back_replaces_nothing
    replaces = lambda do |_|
      File.unlink(@file)
      write("notes.txt", "newer\n")
      { "deleted" => true }
    end
    error = assert_raises(Failed) { put(replaces) }
    kept = Dir.children(@dir) - %w[bin notes.txt]

    assert_equal "newer\n", File.read(@file)
    assert_equal ["keep me\n"], kept.map { |name| File.read(path(name)) }
    assert_includes error.message, kept.first
  end

  # Some disks do not know second names.
  def test_a_file_without_a_second_name_can_go_too
    File.stub(:link, ->(*) { raise Errno::EINVAL }) { assert_equal "keep me\n", File.read(put(->(_) { recycled })) }
  end

  # It goes by the settings of the Recycle Bin from when it was started, and
  # ends if they have changed since.
  def test_a_powershell_that_is_outdated_is_followed_by_a_new_one
    asked = []
    changed = lambda do |question|
      asked << question
      asked.size == 1 ? { "outdated" => true } : recycled
    end

    assert_equal "keep me\n", File.read(put(changed))
    assert_equal 2, asked.size
    assert_equal(*asked)
  end

  # As when somebody keeps changing them.
  def test_settings_that_change_again_and_again_are_not_waited_for
    asked = 0
    error = assert_raises(Failed) { put(->(_) { (asked += 1) && { "outdated" => true } }) }

    assert_equal 2, asked
    assert_includes error.message, "settings"
    assert_untouched
  end

  # Two at once could both find room for their file where there is only room
  # for one, and Windows would then delete older files.
  def test_only_one_file_at_a_time_is_looked_at_and_moved
    files = Array.new(6) { |i| write("tab#{i}.txt") }
    at_once = most = 0
    busy = lambda do |_|
      most = [most, at_once += 1].max
      sleep 0.02
      at_once -= 1
      { "unavailable" => "full" }
    end
    with_windows(busy) do
      files.map { |file| Thread.new { assert_raises(Unavailable) { FileOrganizer::Trash.put(file) } } }.each(&:join)
    end

    assert_equal 1, most
  end

  def with_windows(windows, &block)
    asking(-> { Program.new(windows) }) { FileOrganizer::Trash.stub(:system, Windows, &block) }
  end

  # Runs the block while the file waits for its turn, with the thread that
  # moves it, and returns what Windows was asked about it.
  def while_it_waits
    write("first.txt")
    first = Queue.new
    go_on = Queue.new
    asked = nil
    windows = lambda do |question|
      next (asked = question) && recycled unless question["path"].end_with?("first.txt")

      first.push(1)
      go_on.pop
      { "unavailable" => "full" }
    end
    with_windows(windows) do
      before = Thread.new { assert_raises(Unavailable) { FileOrganizer::Trash.put(path("first.txt")) } }
      first.pop
      moving = Thread.new { FileOrganizer::Trash.put(@file) }
      sleep 0.3
      yield moving
      go_on.push(1)
      [before, moving].each(&:join)
    end
    File.unlink(path("first.txt"))
    asked
  end

  def test_a_file_that_is_stopped_while_it_waits_is_left_alone
    asked = while_it_waits { |moving| assert moving.kill.join(2), "it goes on waiting" }

    assert_nil asked
    assert_untouched
  end

  def test_a_file_that_grows_while_it_waits_is_looked_at_anew
    asked = while_it_waits { File.write(@file, "x" * 5000) }

    assert_equal 5000, asked["size"]
  end

  def test_a_file_that_is_saved_anew_while_it_waits_goes_as_it_is_then
    while_it_waits { File.rename(write("new.txt", "newer\n"), @file) }

    assert_equal "newer\n", File.read(File.join(@bin, "$R1.txt"))
    assert_equal ["bin"], Dir.children(@dir)
  end

  def test_the_turn_passes_on_from_whoever_is_stopped
    started = Queue.new
    waits = ->(_) { Thread.handle_interrupt(Object => :immediate) { started.push(1) && sleep } }
    with_windows(waits) do
      moving = Thread.new { FileOrganizer::Trash.put(@file) }
      started.pop
      moving.kill.join
    end

    assert_untouched
    assert_equal "keep me\n", File.read(Thread.new { put(->(_) { recycled }) }.join(2).value)
  end

  # How much is in the Recycle Bin already is for Windows to say.
  def test_windows_is_told_how_big_the_file_is
    asked = nil
    put(->(question) { (asked = question) && recycled })

    assert_equal 8, asked["size"]
  end

  # What Ruby does on Windows, where the protection belongs to the file and
  # not to one of its names: it is taken off to drop a name.
  def dropping_a_name_takes_the_protection_off(&block)
    unlink = File.method(:unlink)
    File.stub(:unlink, ->(name) { File.chmod(0o644, name) && unlink.call(name) }, &block)
  end

  def test_a_read_only_file_is_still_read_only_in_the_recycle_bin
    File.chmod(0o444, @file)
    location = dropping_a_name_takes_the_protection_off { put(->(_) { recycled }) }

    assert_equal 0, File.stat(location).mode & 0o222
  end

  def test_a_read_only_file_that_stays_is_still_read_only
    File.chmod(0o444, @file)
    unlink = File.method(:unlink)
    deletes = lambda do |_|
      unlink.call(@file)
      { "deleted" => true }
    end

    [->(_) { { "unavailable" => "switched off" } }, deletes].each do |windows|
      dropping_a_name_takes_the_protection_off { assert_raises(Unavailable) { put(windows) } }
      assert_equal 0, File.stat(@file).mode & 0o222
    end
    assert_untouched
  end

  # Then nothing may be done that relies on it having ended.
  def test_the_second_name_stays_while_windows_may_still_be_at_work
    assert_raises(Failed) { put(->(_) { raise Failed, "stopped" }, stuck: true) }
    File.unlink(@file)

    kept = Dir.children(@dir) - ["bin"]
    assert_equal ["keep me\n"], kept.map { |name| File.read(path(name)) }
  end

  # With a real program, which takes its time to delete the file.
  def test_a_file_survives_being_interrupted_at_any_time
    slow = "file = JSON.parse($stdin.gets)['path'].tr(92.chr, '/'); sleep 0.6; File.unlink(file); puts JSON.generate(deleted: true)"
    program = -> { FileOrganizer::Trash::LastingProgram.new(RbConfig.ruby, "-rjson", "-e", slow) }
    [0.0, 0.2, 0.5, 0.7].each do |wait|
      asking(program) do
        moving = Thread.new { ask_windows(@file) }
        moving.report_on_exception = false
        sleep wait
        moving.kill
        moving.join
      rescue Unavailable
        nil
      end
      sleep 0.7

      assert_untouched
    end
  end

  # The same, once the program has been at it for a while.
  def test_a_later_one_of_several_files_survives_being_interrupted
    code = <<~RUBY
      $stdin.each_line do |line|
        file = JSON.parse(line)["path"].tr(92.chr, "/")
        sleep 0.4 if file.end_with?("notes.txt")
        File.unlink(file)
        puts JSON.generate(deleted: true, number: JSON.parse(line)["number"], more: true)
        $stdout.flush
      end
    RUBY
    program = -> { FileOrganizer::Trash::LastingProgram.new(RbConfig.ruby, "-rjson", "-e", code) }
    [0.0, 0.2, 0.4].each do |wait|
      asking(program) do
        moving = Thread.new do
          assert_raises(Unavailable) { ask_windows(write("first.txt")) }
          File.unlink(path("first.txt"))
          ask_windows(@file)
        end
        moving.report_on_exception = false
        sleep 0.05 while moving.alive? && Dir.children(@dir).none?("first.txt")
        sleep 0.05 while moving.alive? && Dir.children(@dir).include?("first.txt")
        sleep wait
        moving.kill
        moving.join
      rescue Unavailable
        nil
      end
      sleep 0.5

      assert_untouched
    end
  end

  # Or else the second name would be dropped while Windows is still at work.
  def test_an_answer_about_another_file_does_not_cost_this_one
    code = <<~RUBY
      $stdout.sync = true
      $stdin.each_line do |line|
        file, number = JSON.parse(line).values_at("path", "number")
        file = file.tr(92.chr, "/")
        answer = JSON.generate(message: "in use", number: number, more: true)
        puts answer
        next puts(answer) if file.end_with?("first.txt")
        sleep 0.5
        File.unlink(file)
      end
    RUBY
    write("first.txt")
    asking(-> { FileOrganizer::Trash::LastingProgram.new(RbConfig.ruby, "-rjson", "-e", code) }) do
      assert_raises(Failed) { ask_windows(path("first.txt")) }
      sleep 0.2
      assert_raises(Failed) { ask_windows(@file) }
    end
    sleep 0.7
    File.unlink(path("first.txt"))

    assert_untouched
  end

  # Whatever it is doing at that moment, apart from waiting for Windows, it
  # finishes, so that no second name is left behind.
  def test_being_stopped_while_the_second_name_is_made_leaves_nothing_behind
    link = File.method(:link)
    stopped = lambda do |from, to|
      moving = Thread.current
      link.call(from, to)
      Thread.new { moving.kill }.join
    end
    File.stub(:link, stopped) { Thread.new { put(->(_) { recycled }) }.join }

    assert_empty Dir.children(@dir).grep(/keep/)
    assert_equal 1, [@file, File.join(@bin, "$R1.txt")].count { |name| File.exist?(name) }
  end

  # At the moments when the second name is made and dropped, and again while
  # the first Ctrl-C is still being dealt with.
  def test_ctrl_c_leaves_nothing_behind_however_often_it_is_pressed
    [[:link, 1], [:link, 3], [:unlink, 1], [:unlink, 3]].each do |step, times|
      original = File.method(step)
      pressed = lambda do |*names|
        times.times do
          Process.kill(:INT, Process.pid)
          sleep 0.05
        end
        original.call(*names)
      end
      stopped = stopped_by_ctrl_c? do
        File.stub(step, pressed) { put(->(_) { { "unavailable" => "switched off" } }) }
      end

      assert stopped
      assert_untouched
    end
  end

  # Also waits for the presses that come after the first, which would stop the
  # tests themselves. A shell that runs the tests in the background has them
  # ignore Ctrl-C, so that is undone meanwhile.
  def stopped_by_ctrl_c?
    before = trap("INT", "DEFAULT")
    yield
    false
  rescue Interrupt
    begin
      sleep 0.3
    rescue Interrupt
      retry
    end
    true
  ensure
    trap("INT", before)
  end

  # A virus scanner may be reading the file, say.
  def refusing_to_drop_the_second_name(&block)
    unlink = File.method(:unlink)
    refuses = ->(name) { name.end_with?(".keep") ? raise(Errno::EACCES, name) : unlink.call(name) }
    with_constant(Windows, :DROP_PAUSE_SECONDS, 0) { File.stub(:unlink, refuses, &block) }
  end

  def test_a_recycled_file_counts_as_such_even_if_its_second_name_stays
    error = refusing_to_drop_the_second_name do
      assert_raises(FileOrganizer::Trash::Incomplete) { put(->(_) { recycled }) }
    end

    assert_equal "keep me\n", File.read(File.join(@bin, "$R1.txt"))
    assert_includes error.message, (Dir.children(@dir) - ["bin"]).first
  end

  def test_a_file_put_back_keeps_its_name_even_if_the_second_one_stays
    unlink = File.method(:unlink)
    deletes = lambda do |_|
      unlink.call(@file)
      { "deleted" => true }
    end
    error = refusing_to_drop_the_second_name { assert_raises(Failed) { put(deletes) } }

    assert_equal "keep me\n", File.read(@file)
    assert_includes error.message, (Dir.children(@dir) - %w[bin notes.txt]).first
  end

  def test_a_second_name_that_is_in_use_for_a_moment_is_tried_again
    unlink = File.method(:unlink)
    refusals = 3
    busy = ->(name) { (refusals -= 1).negative? ? unlink.call(name) : raise(Errno::EACCES, name) }
    with_constant(Windows, :DROP_PAUSE_SECONDS, 0) { File.stub(:unlink, busy) { put(->(_) { recycled }) } }

    assert_equal ["bin"], Dir.children(@dir)
  end
end
