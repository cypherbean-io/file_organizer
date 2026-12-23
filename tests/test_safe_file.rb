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

  # Longer than what programs for Windows used to be limited to.
  def test_a_file_with_a_very_long_path_can_be_read
    folder = mkdir("long" * 30)
    file = File.join(folder, "#{'notes' * 25}.txt")
    File.binwrite(file, "keep me\n")

    assert_operator file.size, :>, 260
    assert_equal "keep me\n", SafeFile.read(file, 100), "#{File.lstat(file).ino} #{File.stat(file).ino}"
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

  def same?(one, other, **options)
    SafeFile.same_content?(write("one.bin", one), write("other.bin", other), **options)
  end

  def test_files_with_the_same_bytes_have_the_same_content
    large = Random.new(1).bytes((2 << 20) + 5)

    assert_equal true, same?(large, large)
    assert_equal true, same?("", "")
  end

  def test_a_single_byte_makes_a_difference_wherever_it_is
    large = Random.new(1).bytes((2 << 20) + 5)
    [0, 1 << 20, large.bytesize - 1].each do |place|
      other = large.dup
      other.setbyte(place, large.getbyte(place) ^ 1)

      assert_equal false, same?(large, other), "byte #{place}"
    end
  end

  def test_a_file_that_goes_on_after_the_end_of_the_other_differs
    large = "x" * (1 << 20)

    assert_equal false, same?(large, "#{large}x")
    assert_equal false, same?("#{large}x", large)
  end

  def test_a_comparison_that_is_stopped_has_no_result
    assert_nil same?("x", "x", stop: -> { true })
  end

  def test_what_a_link_points_to_is_not_compared
    File.symlink(write("real.txt", "same"), path("link.txt"))

    assert_raises(SystemCallError) { SafeFile.same_content?(path("real.txt"), path("link.txt")) }
  end
end
