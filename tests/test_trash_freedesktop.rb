# frozen_string_literal: true

require "time"
require_relative "helper"

# The Trash that Linux desktops share, by the rules of
# https://specifications.freedesktop.org/trash/latest/
class TestTrashFreedesktop < Minitest::Test
  include OrganizerTest

  Freedesktop = FileOrganizer::Trash::Freedesktop

  def setup
    super
    @data_home = ENV["XDG_DATA_HOME"]
    ENV["XDG_DATA_HOME"] = mkdir("data")
  end

  def teardown
    ENV["XDG_DATA_HOME"] = @data_home
    super
  end

  def trash(*parts)
    path("data", "Trash", *parts)
  end

  def info(name)
    File.read(trash("info", "#{name}.trashinfo"))
  end

  # Runs the block with the home Trash seeming to be on another disk, whose
  # top folder is the scratch folder.
  def on_another_disk(&block)
    Freedesktop.stub(:home_trash, nil) { Freedesktop.stub(:top_folder, @dir, &block) }
  end

  def test_the_record_says_where_the_file_was_and_when_it_went
    before = Time.now
    Freedesktop.put(write("notes.txt"))

    header, origin, date = info("notes.txt").lines(chomp: true)
    assert_equal "[Trash Info]", header
    assert_equal "Path=#{path('notes.txt')}", origin
    assert_match(/\ADeletionDate=\d{4}-\d\d-\d\dT\d\d:\d\d:\d\d\z/, date)
    assert_in_delta before.to_f, Time.strptime(date, "DeletionDate=%Y-%m-%dT%H:%M:%S").to_f, 2
  end

  def test_the_recorded_path_is_escaped
    Freedesktop.put(write("50% ü\n.txt"))

    assert_includes info("50% ü\n.txt"), "/50%25%20%C3%BC%0A.txt\n"
  end

  def test_a_name_that_is_not_valid_text_is_no_obstacle
    name = "caf\xE9.txt".b
    write(name)
    Freedesktop.put(path(name))

    assert_includes info(name), "/caf%E9.txt\n"
    refute_path_exists path(name)
  end

  def test_only_the_owner_can_look_into_a_new_trash
    Freedesktop.put(write("notes.txt"))

    [trash, trash("files"), trash("info")].each { |folder| assert_equal 0o700, File.stat(folder).mode & 0o777, folder }
    assert_equal 0o600, File.stat(trash("info", "notes.txt.trashinfo")).mode & 0o777
  end

  def test_a_taken_name_gets_a_number
    2.times { |time| Freedesktop.put(write("notes.txt", "#{time}\n")) }

    assert_equal %w[notes.2.txt notes.txt], Dir.children(trash("files")).sort
    assert_equal %w[notes.2.txt.trashinfo notes.txt.trashinfo], Dir.children(trash("info")).sort
  end

  # Such a file has lost its record, but it is somebody's all the same.
  def test_a_file_in_the_trash_without_a_record_is_not_replaced
    mkdir("data/Trash/info")
    write("data/Trash/files/notes.txt", "older\n")
    location = Freedesktop.put(write("notes.txt", "newer\n"))

    assert_equal "older\n", File.read(trash("files", "notes.txt"))
    assert_equal trash("files", "notes.2.txt"), location
    assert_equal ["notes.2.txt.trashinfo"], Dir.children(trash("info"))
  end

  def test_a_name_too_long_for_its_record_is_shortened_in_the_trash
    name = "#{'ü' * 125}.txt"
    location = Freedesktop.put(write(name, "long\n"))

    assert_equal "long\n", File.read(location)
    assert_equal ".txt", File.extname(location)
    assert File.basename(location).valid_encoding?
    assert_includes info(File.basename(location)), "%C3%BC" * 125
  end

  def test_a_file_that_cannot_be_moved_leaves_no_record
    file = write("notes.txt")
    Operations.stub(:rename_without_clobber, ->(*) { raise Errno::EACCES }) do
      assert_raises(Errno::EACCES) { Freedesktop.put(file) }
    end

    assert_path_exists file
    assert_empty Dir.children(trash("info"))
  end

  def test_a_file_already_in_the_trash_is_not_put_there_again
    location = Freedesktop.put(write("notes.txt"))

    assert_raises(FileOrganizer::Trash::Unavailable) { Freedesktop.put(location) }
    assert_path_exists location
  end

  def test_another_disk_has_a_trash_of_its_own
    write("folder/notes.txt", "keep me\n")
    on_another_disk { Freedesktop.put(path("folder/notes.txt")) }
    own = ".Trash-#{Process.uid}"

    assert_equal "keep me\n", File.read(path(own, "files", "notes.txt"))
    assert_includes File.read(path(own, "info", "notes.txt.trashinfo")), "Path=folder/notes.txt\n"
    assert_equal 0o700, File.stat(path(own)).mode & 0o777
  end

  def test_a_trash_that_a_disk_has_for_everyone_is_used_first
    File.chmod(0o1777, mkdir(".Trash"))
    on_another_disk { Freedesktop.put(write("notes.txt")) }

    assert_path_exists path(".Trash", Process.uid.to_s, "files", "notes.txt")
  end

  # Without the sticky bit, or behind a link, somebody else could swap what
  # is in there.
  def test_a_shared_trash_that_is_not_safe_is_passed_over
    [-> { File.chmod(0o777, mkdir(".Trash")) }, -> { File.symlink(File.chmod(0o1777, mkdir("elsewhere")) && path("elsewhere"), path(".Trash")) }].each do |unsafe|
      unsafe.call
      on_another_disk { Freedesktop.put(write("notes.txt")) }

      refute_path_exists path(".Trash", Process.uid.to_s)
      FileUtils.remove_entry(path(".Trash"))
    end
  end

  def test_a_planted_link_in_place_of_a_disks_trash_is_not_followed
    File.symlink(mkdir("elsewhere"), path(".Trash-#{Process.uid}"))
    file = write("notes.txt")

    on_another_disk { assert_raises(FileOrganizer::Trash::Unavailable) { Freedesktop.put(file) } }
    assert_path_exists file
    assert_empty Dir.children(path("elsewhere"))
  end

  def test_a_planted_link_inside_a_disks_trash_is_not_followed
    mkdir(".Trash-#{Process.uid}/info")
    File.symlink(mkdir("elsewhere"), path(".Trash-#{Process.uid}", "files"))
    file = write("notes.txt")

    on_another_disk { assert_raises(FileOrganizer::Trash::Unavailable) { Freedesktop.put(file) } }
    assert_path_exists file
  end

  # Its owner could swap what is in there, sticky bit or not.
  def test_a_shared_trash_of_another_user_is_passed_over
    folder = Struct.new(:uid) do
      def directory? = true
      def sticky? = true
    end
    trusted = [0, Process.uid, Process.uid + 1].map do |owner|
      File.stub(:lstat, folder.new(owner)) { Freedesktop.safely_shared?("/disk/.Trash") }
    end

    assert_equal [true, true, false], trusted
  end

  def test_folders_whose_names_are_not_valid_text_are_no_obstacle
    write("latin_caf\xE9".b + "/nötes.txt".b, "keep me\n")
    location = Freedesktop.put(File.join(Dir.glob("#{@dir}/latin*").first.b, "nötes.txt".b))

    assert_equal "keep me\n", File.read(location)
    assert_includes info("nötes.txt"), "/latin_caf%E9/n%C3%B6tes.txt\n"
  end

  # Lets the block's thread run into something when it flushes a file.
  module FlushHook
    def flush
      Thread.current[:flush_hook]&.call
      super
    end
  end
  File.prepend(FlushHook)

  # A full disk is noticed when the text is written out, not before.
  def test_a_record_that_does_not_fit_on_the_disk_is_removed
    file = write("notes.txt")
    Thread.current[:flush_hook] = -> { raise Errno::ENOSPC }
    assert_raises(Errno::ENOSPC) { Freedesktop.put(file) }

    assert_path_exists file
    assert_empty Dir.children(trash("info"))
  ensure
    Thread.current[:flush_hook] = nil
  end

  # Some file systems number a file anew when it is renamed.
  def test_a_file_that_arrives_under_another_number_keeps_its_record
    renumbering = lambda do |from, to, _|
      File.write(to, File.read(from))
      File.unlink(from)
    end
    [-> {}, -> { raise Interrupt }].each do |ending|
      moving = ->(*names) { renumbering.call(*names) && ending.call }
      Operations.stub(:rename_without_clobber, moving) { Freedesktop.put(write("notes.txt")) }
    rescue Interrupt
      nil
    end

    assert_equal ["notes.2.txt", "notes.txt"], Dir.children(trash("files")).sort
    assert_equal ["notes.2.txt.trashinfo", "notes.txt.trashinfo"], Dir.children(trash("info")).sort
  end

  # Between the two halves of the move the file has both names.
  def test_an_interrupted_move_leaves_nothing_behind
    file = write("notes.txt", "keep me\n")
    halfway = lambda do |from, to, _|
      File.link(from, to)
      raise Interrupt
    end
    Operations.stub(:rename_without_clobber, halfway) { assert_raises(Interrupt) { Freedesktop.put(file) } }

    assert_equal "keep me\n", File.read(file)
    assert_empty Dir.children(trash("files")) + Dir.children(trash("info"))
  end

  def test_a_move_interrupted_at_its_very_end_keeps_its_record
    late = lambda do |from, to, _|
      File.rename(from, to)
      raise Interrupt
    end
    Operations.stub(:rename_without_clobber, late) { assert_raises(Interrupt) { Freedesktop.put(write("notes.txt")) } }

    assert_equal ["notes.txt"], Dir.children(trash("files"))
    assert_equal ["notes.txt.trashinfo"], Dir.children(trash("info"))
  end

  # What looks like one disk can be two to the system (a bind mount, say).
  # Nothing is copied from one to the other.
  def test_a_trash_that_a_file_cannot_be_moved_to_directly_is_none
    file = write("notes.txt")
    Operations.stub(:rename_without_clobber, ->(*) { raise Errno::EXDEV }) do
      assert_raises(FileOrganizer::Trash::Unavailable) { Freedesktop.put(file) }
    end

    assert_path_exists file
    assert_empty Dir.children(trash("info"))
  end

  def test_the_top_folder_of_a_disk_is_where_the_device_changes
    assert_equal "/dev/shm", Freedesktop.top_folder("/dev/shm/some/file.txt", File.stat("/dev/shm").dev) if File.directory?("/dev/shm")
    assert_equal "/", Freedesktop.top_folder("/file.txt", File.stat("/").dev)
  end

  def test_a_relative_data_folder_does_not_count
    ENV["XDG_DATA_HOME"] = "data"

    assert_equal File.join(Dir.home, ".local/share/Trash"), Freedesktop.home_trash_path
  end
end if FileOrganizer::Trash.system == FileOrganizer::Trash::Freedesktop
