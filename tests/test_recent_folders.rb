# frozen_string_literal: true

require_relative "helper"

class TestRecentFolders < Minitest::Test
  include OrganizerTest

  def setup
    super
    @recent = RecentFolders.new
  end

  def test_starts_out_empty
    assert_empty @recent.list
  end

  def test_the_latest_folder_comes_first
    a = mkdir("a")
    b = mkdir("b")
    @recent.add(a)
    @recent.add(b)

    assert_equal [b, a], @recent.list
  end

  def test_a_folder_used_again_moves_to_the_front_and_is_listed_once
    a = mkdir("a")
    b = mkdir("b")
    [a, b, a].each { |folder| @recent.add(folder) }

    assert_equal [a, b], @recent.list
  end

  def test_only_the_latest_few_are_kept
    folders = (1..RecentFolders::LIMIT + 2).map { |number| mkdir("dir#{number}") }
    folders.each { |folder| @recent.add(folder) }

    assert_equal folders.last(RecentFolders::LIMIT).reverse, @recent.list
  end

  def test_a_folder_that_is_gone_is_left_out
    a = mkdir("a")
    b = mkdir("b")
    [a, b].each { |folder| @recent.add(folder) }
    Dir.rmdir(b)

    assert_equal [a], @recent.list
  end

  def test_the_folder_being_reviewed_is_left_out_but_not_forgotten
    a = mkdir("a")
    b = mkdir("b")
    [a, b].each { |folder| @recent.add(folder) }

    assert_equal [a], @recent.list(except: b)
    assert_equal [b, a], @recent.list
  end

  def test_the_list_handed_out_is_not_the_one_kept
    @recent.add(mkdir("a"))
    @recent.list.clear

    assert_equal [path("a")], @recent.list
  end
end
