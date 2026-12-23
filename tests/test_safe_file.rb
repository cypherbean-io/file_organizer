# frozen_string_literal: true

require_relative "helper"

class TestSafeFile < Minitest::Test
  include OrganizerTest

  # On Windows O_NONBLOCK has the value of O_WRONLY, which made every file
  # unreadable there.
  def test_files_are_opened_for_reading_only
    assert_equal File::RDONLY, SafeFile::FLAGS & (File::RDONLY | File::WRONLY | File::RDWR)
  end

  def test_reads_the_bytes_as_they_are
    content = "a\r\nb\x1A\x00\xFF".b

    assert_equal content, SafeFile.read(write("raw.bin", content), 100)
  end

  def test_a_link_is_refused
    File.symlink(write("real.txt"), path("link.txt"))

    assert_raises(SystemCallError) { SafeFile.read(path("link.txt"), 100) }
  end

  # How a link is noticed where the system cannot be told not to follow one.
  def test_a_file_reached_through_a_link_is_recognised
    File.symlink(write("real.txt"), path("link.txt"))

    File.open(path("link.txt")) { |io| assert SafeFile.followed_link?(io, path("link.txt")) }
  end

  def test_a_file_that_has_since_been_replaced_is_recognised
    file = write("notes.txt", "old\n")
    other = write("other.txt", "new\n")

    File.open(other) { |io| assert SafeFile.followed_link?(io, file) }
  end

  def test_a_file_opened_by_its_own_name_is_not_mistaken_for_a_link
    file = write("notes.txt")

    File.open(file) { |io| refute SafeFile.followed_link?(io, file) }
  end
end
