# frozen_string_literal: true

require_relative "helper"
require "minitest/mock"

class TestActionsRename < Minitest::Test
  include OrganizerTest

  def test_renames_after_confirmation
    file = write("before.txt")
    result = answering("after.txt", "y") { Actions.rename(file) }

    assert_equal path("after.txt"), result
    assert_path_exists path("after.txt")
    refute_path_exists file
  end

  def test_declining_the_confirmation_leaves_the_file_alone
    file = write("before.txt")
    result = answering("after.txt", "") { Actions.rename(file) }

    assert_equal file, result
    assert_path_exists file
    refute_path_exists path("after.txt")
  end

  def test_blank_name_cancels
    file = write("before.txt")
    assert_equal file, answering("") { Actions.rename(file) }
    assert_path_exists file
  end

  def test_rejects_names_that_are_not_a_single_path_component
    file = write("before.txt")
    ["../escaped.txt", "sub/nested.txt", "back\\slash.txt", "..", ".", "bell\a.txt"].each do |name|
      assert_equal file, answering(name, "y") { Actions.rename(file) }
      assert_includes output, "Invalid name"
    end
    assert_path_exists file
    refute_path_exists File.join(File.dirname(@dir), "escaped.txt")
  end

  def test_refuses_to_replace_an_existing_file
    file = write("before.txt")
    write("taken.txt", "do not lose me\n")
    assert_equal file, answering("taken.txt", "y") { Actions.rename(file) }

    assert_equal "do not lose me\n", File.read(path("taken.txt"))
    assert_path_exists file
  end

  def test_refuses_to_replace_an_existing_symlink
    file = write("before.txt")
    File.symlink(write("target.txt"), path("link.txt"))
    assert_equal file, answering("link.txt", "y") { Actions.rename(file) }

    assert File.symlink?(path("link.txt"))
    assert_path_exists file
  end

  def test_dry_run_reports_without_renaming
    file = write("before.txt")
    assert_equal file, answering("after.txt", "y") { Actions.rename(file, dry_run: true) }

    assert_includes output, "[dry run] would rename"
    assert_path_exists file
    refute_path_exists path("after.txt")
  end

  def test_renames_a_symlink_and_not_its_target
    target = write("target.txt", "target content\n")
    File.symlink(target, path("link"))
    answering("renamed-link", "y") { Actions.rename(path("link")) }

    assert File.symlink?(path("renamed-link"))
    assert_path_exists target
    assert_equal "target content\n", File.read(target)
  end
end

class TestActionsTrash < Minitest::Test
  include TrashTest

  def test_a_y_is_enough
    file = write("notes.txt", "keep me\n")
    assert_nil answering("y") { Actions.trash(file) }

    assert_equal ["keep me\n"], trashed
    refute_path_exists file
  end

  def test_anything_else_leaves_the_file_alone
    file = write("notes.txt")
    ["", "n", "sure", nil].each do |answer|
      assert_equal file, answering(*answer) { Actions.trash(file) }
      assert_path_exists file
    end
    assert_empty trashed
  end

  def test_dry_run_reports_without_moving_anything
    file = write("notes.txt")
    assert_equal file, answering("y") { Actions.trash(file, dry_run: true) }

    assert_includes output, "[dry run] would move"
    assert_path_exists file
  end

  def test_without_a_trash_deleting_for_good_takes_the_whole_word_yes
    file = write("notes.txt")
    without_a_trash do
      ["y", ""].each do |answer|
        assert_equal file, answering("y", answer) { Actions.trash(file) }
        assert_path_exists file
      end
      assert_nil answering("y", "yes") { Actions.trash(file) }
    end

    assert_includes output, "has no Trash"
    assert_includes output, "Permanently delete notes.txt? Type 'yes' to confirm:"
    refute_path_exists file
  end
end

class TestActionsDelete < Minitest::Test
  include OrganizerTest

  def test_requires_the_whole_word_yes
    file = write("keep.txt")
    ["y", "", "sure", "YES"].each do |answer|
      assert_equal file, answering(answer) { Actions.delete(file) }
      assert_path_exists file
    end
  end

  def test_deletes_when_confirmed
    file = write("gone.txt")
    assert_nil answering("yes") { Actions.delete(file) }
    refute_path_exists file
  end

  def test_deletes_a_symlink_without_touching_its_target
    target = write("target.txt", "still here\n")
    File.symlink(target, path("link"))
    assert_nil answering("yes") { Actions.delete(path("link")) }

    refute File.symlink?(path("link"))
    assert_equal "still here\n", File.read(target)
  end

  def test_dry_run_reports_without_deleting
    file = write("keep.txt")
    assert_equal file, answering("yes") { Actions.delete(file, dry_run: true) }

    assert_includes output, "[dry run] would delete"
    assert_path_exists file
  end
end

class TestActionsTransfer < Minitest::Test
  include OrganizerTest

  def setup
    super
    @source = write("src/report.txt", "payload\n")
    @destination = mkdir("dest")
  end

  # Regression: FileUtils.cp follows a symbolic link at the destination, so a
  # link planted there sent the write to whatever it pointed at — a file
  # outside the directory the user chose, and never named in the prompt.
  def test_copy_refuses_to_write_through_a_symlink_at_the_destination
    outside = write("outside/precious.txt", "must survive\n")
    File.symlink(outside, File.join(@destination, "report.txt"))

    assert_equal @source, answering(@destination, "yes") { Actions.copy(@source) }
    assert_includes output, "symbolic link"
    assert_equal "must survive\n", File.read(outside)
  end

  def test_move_refuses_to_write_through_a_symlink_at_the_destination
    outside = write("outside/precious.txt", "must survive\n")
    File.symlink(outside, File.join(@destination, "report.txt"))

    assert_equal @source, answering(@destination, "yes") { Actions.move(@source) }
    assert_equal "must survive\n", File.read(outside)
    assert_path_exists @source
  end

  def test_refuses_a_directory_at_the_destination_name
    FileUtils.mkdir_p(File.join(@destination, "report.txt"))

    assert_equal @source, answering(@destination, "yes") { Actions.copy(@source) }
    assert_includes output, "is a directory"
    assert File.directory?(File.join(@destination, "report.txt"))
  end

  def test_copy_needs_confirmation
    assert_equal @source, answering(@destination, "") { Actions.copy(@source) }
    refute_path_exists File.join(@destination, "report.txt")
  end

  def test_copies_content_permissions_and_timestamp
    File.chmod(0o640, @source)
    mode = File.stat(@source).mode & 0o777 # not 0o640 on Windows, which only knows read-only
    stamp = Time.now - 7200
    File.utime(stamp, stamp, @source)

    assert_equal @source, answering(@destination, "y") { Actions.copy(@source) }
    copy = File.join(@destination, "report.txt")

    assert_equal "payload\n", File.read(copy)
    assert_equal mode, File.stat(copy).mode & 0o777
    assert_equal stamp.to_i, File.mtime(copy).to_i
    assert_path_exists @source
  end

  def test_overwriting_an_existing_file_takes_the_strict_confirmation
    existing = File.join(@destination, "report.txt")
    File.binwrite(existing, "original\n")

    assert_equal @source, answering(@destination, "y") { Actions.copy(@source) }
    assert_equal "original\n", File.read(existing)

    assert_equal @source, answering(@destination, "yes") { Actions.copy(@source) }
    assert_equal "payload\n", File.read(existing)
  end

  def test_move_removes_the_source
    assert_nil answering(@destination, "y") { Actions.move(@source) }

    refute_path_exists @source
    assert_equal "payload\n", File.read(File.join(@destination, "report.txt"))
  end

  def test_moving_into_the_same_directory_is_a_no_op
    assert_equal @source, answering(File.dirname(@source), "y") { Actions.move(@source) }

    assert_includes output, "same file"
    assert_path_exists @source
  end

  def test_dry_run_reports_without_transferring
    assert_equal @source, answering(@destination, "y") { Actions.move(@source, dry_run: true) }

    assert_includes output, "[dry run] would move"
    assert_path_exists @source
    refute_path_exists File.join(@destination, "report.txt")
  end

  def test_reports_an_unusable_destination
    assert_equal @source, answering(path("no/such/dir")) { Actions.copy(@source) }
    assert_includes output, "Does not exist"

    assert_equal @source, answering(@source) { Actions.copy(@source) }
    assert_includes output, "Not a directory"
  end
end

class TestActionsNewFolder < Minitest::Test
  include OrganizerTest

  def setup
    super
    @source = write("src/report.txt", "payload\n")
  end

  def test_a_missing_folder_is_created_once_agreed_to
    assert_nil answering(path("new"), "y") { Actions.move(@source) }

    assert_equal "payload\n", File.read(path("new/report.txt"))
    assert_includes output, "Create #{path('new')} and move report.txt there? [y/N]"
  end

  def test_every_folder_to_be_created_is_named_first
    assert_equal @source, answering(path("new/2026/Holiday"), "y") { Actions.copy(@source) }

    asked = output[/.*\[y\/N\]/m]
    [path("new"), path("new/2026"), path("new/2026/Holiday")].each do |folder|
      assert_match(/^    #{Regexp.escape(folder)}$/, asked)
    end
    assert_path_exists path("new/2026/Holiday/report.txt")
  end

  def test_anything_but_yes_creates_nothing
    ["", "n", "maybe", nil].each do |answer|
      assert_equal @source, answering(path("new"), *answer) { Actions.move(@source) }
    end
    refute_path_exists path("new")
    assert_path_exists @source
  end

  def test_only_the_folders_that_were_named_are_created
    mkdir("disk")
    unmount = ->(prompt) { Dir.rmdir(path("disk")) && prompt.include?("Create") }
    result = Console.stub(:confirm?, unmount) { answering(path("disk/2026")) { Actions.move(@source) } }

    assert_equal @source, result
    assert_path_exists @source
    refute_path_exists path("disk")
  end

  def test_a_dry_run_creates_nothing
    assert_equal @source, answering(path("new"), "y") { Actions.move(@source, dry_run: true) }

    assert_includes output, "[dry run] would create #{path('new')} and move"
    refute_path_exists path("new")
  end

  def test_the_prompt_names_the_folder_a_short_destination_stands_for
    assert_equal @source, answering("Taxes", "") { Actions.copy(@source) }

    assert_includes output, "Create #{path('src/Taxes')} and copy"
  end

  # A format character is allowed in a name, but not to act on the terminal.
  def test_new_folder_names_are_shown_escaped
    not_on :mac, because: "macOS drops invisible characters from such a path"
    answering(path("a\u202Eb/c"), "") { Actions.copy(@source) }

    refute_includes output, "\u202E"
    assert_includes output, "a\\u{202E}b/c"
  end
end

class TestActionsRecentFolders < Minitest::Test
  include OrganizerTest

  def setup
    super
    @source = write("src/report.txt", "payload\n")
    @first = mkdir("first")
    @second = mkdir("second")
    @recent = RecentFolders.new
    [@first, @second].each { |folder| @recent.add(folder) }
  end

  def copy(*answers, **options)
    answering(*answers) { Actions.copy(@source, recent: @recent, **options) }
  end

  def test_recent_folders_are_listed_with_a_number_each
    copy("")

    assert_match(/^    1  #{Regexp.escape(@second)}$/, output)
    assert_match(/^    2  #{Regexp.escape(@first)}$/, output)
  end

  def test_nothing_is_listed_before_a_folder_was_used
    @recent = RecentFolders.new
    copy("")

    refute_includes output, "Recent destinations"
    refute_includes output, "number"
  end

  def test_a_number_from_the_list_stands_for_that_folder
    copy("2", "y")

    assert_includes output, "Copy report.txt to #{@first}? [y/N]"
    assert_path_exists File.join(@first, "report.txt")
  end

  def test_a_picked_folder_still_has_to_be_confirmed
    copy("1", "")

    assert_empty Dir.children(@second)
  end

  # Only exactly what is shown is a number from the list; "2026" is a
  # perfectly good name for a folder, and so is "1" when spelled "./1".
  def test_anything_that_is_not_in_the_list_is_a_folder_name
    ["0", "3", "2026", "01", "1.", "./1"].each do |name|
      copy(name, "")
      assert_includes output, "Create #{File.expand_path(name, path('src'))} and copy", name
    end
  end

  def test_a_folder_is_remembered_once_something_went_there
    copy(path("third"), "y")
    assert_equal [path("third"), @second, @first], @recent.list
  end

  def test_a_folder_nothing_went_to_is_not_remembered
    third = mkdir("third")
    copy(third, "")
    copy(File.dirname(@source))
    write("third/report.txt", "taken\n")
    copy(third, "no")

    assert_equal [@second, @first], @recent.list
  end

  def test_the_folder_being_reviewed_is_not_offered
    @recent.add(File.dirname(@source))
    copy("")

    refute_includes output, File.dirname(@source)
  end

  def test_a_dry_run_offers_a_folder_that_is_really_there_again
    third = mkdir("third")
    copy(third, "y", dry_run: true)
    copy(path("imagined"), "y", dry_run: true)

    assert_equal [third, @second, @first], @recent.list
  end

  def test_recent_folders_are_shown_escaped
    @recent.add(mkdir("evil#{GARBLING}"))
    copy("")

    refute_includes output, GARBLING
    assert_includes output, "evil#{GARBLING_SHOWN}"
  end
end

class TestActionsFilenameValidation < Minitest::Test
  include OrganizerTest

  def test_accepts_ordinary_names
    ["notes.txt", ".hidden", "with space.txt", "café.txt", "-leading-dash"].each do |name|
      assert Actions.valid_filename?(name), name
    end
  end

  def test_rejects_traversal_separators_and_control_characters
    ["..", ".", "a/b", "a\\b", "nul\0byte", "esc\e[0m", "\n", "x" * 256].each do |name|
      refute Actions.valid_filename?(name), name.inspect
    end
  end
end
