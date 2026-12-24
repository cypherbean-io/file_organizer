# frozen_string_literal: true

require_relative "helper"

# Against the Trash of the system that the tests run on (see TrashTest).
class TestTrash < Minitest::Test
  include TrashTest

  def put(file)
    Trash.put(file)
  end

  def test_the_file_leaves_its_folder_and_is_in_the_trash
    location = put(write("notes.txt", "keep me\n"))

    refute_path_exists path("notes.txt")
    assert_equal "keep me\n", File.read(location)
  end

  def test_names_arrive_as_they_are_and_are_never_code
    ["ünï côdé 日本.txt", "it's $(touch pwned) `x`.txt", "-n --help.txt", "50% & more; [1].txt", "$HOME $($x) ${y}.txt"].each do |name|
      location = put(write(name, "content of #{name}"))

      refute_path_exists path(name)
      assert_equal "content of #{name}", File.read(location, encoding: "UTF-8")
    end
    assert_empty Dir.children(@dir)
  end

  def test_two_files_of_the_same_name_are_both_kept
    first = put(write("notes.txt", "first\n"))
    second = put(write("notes.txt", "second\n"))

    assert_equal "first\n", File.read(first)
    assert_equal "second\n", File.read(second)
  end

  def test_of_a_link_only_the_link_goes
    File.symlink(write("real.txt", "keep me\n"), path("link.txt"))
    put(path("link.txt"))

    refute File.symlink?(path("link.txt"))
    assert_equal "keep me\n", File.read(path("real.txt"))
  end

  def test_of_a_link_to_a_folder_only_the_link_goes
    write("folder/inside.txt", "keep me\n")
    File.symlink(path("folder"), path("link"))
    put(path("link"))

    refute File.symlink?(path("link"))
    assert_equal "keep me\n", File.read(path("folder/inside.txt"))
  end

  def test_the_other_files_stay
    write("other.txt", "keep me\n")
    put(write("notes.txt"))

    assert_equal "keep me\n", File.read(path("other.txt"))
  end

  def test_a_file_stays_if_it_turns_out_that_it_should
    file = write("notes.txt", "keep me\n")
    assert_raises(ArgumentError) { Trash.put(file) { raise ArgumentError, "stays" } }
    assert_equal "keep me\n", File.read(file)

    Trash.put(file) { assert_path_exists file }
    refute_path_exists file
  end

  def test_a_file_that_is_not_there_is_an_error
    assert_raises(SystemCallError) { put(path("gone.txt")) }
  end
end
