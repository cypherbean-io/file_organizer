# frozen_string_literal: true

require_relative "helper"

class TestDuplicates < Minitest::Test
  include OrganizerTest

  DAY = Time.new(2026, 5, 1, 12)

  # Writes a file that was last changed +days+ after DAY.
  def file(name, content = "same\n", days: 0)
    path = write(name, content)
    File.utime(DAY, DAY + (days * 86_400), path)
    path
  end

  def files
    Directory.entries(@dir).first
  end

  def candidates
    Duplicates.candidates(files).map(&:name).sort
  end

  def groups(files = self.files, &digest)
    digest ||= ->(info) { SafeFile.sha256(info.path) }
    Duplicates.groups(files, &digest).map { |group| group.map(&:name) }
  end

  def test_only_files_that_share_a_size_need_reading
    file("a.txt", "12345")
    file("b.txt", "54321")
    file("c.txt", "123456")

    assert_equal %w[a.txt b.txt], candidates
  end

  def test_empty_files_are_left_out
    file("a.txt", "")
    file("b.txt", "")

    assert_empty candidates
  end

  def test_symbolic_links_are_left_out
    File.symlink(file("a.txt"), path("link.txt"))
    File.symlink(path("a.txt"), path("next.txt"))

    assert_empty candidates
  end

  def test_two_names_of_one_file_are_not_two_copies
    File.link(file("a.txt"), path("again.txt"))

    assert_empty candidates
  end

  def test_a_copy_of_a_file_with_two_names_is_grouped_with_one_of_them
    File.link(file("a.txt"), path("again.txt"))
    file("copy.txt", days: 1)

    assert_equal [%w[a.txt copy.txt]], groups
  end

  def test_files_of_the_same_content_make_a_group
    file("a.txt")
    file("b.txt")

    assert_equal [%w[a.txt b.txt]], groups
  end

  def test_the_same_size_alone_does_not
    file("a.txt", "12345")
    file("b.txt", "54321")

    assert_empty groups
  end

  def test_a_file_whose_checksum_is_not_known_is_in_no_group
    file("a.txt")
    file("b.txt")
    file("c.txt")
    known = ->(info) { "f" * 64 unless info.name == "b.txt" }

    assert_equal [%w[a.txt c.txt]], groups(&known)
  end

  def test_the_oldest_comes_first
    file("a.txt", days: 2)
    file("b.txt", days: 0)
    file("c.txt", days: 1)

    assert_equal [%w[b.txt c.txt a.txt]], groups
  end

  def test_of_the_same_age_the_shortest_name_comes_first
    file("photo (1).jpg")
    file("photo.jpg")
    file("photo copy.jpg")

    assert_equal [["photo.jpg", "photo (1).jpg", "photo copy.jpg"]], groups
  end

  def test_then_the_name_decides
    file("b.txt")
    file("a.txt")

    assert_equal [%w[a.txt b.txt]], groups
  end

  # A copy often keeps the date without its fraction, which would make it a
  # moment older than what it was copied from.
  def test_a_fraction_of_a_second_does_not_make_a_copy_the_older_one
    File.utime(DAY, DAY + 0.75, file("a.txt"))
    File.utime(DAY, DAY, file("a copy.txt"))

    assert_equal [["a.txt", "a copy.txt"]], groups
  end

  def test_the_group_that_wastes_the_most_comes_first
    file("a.txt", "x" * 10)
    file("a2.txt", "x" * 10)
    file("b.txt", "y" * 100)
    file("b2.txt", "y" * 100)
    %w[c c2 c3 c4 c5].each { |name| file("#{name}.txt", "z" * 50) }

    assert_equal(%w[c.txt b.txt a.txt], groups.map(&:first))
  end

  def test_names_that_are_not_valid_text_are_no_obstacle
    not_on :windows, :mac, because: "names are always valid text there"
    names = ["caf\xE9.txt".b, "caf\xE9s.txt".b]
    names.each { |name| file(name) }

    assert_equal [names], Duplicates.groups(files) { "f" * 64 }.map { |group| group.map { |info| info.name.b } }
  end
end
