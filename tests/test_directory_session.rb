# frozen_string_literal: true

require_relative "helper"
require_relative "../lib/file_organizer/gui"

# Shared fixtures for the directory listing, the GUI session built on it, and
# the FileInfo predicates the GUI relies on.
module DirectorySessionTest
  include OrganizerTest

  PNG_MAGIC = "\x89PNG\r\n\x1A\n".b.freeze
  PNG = (PNG_MAGIC + "\x00\x00\x00\x0DIHDR".b + ("\x00".b * 48)).freeze
  INVALID_UTF8_NAME = "bad\xFF.txt".b.freeze

  # A file whose name is not valid UTF-8, which the filesystem allows. Returns
  # the name as Dir.children reports it (UTF-8 encoded, invalid bytes intact).
  def write_invalid_utf8_name(content = "hello\n")
    File.binwrite(File.join(@dir, INVALID_UTF8_NAME), content)
    Dir.children(@dir).find { |name| name.b == INVALID_UTF8_NAME }
  end

  def names(entries)
    entries.map { |info| info.name.b }
  end

  def session(**options)
    @session ||= Gui::Session.new(@dir, **options)
  end

  def without_permissions(dir, mode)
    skip "permission checks do not apply to root" if Process.uid.zero?
    File.chmod(mode, dir)
    yield
  ensure
    File.chmod(0o755, dir) if File.directory?(dir)
  end
end

class TestContentKey < Minitest::Test
  include DirectorySessionTest

  # The listing gives a name in the encoding of the file system and an id gives
  # it in UTF-8. In a locale other than UTF-8 those are different strings.
  def test_it_does_not_depend_on_the_encoding_of_the_name
    file = write("caf\u00E9.txt")

    assert_equal FileInfo.new(file.dup.force_encoding("UTF-8")).content_key,
                 FileInfo.new(file.dup.force_encoding("US-ASCII")).content_key
  end
end

class TestDirectoryEntries < Minitest::Test
  include DirectorySessionTest

  def test_lists_files_and_symlinks_but_not_subdirectories
    write("a.txt")
    mkdir("sub")
    File.symlink(path("a.txt"), path("link"))
    File.symlink(path("nowhere"), path("dangling"))
    File.symlink(path("sub"), path("dir-link"))
    entries, truncated = Directory.entries(@dir)

    assert_equal %w[a.txt dangling dir-link link], entries.map(&:name)
    assert entries.find { |info| info.name == "dangling" }.symlink?
    assert entries.find { |info| info.name == "a.txt" }.regular?
    refute truncated
  end

  def test_skips_named_pipes
    not_on :windows, because: "Windows has no named pipes"
    write("a.txt")
    File.mkfifo(path("pipe"))
    entries, = Directory.entries(@dir)

    assert_equal %w[a.txt], entries.map(&:name)
  end

  def test_sorts_case_insensitively_with_case_breaking_ties
    %w[b.txt C.txt a.txt].each { |name| write(name) }
    entries, = Directory.entries(@dir)

    assert_equal %w[a.txt b.txt C.txt], entries.map(&:name)
    # Not every file system can hold both "a.txt" and "A.txt".
    assert_equal %w[A.txt a.txt b.txt C.txt], Directory.sort_names(%w[b.txt C.txt a.txt A.txt])
  end

  # Regression: sorting called String#downcase on the raw name, which raises
  # ArgumentError for a name that is not valid UTF-8.
  def test_sorts_byte_wise_without_raising_on_invalid_utf8_names
    not_on :windows, :mac, because: "names are always valid text there"
    write_invalid_utf8_name
    write("Bad.txt")
    write("apple.txt")
    entries, = Directory.entries(@dir)

    assert_equal ["apple.txt".b, "Bad.txt".b, INVALID_UTF8_NAME], names(entries)
  end

  # Reading stops after +limit+ entries, so which ones are listed follows
  # the filesystem's order; the ones listed are sorted.
  def test_limit_truncates_and_reports_it
    %w[a b c d e].each { |name| write("#{name}.txt") }
    entries, truncated = Directory.entries(@dir, limit: 3)

    names = entries.map(&:name)
    assert_equal 3, names.size
    assert_equal names.sort, names
    assert truncated
    refute Directory.entries(@dir, limit: 5).last, "exactly the limit is not truncated"
  end

  def test_limit_equal_to_the_entry_count_is_not_truncation
    %w[a b c].each { |name| write("#{name}.txt") }
    entries, truncated = Directory.entries(@dir, limit: 3)

    assert_equal 3, entries.size
    refute truncated
  end

  def test_without_a_limit_there_is_no_cap
    count = Gui::Session::MAX_ENTRIES + 1
    FileUtils.touch(Array.new(count) { |i| path(format("f%05d", i)) })
    entries, truncated = Directory.entries(@dir)

    assert_equal count, entries.size
    refute truncated
  end

  # Listing costs one lstat per entry; no content is read until asked for.
  def test_listing_opens_no_file
    write("a.txt")
    write("image.png", PNG)
    write("script.sh", "#!/bin/sh\necho hi\n")
    File.symlink(path("a.txt"), path("link"))
    File.mkfifo(path("pipe")) unless WINDOWS # which has none

    assert_equal 0, count_file_opens { Directory.entries(@dir) }
  end

  def test_unreadable_directory_lists_nothing
    assert_equal [[], false], Directory.entries(path("missing"))
  end
end

class TestDirectorySubdirectories < Minitest::Test
  include DirectorySessionTest

  def test_lists_real_subdirectories_only
    mkdir("b-dir")
    mkdir("A-dir")
    write("file.txt")
    File.symlink(path("A-dir"), path("linked-dir"))
    File.symlink(path("nowhere"), path("dangling"))

    assert_equal [%w[A-dir b-dir], false], Directory.subdirectories(@dir)
  end
end

class TestDirectoryError < Minitest::Test
  include DirectorySessionTest

  def test_usable_directory_has_no_error
    assert_nil Directory.error(@dir)
    assert_nil Directory.error(@dir, access: :write)
  end

  def test_missing_directory
    missing = path("missing")
    assert_equal "does not exist: #{missing}", Directory.error(missing)
    assert_equal "does not exist: #{missing}", Directory.error(missing, access: :write)
  end

  def test_file_is_not_a_directory
    file = write("a.txt")
    assert_equal "not a directory: #{file}", Directory.error(file)
    assert_equal "not a directory: #{file}", Directory.error(file, access: :write)
  end

  def test_unreadable_directory
    dir = mkdir("locked")
    without_permissions(dir, 0o000) do
      assert_equal "directory is not readable: #{dir}", Directory.error(dir)
    end
  end

  def test_read_only_directory_is_readable_but_not_writable
    dir = mkdir("read-only")
    without_permissions(dir, 0o555) do
      assert_nil Directory.error(dir)
      assert_equal "directory is not writable: #{dir}", Directory.error(dir, access: :write)
    end
  end
end

class TestDirectoryGuarded < Minitest::Test
  include DirectorySessionTest

  def test_root_and_home_are_guarded
    assert Directory.guarded?("/")
    assert Directory.guarded?(File.expand_path(Dir.home))
  end

  def test_system_directories_and_their_contents_are_guarded
    assert Directory.guarded?("/etc")
    assert Directory.guarded?("/etc/x")
    assert Directory.guarded?("/usr/local/bin")
  end

  def test_a_shared_prefix_is_not_enough
    refute Directory.guarded?("/etcetera")
    refute Directory.guarded?("/usr2/files")
    refute Directory.guarded?("/private/etcetera")
    refute Directory.guarded?("C:/Windows.old.photos")
  end

  # Where /etc and /var really are on macOS.
  def test_the_macos_locations_of_system_directories_are_guarded
    ["/private/etc", "/private/etc/ssh", "/private/var/log"].each do |directory|
      assert Directory.guarded?(directory), directory
    end
    refute Directory.guarded?("/private/tmp/photos")
  end

  def test_windows_system_directories_are_guarded_on_any_drive
    ["C:/", "d:/", "C:/Windows", "D:/Windows/System32", "C:/Program Files/App",
     "C:/Program Files (x86)", "C:/ProgramData"].each do |directory|
      assert Directory.guarded?(directory), directory
    end
    refute Directory.guarded?("C:/Users/someone/Pictures")
    refute Directory.guarded?("D:/Photos")
  end

  # The default file systems of macOS and Windows ignore case, so there
  # another spelling is the same directory.
  def test_case_does_not_hide_a_guarded_directory
    ["/ETC", "/library/Fonts", "c:/WINDOWS", File.expand_path(Dir.home).upcase].each do |directory|
      assert Directory.guarded?(directory), directory
    end
  end

  def test_a_name_that_is_not_valid_utf8_can_be_checked
    refute Directory.guarded?(path("caf\xE9"))
    assert Directory.guarded?("/etc/caf\xE9")
  end

  def test_an_ordinary_directory_is_not_guarded
    refute Directory.guarded?(@dir)
  end

  def test_repeated_separators_do_not_hide_a_guarded_directory
    assert Directory.guarded?("//etc")
    assert Directory.guarded?("///usr//local")
    assert Directory.guarded?("//")
  end

  def test_a_symlink_to_a_guarded_directory_is_guarded
    File.symlink(SYSTEM_FOLDER, path("settings"))
    assert Directory.guarded?(path("settings"))
  end
end

class TestDirectoryBounds < Minitest::Test
  include DirectorySessionTest

  def test_subdirectories_are_capped_and_say_so
    5.times { |i| mkdir("d#{i}") }
    write("file.txt")

    names, truncated = Directory.subdirectories(@dir, limit: 3)
    assert_equal 3, names.size
    assert truncated
    assert_equal [%w[d0 d1 d2 d3 d4], false], Directory.subdirectories(@dir)
  end

  def test_subdirectories_stop_scanning_after_the_scan_limit
    4.times { |i| write("f#{i}.txt") }
    mkdir("only-dir")

    _, truncated = Directory.subdirectories(@dir, scan: 2)
    assert truncated
  end
end

class TestGuiSessionFind < Minitest::Test
  include DirectorySessionTest

  def test_resolves_an_id_to_the_file_in_the_current_directory
    file = write("notes.txt")
    info = session.find(session.id_for("notes.txt"))

    assert_instance_of FileInfo, info
    assert_equal file, info.path
  end

  # Windows would answer with the file "notes.txt".
  def test_a_name_that_windows_takes_for_another_ones_reaches_no_file
    write("notes.txt.")
    id = session.id_for("notes.txt.")

    assert_equal :missing, FileOrganizer::Operations.stub(:windows?, true) { session.lookup(id).error }
  end

  def test_resolves_a_name_that_is_not_valid_utf8
    not_on :windows, :mac, because: "names are always valid text there"
    name = write_invalid_utf8_name
    info = session.find(session.id_for(name))

    refute_nil info
    assert_equal INVALID_UTF8_NAME, info.name.b
  end

  # The decoded name is joined onto the current directory, so nothing that is
  # not a single path component may get through.
  def test_rejects_ids_that_would_leave_the_directory
    outside = write("secret.txt")
    inner = mkdir("inner")
    write("inner/visible.txt")
    session = Gui::Session.new(inner)

    ["../secret.txt", "..", ".", outside, "sub/../../secret.txt", "visible.txt/..",
     "visible.txt\0"].each do |name|
      assert_nil session.find(session.id_for(name)), "name #{name.inspect} was accepted"
    end
    refute_nil session.find(session.id_for("visible.txt"))
  end

  def test_rejects_ids_that_are_not_ids
    write("notes.txt")
    [nil, 42, "", "notes.txt", "../notes.txt", "a" * 701].each do |id|
      assert_nil session.find(id), "id #{id.inspect} was accepted"
    end
  end

  def test_rejects_subdirectories
    mkdir("sub")
    assert_nil session.find(session.id_for("sub"))
  end

  def test_rejects_missing_files_and_pipes
    File.mkfifo(path("pipe")) unless WINDOWS # which has none
    assert_nil session.find(session.id_for("missing.txt"))
    assert_nil session.find(session.id_for("pipe"))
  end

  def test_accepts_symlinks_including_dangling_ones
    File.symlink(write("target.txt"), path("link"))
    File.symlink(path("nowhere"), path("dangling"))

    assert session.find(session.id_for("link")).symlink?
    assert session.find(session.id_for("dangling")).symlink?
  end

  def test_find_follows_the_current_directory
    other = mkdir("other")
    write("other/inside.txt")
    assert_nil session.find(session.id_for("inside.txt"))

    assert_nil session.change_directory(other)
    assert_equal File.join(other, "inside.txt"), session.find(session.id_for("inside.txt")).path
  end

  # Regression: ids were bare names, so a page still showing the old folder
  # (another tab changed it) deleted a same-named file in the new one.
  def test_an_id_from_before_a_folder_change_is_stale
    write("a.txt")
    other = mkdir("other")
    write("other/a.txt")
    old_id = session.id_for("a.txt")

    assert_nil session.change_directory(other)
    lookup = session.lookup(old_id)
    assert_equal :stale, lookup.error
    assert_nil lookup.info
    refute_equal old_id, session.id_for("a.txt")
  end

  def test_ids_without_a_valid_generation_are_refused
    write("a.txt")
    encoded = Gui.encode_id("a.txt")
    [encoded, ".#{encoded}", "zz.#{encoded}", "1.#{encoded}.x", "-1.#{encoded}", nil, 42].each do |id|
      assert_nil session.find(id), id.inspect
    end
  end
end

class TestGuiSessionListing < Minitest::Test
  include DirectorySessionTest

  def test_lists_the_current_directory
    write("a.txt")
    mkdir("sub")
    listing = session.listing

    assert_equal @dir, listing[:directory]
    assert_equal %w[a.txt], listing[:entries].map(&:name)
    refute listing[:truncated]
  end

  # Only MAX_ENTRIES directory entries are read at all; which ones is up to
  # the filesystem's order, and they are shown sorted.
  def test_caps_the_listing_at_max_entries
    %w[a b c].each { |name| write("#{name}.txt") }
    listing = with_constant(Gui::Session, :MAX_ENTRIES, 2) { session.listing }

    names = listing[:entries].map(&:name)
    assert_equal 2, names.size
    assert_equal names.sort, names
    assert_empty names - %w[a.txt b.txt c.txt]
    assert listing[:truncated]
    assert_equal 5_000, Gui::Session::MAX_ENTRIES
  end

  def test_lists_names_that_are_not_valid_utf8
    not_on :windows, :mac, because: "names are always valid text there"
    write_invalid_utf8_name
    write("apple.txt")

    assert_equal ["apple.txt".b, INVALID_UTF8_NAME], names(session.listing[:entries])
  end

  def test_subdirectories_and_parent
    mkdir("sub")
    write("file.txt")

    assert_equal [%w[sub], false], session.subdirectories
    assert_equal File.dirname(@dir), session.parent
    assert_nil Gui::Session.new("/").parent
  end
end

class TestGuiSessionDetectionCache < Minitest::Test
  include DirectorySessionTest

  def detect_all
    session.listing[:entries].each(&:category)
  end

  def test_second_listing_of_an_unchanged_folder_reads_no_file
    write("a.txt")
    write("image.png", PNG)
    write("empty")
    File.symlink(path("a.txt"), path("link"))

    assert_equal 3, count_file_opens { detect_all }
    assert_equal 0, count_file_opens { detect_all }
  end

  def test_find_reuses_the_detection_from_the_listing
    write("image.png", PNG)
    session.listing

    category = nil
    assert_equal 0, count_file_opens { category = session.find(session.id_for("image.png")).category }
    assert_equal :photo, category
  end

  def test_rewritten_file_with_a_different_size_is_detected_again
    file = write("photo.png", "just some text\n")
    write("other.txt")
    info = session.listing[:entries].find { |entry| entry.name == "photo.png" }
    assert_equal :text, info.category
    assert info.extension_mismatch?

    File.binwrite(file, PNG)
    opens = count_file_opens do
      info = session.listing[:entries].find { |entry| entry.name == "photo.png" }
      info.category
    end

    assert_equal 1, opens
    assert_equal :photo, info.category
    refute info.extension_mismatch?
  end

  def test_rewritten_file_with_the_same_size_is_detected_again
    text = "plain text here\n"
    png = PNG_MAGIC + ("\x00".b * (text.bytesize - PNG_MAGIC.bytesize))
    file = write("image", text)
    assert_equal :text, session.listing[:entries].first.category

    before = File.lstat(file)
    File.binwrite(file, png)
    File.utime(before.atime, before.mtime + 60, file)
    after = File.lstat(file)
    assert_equal [before.ino, before.size], [after.ino, after.size]

    assert_equal :photo, session.listing[:entries].first.category
  end

  def test_file_replaced_by_rename_is_detected_again
    text = "plain text here\n"
    png = PNG_MAGIC + ("\x00".b * (text.bytesize - PNG_MAGIC.bytesize))
    file = write("image", text)
    assert_equal :text, session.listing[:entries].first.category

    File.rename(write("incoming", png), file)

    assert_equal :photo, session.listing[:entries].first.category
  end

  def test_changing_directory_forgets_detections
    write("a.txt")
    other = mkdir("other")
    detect_all

    assert_nil session.change_directory(other)
    assert_nil session.change_directory(@dir)
    assert_equal 1, count_file_opens { detect_all }
  end

  def test_detection_memory_is_bounded
    %w[a b c d e].each { |name| write("#{name}.txt") }
    with_constant(Gui::Session, :MAX_DETECTIONS, 2) { detect_all }

    assert_operator session.instance_variable_get(:@detections).size, :<=, 2
  end
end

class TestGuiSessionChangeDirectory < Minitest::Test
  include DirectorySessionTest

  def test_changes_to_an_expanded_path
    other = mkdir("other")
    assert_nil session.change_directory(File.join(@dir, "other", "..", "other"))
    assert_equal other, session.directory
  end

  def test_missing_directory_is_an_error_and_keeps_the_current_one
    missing = path("missing")
    assert_equal "does not exist: #{missing}", session.change_directory(missing)
    assert_equal @dir, session.directory
  end

  def test_file_is_an_error_and_keeps_the_current_one
    file = write("a.txt")
    assert_equal "not a directory: #{file}", session.change_directory(file)
    assert_equal @dir, session.directory
  end

  def test_unreadable_directory_is_an_error
    dir = mkdir("locked")
    without_permissions(dir, 0o000) do
      assert_equal "directory is not readable: #{dir}", session.change_directory(dir)
    end
    assert_equal @dir, session.directory
  end

  # Regression: File.expand_path raises ArgumentError for an unknown user.
  def test_unknown_user_home_is_an_error_rather_than_an_exception
    error = session.change_directory("~no_such_user_file_organizer_test")

    assert_kind_of String, error
    assert_includes error, "no_such_user_file_organizer_test"
    assert_equal @dir, session.directory
  end

  def test_a_failed_change_keeps_what_is_known_about_the_files
    write("a.txt")
    session.listing[:entries].each(&:category)
    session.change_directory(path("missing"))

    assert_equal 0, count_file_opens { session.listing[:entries].each(&:category) }
  end
end

class TestGuiSessionModes < Minitest::Test
  include DirectorySessionTest

  def test_defaults_allow_changes
    refute session.read_only?
    refute session.dry_run?
    assert_equal :general, session.mode
  end

  def test_dry_run
    session = Gui::Session.new(@dir, dry_run: true)
    assert session.dry_run?
    refute session.read_only?
  end

  def test_read_only_wins_over_dry_run
    session = Gui::Session.new(@dir, read_only: true, dry_run: true)
    assert session.read_only?
    refute session.dry_run?
  end
end

class TestFileInfoSafety < Minitest::Test
  include DirectorySessionTest

  def test_plain_text_file_is_openable
    assert FileInfo.new(write("notes.txt")).openable?
  end

  def test_symlink_is_never_openable
    File.symlink(write("notes.txt"), path("link.txt"))
    refute FileInfo.new(path("link.txt")).openable?
  end

  def test_launchable_extension_is_not_openable_whatever_its_case
    %w[launcher.desktop launcher.DESKTOP shortcut.LnK run.Bat].each do |name|
      info = FileInfo.new(write(name, "[Desktop Entry]\nExec=sh\n"))
      assert info.launchable_extension?, name
      refute info.openable?, name
    end
  end

  def test_files_with_the_executable_bit_are_not_openable
    not_on :windows, because: "Windows has no permission bits"
    script = write("tool.txt", "plain text\n")
    File.chmod(0o755, script)
    refute FileInfo.new(script).openable?
  end

  def test_executables_are_not_openable
    refute FileInfo.new(write("binary.dat", "\x7FELF\x02\x01\x01".b + ("\x00".b * 32))).openable?
  end

  # Regression: an extension made of bytes that are not valid UTF-8 must not
  # make the mismatch check raise.
  def test_extension_mismatch_tolerates_invalid_utf8_in_the_extension
    not_on :mac, because: "names are always valid text there"
    file = File.join(@dir, "photo.pn\xFFg".b)
    File.binwrite(file, "just some text\n")
    name = Dir.children(@dir).first
    info = FileInfo.new(File.join(@dir, name))

    refute info.extension_mismatch?
    refute TypeDetector.extension_mismatch?(File.join(@dir, name), info.detection)
    refute TypeDetector.extension_mismatch?(file, info.detection)
  end

  def test_extension_mismatch_still_works_for_an_invalid_utf8_base_name
    not_on :mac, because: "names are always valid text there"
    File.binwrite(File.join(@dir, "bad\xFF.png".b), "just some text\n")
    info = FileInfo.new(File.join(@dir, Dir.children(@dir).first))

    assert info.extension_mismatch?
    assert TypeDetector.extension_mismatch?(info.path, info.detection)
  end
end
