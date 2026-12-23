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

  # Runs the block with +windows+ answering in the place of Windows.
  def put(windows, file: @file, &block)
    FileOrganizer::Trash::SystemProgram.stub(:ask, ->(_command, input) { windows.call(JSON.parse(input)) }) do
      return Windows.put(file) unless block

      yield
    end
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

    assert_raises(Unavailable) { put(deletes) }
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

  # Some disks do not know second names. Then Windows is only asked to go
  # ahead if the file is sure to fit.
  def test_without_a_second_name_the_file_has_to_be_known_to_fit
    asked = nil
    answers = lambda do |question|
      asked = question
      { "unavailable" => "it may be too big" }
    end

    File.stub(:link, ->(*) { raise Errno::EINVAL }) { assert_raises(Unavailable) { put(answers) } }
    assert_equal true, asked["mustFit"]

    assert_raises(Unavailable) { put(answers) }
    assert_equal false, asked["mustFit"]
  end

  def test_a_read_only_file_is_still_read_only_in_the_recycle_bin
    File.chmod(0o444, @file)
    location = put(->(_) { recycled })

    refute_equal 0, File.stat(location).mode & 0o444
    assert_equal 0, File.stat(location).mode & 0o222
  end

  # Windows drops them, and would take "notes.txt" for "notes.txt.".
  def test_a_name_that_windows_would_change_is_refused
    ["notes.txt.", "notes.txt "].each do |name|
      assert_raises(Unavailable, name) { put(->(_) { flunk "asked" }, file: path(name)) }
    end
  end
end
