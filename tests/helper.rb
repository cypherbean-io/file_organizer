# frozen_string_literal: true

require "minitest/autorun"
require "stringio"
require "tmpdir"
require "fileutils"

require_relative "../lib/file_organizer"

# Shared scaffolding: a scratch directory per test, a way to answer the
# interactive prompts without a terminal, and a count of the file opens a
# code path performs.
module OrganizerTest
  include FileOrganizer

  module OpenCounter
    class << self
      attr_accessor :count
    end

    def open(*args, **options, &block)
      OpenCounter.count += 1 if OpenCounter.count
      super
    end
  end
  File.singleton_class.prepend(OpenCounter)

  attr_reader :output

  # For a test about something that these systems (:windows, :mac) do not have
  # at all, so that there is nothing to test. Not for anything that merely
  # fails there.
  def not_on(*systems, because:)
    here = (:windows if WINDOWS) || (:mac if MAC)
    skip "not on this system: #{because}" if systems.include?(here)
  end

  WINDOWS = RbConfig::CONFIG["host_os"].match?(/mswin|mingw|cygwin/i)
  MAC = RbConfig::CONFIG["host_os"].match?(/darwin/i)

  # macOS keeps its temporary folders below /private/var, which the program
  # rightly takes for a system folder and asks about.
  SCRATCH = MAC ? "/private/tmp" : Dir.tmpdir

  SYSTEM_FOLDER = WINDOWS ? "C:/Windows" : "/etc"

  # Something to have in a file name that would garble the screen, and what is
  # to be shown for it. Windows allows no control characters in names, but it
  # does allow the one that turns the direction of writing around.
  GARBLING, GARBLING_SHOWN = WINDOWS ? ["\u202E", "\\u{202E}"] : ["\e[2J", "\\x1B[2J"]

  # A character that turns text around, to disguise a name with. macOS drops
  # the older one of the two from a path.
  TURNING, TURNING_SHOWN = MAC ? ["\u2067", "\\u{2067}"] : ["\u202E", "\\u{202E}"]

  def setup
    @dir = Dir.mktmpdir("file_organizer_test", SCRATCH)
  end

  def teardown
    FileUtils.remove_entry(@dir) if @dir && File.directory?(@dir)
  end

  def path(*parts)
    File.join(@dir, *parts)
  end

  def write(name, content = "hello\n")
    file = path(name)
    FileUtils.mkdir_p(File.dirname(file))
    File.binwrite(file, content)
    file
  end

  def mkdir(name)
    path(name).tap { |dir| FileUtils.mkdir_p(dir) }
  end

  # Runs the block with +owner::name+ set to +value+, restoring it afterwards.
  def with_constant(owner, name, value)
    original = owner.const_get(name, false)
    owner.send(:remove_const, name)
    owner.const_set(name, value)
    yield
  ensure
    owner.send(:remove_const, name) if owner.const_defined?(name, false)
    owner.const_set(name, original)
  end

  # Runs the block with +lines+ queued on stdin. Returns the block's value;
  # everything printed is available afterwards from +output+.
  def answering(*lines)
    original_in = $stdin
    original_out = $stdout
    $stdin = StringIO.new(lines.map { |line| "#{line}\n" }.join)
    $stdout = StringIO.new
    begin
      result = yield
      @output = $stdout.string
      result
    ensure
      $stdin = original_in
      $stdout = original_out
    end
  end

  def count_file_opens
    OrganizerTest::OpenCounter.count = 0
    yield
    OrganizerTest::OpenCounter.count
  ensure
    OrganizerTest::OpenCounter.count = nil
  end
end

# A test that hangs would hold up the whole run until somebody ends it, and
# then nobody could tell which one it was, or where it got stuck.
module EndOfPatience
  SECONDS = 100

  def before_setup
    @impatient = Thread.new do
      sleep SECONDS
      STDERR.puts "\n#{self.class}##{name} has been running for #{SECONDS} seconds:"
      (Thread.list - [Thread.current]).each { |thread| STDERR.puts thread.inspect, thread.backtrace, "" }
      exit!(1)
    end
    super
  end

  def after_teardown
    super
  ensure
    @impatient&.kill
  end
end
Minitest::Test.prepend(EndOfPatience)

# For tests that put files into the Trash: the real one of the system on
# macOS and Windows, and on Linux one in a scratch folder. Whatever a test
# puts there is taken out again.
module TrashTest
  include OrganizerTest

  module Locations
    class << self
      attr_accessor :list
    end

    def put(path)
      super.tap { |location| Locations.list&.push(location) }
    end
  end
  FileOrganizer::Trash.singleton_class.prepend(Locations)

  # A system that has no Trash for any file.
  module NoTrash
    def self.put(_path)
      raise FileOrganizer::Trash::Unavailable, "the disk it is on has no Trash"
    end
  end

  def setup
    super
    @data_home = ENV["XDG_DATA_HOME"]
    ENV["XDG_DATA_HOME"] = @scratch_home = Dir.mktmpdir("file_organizer_trash", OrganizerTest::SCRATCH)
    Locations.list = []
  end

  def teardown
    Locations.list&.each { |location| take_out(location) }
    Locations.list = nil
    # Only ever the folder made above, whatever the variable says by now.
    if @scratch_home
      ENV["XDG_DATA_HOME"] = @data_home
      FileUtils.remove_entry(@scratch_home)
    end
    super
  end

  # Windows keeps what it knows about "$R123.txt" in "$I123.txt".
  def take_out(location)
    File.unlink(location)
    record = File.basename(location).sub(/\A\$R/, "$I")
    File.unlink(File.join(File.dirname(location), record)) if record.start_with?("$I")
  rescue SystemCallError
    nil
  end

  # What has gone to the Trash in this test, as [content, ...].
  def trashed
    Locations.list.map { |location| File.binread(location) }
  end

  def without_a_trash(&block)
    FileOrganizer::Trash.stub(:system, NoTrash, &block)
  end
end
