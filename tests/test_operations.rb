# frozen_string_literal: true

require_relative "helper"
require "minitest/mock"

# Operations is the shared core behind both front ends, so these tests call
# it directly: no prompts, just a Result for every outcome.

# Makes unlink(2) fail for some names, as it does in a folder the user may
# not remove files from.
module UnlinkRefusal
  def refusing_to_unlink(*names, &block)
    unlink = File.method(:unlink)
    refusing = ->(name) { names.include?(name) ? raise(Errno::EACCES, name) : unlink.call(name) }
    File.stub(:unlink, refusing, &block)
  end
end

class TestOperationsRename < Minitest::Test
  include OrganizerTest
  include UnlinkRefusal

  # Regression: the new name was linked first and stayed when the old one
  # could not be dropped — two names for one file, reported as a failure.
  def test_a_rename_that_cannot_drop_the_old_name_takes_the_new_one_back
    file = write("before.txt", "content\n")
    result = refusing_to_unlink(file) { Operations.rename(file, "after.txt") }

    assert result.error?
    assert_equal file, result.path
    assert_includes result.message, "Rename failed"
    assert_equal ["before.txt"], Dir.children(@dir)
    assert_equal "content\n", File.read(file)
  end

  def test_renames_a_file_and_returns_the_new_path
    file = write("before.txt", "content\n")
    result = Operations.rename(file, "after.txt")

    assert result.ok?
    assert_equal path("after.txt"), result.path
    assert_equal "content\n", File.read(path("after.txt"))
    refute_path_exists file
  end

  def test_check_is_ready_and_touches_nothing
    file = write("before.txt")
    check = Operations.check_rename(file, "after.txt")

    assert check.ready?
    assert_equal file, check.path
    assert_equal path("after.txt"), check.target
    assert_equal false, check.exists
    assert_path_exists file
    refute_path_exists path("after.txt")
  end

  def test_rejects_invalid_names_without_touching_the_disk
    file = write("before.txt")
    names = [
      "", ".", "..", "a/b", "../escaped.txt", "nul\0byte", "bell\a.txt", "del\x7F.txt",
      "line\nbreak", "esc\e[31m", "next\u0085line", "csi\u009B31m", "x" * 256, nil
    ]
    names.each do |name|
      [Operations.check_rename(file, name), Operations.rename(file, name)].each do |result|
        assert result.error?, name.inspect
        assert_equal file, result.path
        assert_includes result.message, "Invalid name"
      end
    end
    assert_equal [File.basename(file)], Dir.children(@dir)
  end

  # Regression: valid_filename? used to run /\p{Cc}/ on the name itself, which
  # raises ArgumentError ("invalid byte sequence in UTF-8") for a name that is
  # not valid UTF-8. The checks are byte-wise now, so such a name is judged
  # on its bytes instead of crashing the caller.
  def test_names_that_are_not_valid_utf8_are_judged_byte_wise
    file = write("before.txt")
    rejected = ["caf\xE9\n.txt", "\xFF\x01".b, "c1\xC2\x9B[31m".b, "\xC2\x85".b]
    rejected.each do |name|
      result = Operations.check_rename(file, name)
      assert result.error?, name.inspect
    end
    assert Operations.check_rename(file, "caf\xE9.txt").ready?
  end

  def test_a_file_can_be_given_a_name_that_is_not_valid_utf8
    not_on :mac, because: "names are always valid text there"
    file = write("before.txt")
    accepted = "caf\xE9.txt"
    refute accepted.valid_encoding?
    result = Operations.rename(file, accepted)
    assert result.ok?, result.message
    assert File.file?(File.join(@dir, accepted))
  end

  # C1 controls are U+0080..U+009F, i.e. \xC2 followed by \x80..\x9F in
  # UTF-8. Other characters that share the \xC2 lead byte are ordinary text.
  def test_only_c1_controls_are_rejected_among_two_byte_characters
    ["price£.txt", "no\u00A0break", "¿.txt", "Â.txt", "Ÿ.txt"].each do |name|
      assert Operations.valid_filename?(name), name.inspect
    end
    ["\u0080", "a\u009Fb", "Â\u0080"].each do |name|
      refute Operations.valid_filename?(name), name.inspect
    end
  end

  def test_refuses_to_replace_an_existing_file
    file = write("before.txt")
    write("taken.txt", "do not lose me\n")
    [Operations.check_rename(file, "taken.txt"), Operations.rename(file, "taken.txt")].each do |result|
      assert result.conflict?
      assert_equal file, result.path
      assert_includes result.message, "taken.txt"
    end

    assert_equal "do not lose me\n", File.read(path("taken.txt"))
    assert_path_exists file
  end

  def test_refuses_to_replace_a_symlink_live_or_dangling
    file = write("before.txt")
    outside = write("outside/target.txt", "outside\n")
    File.symlink(outside, path("live-link"))
    File.symlink(path("nowhere"), path("dangling-link"))

    ["live-link", "dangling-link"].each do |name|
      assert Operations.check_rename(file, name).conflict?, name
      assert Operations.rename(file, name).conflict?, name
      assert File.symlink?(path(name)), name
    end
    assert_equal "outside\n", File.read(outside)
    assert_path_exists file
  end

  # A case-insensitive volume shows one file under both "notes.txt" and
  # "Notes.txt", so File.identical? is true for the pair. A hard link gives
  # exactly that picture on a case-sensitive filesystem. Such a rename is a
  # rename of the file onto itself, not a collision with another file.
  def test_a_name_that_is_the_same_file_is_not_a_collision
    file = write("notes.txt", "keep me\n")
    File.link(file, path("Notes.txt")) unless File.exist?(path("Notes.txt"))
    assert File.identical?(file, path("Notes.txt"))

    check = Operations.check_rename(file, "Notes.txt")
    assert check.ready?, check.message

    result = Operations.rename(file, "Notes.txt")
    assert result.ok?, result.message
    assert_equal path("Notes.txt"), result.path
    assert_equal "keep me\n", File.read(path("Notes.txt"))
  end

  def test_case_only_rename_on_a_case_sensitive_filesystem
    file = write("notes.txt", "keep me\n")
    result = Operations.rename(file, "Notes.txt")

    assert result.ok?, result.message
    assert_equal path("Notes.txt"), result.path
    assert_equal ["Notes.txt"], Dir.children(@dir)
  end

  def test_dry_run_reports_without_renaming
    file = write("before.txt")
    result = Operations.rename(file, "after.txt", dry_run: true)

    assert result.ok?
    assert_equal file, result.path
    assert result.message.start_with?("[dry run] would"), result.message
    assert_includes result.message, "rename"
    assert_path_exists file
    refute_path_exists path("after.txt")
  end

  def test_dry_run_still_refuses_what_a_real_rename_would
    file = write("before.txt")
    write("taken.txt")

    assert Operations.rename(file, "taken.txt", dry_run: true).conflict?
    assert Operations.rename(file, "a/b", dry_run: true).error?
  end

  def test_renames_a_symlink_and_not_its_target
    target = write("target.txt", "target content\n")
    File.symlink(target, path("link"))
    result = Operations.rename(path("link"), "renamed-link")

    assert result.ok?, result.message
    assert File.symlink?(path("renamed-link"))
    refute File.symlink?(path("link"))
    assert_equal "target content\n", File.read(target)
  end

  # An existing name with a control character in it is a single path
  # component, so the file can still be renamed to something clean.
  def test_a_file_with_an_odd_character_in_its_name_can_be_cleaned_up
    file = write("odd#{GARBLING}.txt", "content\n")
    result = Operations.rename(file, "clean.txt")

    assert result.ok?, result.message
    assert_equal "content\n", File.read(path("clean.txt"))
    refute_path_exists file
  end

  # Regression: File.identical? follows links, so a symlink and its target
  # counted as "the same file", the collision check was skipped, and the
  # rename replaced the target with a link to itself — its content gone.
  def test_renaming_a_symlink_onto_the_name_of_its_own_target_is_a_conflict
    target = write("a.txt", "precious\n")
    File.symlink(target, path("link"))
    result = Operations.rename(path("link"), "a.txt")

    assert result.conflict?, result.inspect
    refute File.symlink?(target)
    assert_equal "precious\n", File.read(target)
    assert File.symlink?(path("link"))
  end

  def test_renaming_a_file_onto_a_symlink_that_points_at_it_is_a_conflict
    file = write("a.txt", "content\n")
    File.symlink(file, path("link"))
    result = Operations.rename(file, "link")

    assert result.conflict?, result.inspect
    assert File.symlink?(path("link"))
    assert_equal "content\n", File.read(file)
  end

  # Two hard links are two names for one file; renaming one onto the other
  # used to report success while nothing happened.
  def test_renaming_a_file_onto_another_hard_link_to_it_is_a_conflict
    file = write("a.txt", "content\n")
    File.link(file, path("b.txt"))
    result = Operations.rename(file, "b.txt")

    assert result.conflict?, result.inspect
    assert_equal %w[a.txt b.txt], Dir.children(@dir).sort
  end

  def test_renaming_to_the_same_name_does_nothing
    file = write("a.txt")
    result = Operations.rename(file, "a.txt")

    assert result.ok?
    assert_equal file, result.path
    assert_includes result.message, "nothing to do"
  end

  def test_missing_source_is_an_error_not_an_exception
    result = Operations.rename(path("missing.txt"), "after.txt")

    assert result.error?
    assert_equal path("missing.txt"), result.path
    assert_includes result.message, "Rename failed"
    refute_path_exists path("after.txt")
  end
end

class TestOperationsTransfer < Minitest::Test
  include OrganizerTest
  include UnlinkRefusal

  def setup
    super
    @source = write("src/report.txt", "payload\n")
    @destination = mkdir("dest")
    @target = File.join(@destination, "report.txt")
  end

  def test_check_is_ready_for_a_free_name_and_touches_nothing
    check = Operations.check_transfer(@source, @destination)

    assert check.ready?
    assert_equal @source, check.path
    assert_equal @target, check.target
    assert_equal false, check.exists
    refute_path_exists @target
  end

  def test_missing_destination
    result = Operations.check_transfer(@source, path("no/such/dir"))

    assert result.missing?
    assert_equal @source, result.path
    assert result.message.start_with?("Does not exist"), result.message
    refute_path_exists path("no")
  end

  def test_unwritable_destination
    File.chmod(0o555, @destination)
    begin
      %i[copy move].each do |operation|
        result = Operations.transfer(@source, @destination, operation)
        assert result.error?, operation.to_s
        assert result.message.start_with?("Directory is not writable"), result.message
      end
    ensure
      File.chmod(0o755, @destination)
    end
    assert_path_exists @source
    refute_path_exists @target
  end

  def test_destination_that_is_not_a_directory
    result = Operations.copy(@source, @source)

    assert result.error?
    assert result.message.start_with?("Not a directory"), result.message
    assert_equal "payload\n", File.read(@source)
  end

  # File.expand_path raises ArgumentError for "~user" when the user does not
  # exist; that must come back as an :error, not escape as an exception.
  def test_home_of_an_unknown_user_as_destination
    destination = "~file_organizer_no_such_user_#{Process.pid}"
    [Operations.check_transfer(@source, destination), Operations.move(@source, destination)].each do |result|
      assert result.error?
      assert_equal @source, result.path
      refute_empty result.message
    end
    assert_path_exists @source
  end

  def test_same_file_is_a_no_op
    source_dir = File.dirname(@source)
    results = [
      Operations.check_transfer(@source, source_dir),
      Operations.copy(@source, source_dir),
      Operations.move(@source, source_dir),
      Operations.move(@source, "#{source_dir}/", overwrite: true)
    ]
    results.each do |result|
      assert result.ok?
      assert_equal @source, result.path
      assert_includes result.message, "same file"
    end
    assert_equal "payload\n", File.read(@source)
    assert_equal ["report.txt"], Dir.children(source_dir)
  end

  # Regression: FileUtils.cp follows a symbolic link at the destination, so a
  # link planted there sent the write wherever it pointed. Not even an
  # explicit overwrite may write through one.
  def test_symlink_at_the_target_is_refused_even_with_overwrite
    outside = write("outside/precious.txt", "must survive\n")
    File.symlink(outside, @target)

    %i[copy move].each do |operation|
      [false, true].each do |overwrite|
        result = Operations.transfer(@source, @destination, operation, overwrite: overwrite)
        assert result.error?, "#{operation} overwrite=#{overwrite}"
        assert_equal @source, result.path
        assert_includes result.message, "symbolic link"
      end
    end
    assert Operations.check_transfer(@source, @destination, overwrite: true).error?

    assert_equal "must survive\n", File.read(outside)
    assert File.symlink?(@target)
    assert_equal outside, File.readlink(@target)
    assert_equal "payload\n", File.read(@source)
  end

  def test_dangling_symlink_at_the_target_is_refused
    File.symlink(path("outside/not-yet.txt"), @target)
    result = Operations.copy(@source, @destination, overwrite: true)

    assert result.error?
    assert_includes result.message, "symbolic link"
    refute_path_exists path("outside/not-yet.txt")
    assert File.symlink?(@target)
  end

  def test_directory_at_the_target_is_refused
    FileUtils.mkdir_p(@target)

    %i[copy move].each do |operation|
      result = Operations.transfer(@source, @destination, operation, overwrite: true)
      assert result.error?, operation.to_s
      assert_includes result.message, "is a directory"
    end
    assert File.directory?(@target)
    assert_empty Dir.children(@target)
    assert_path_exists @source
  end

  def test_existing_file_is_a_conflict_without_overwrite
    File.binwrite(@target, "original\n")

    check = Operations.check_transfer(@source, @destination)
    assert check.conflict?
    assert_equal @source, check.path
    assert_includes check.message, "report.txt already exists"

    %i[copy move].each do |operation|
      assert Operations.transfer(@source, @destination, operation).conflict?, operation.to_s
      assert Operations.transfer(@source, @destination, operation, dry_run: true).conflict?, operation.to_s
    end
    assert_equal "original\n", File.read(@target)
    assert_equal "payload\n", File.read(@source)
  end

  def test_check_with_overwrite_is_ready_and_says_the_target_exists
    File.binwrite(@target, "original\n")
    check = Operations.check_transfer(@source, @destination, overwrite: true)

    assert check.ready?
    assert_equal true, check.exists
    assert_equal @target, check.target
    assert_equal "original\n", File.read(@target)
  end

  def test_copy_with_overwrite_replaces_a_regular_file
    File.binwrite(@target, "original, and longer than the payload\n")
    result = Operations.copy(@source, @destination, overwrite: true)

    assert result.ok?, result.message
    assert_equal @source, result.path
    assert_equal "payload\n", File.read(@target)
    assert_equal "payload\n", File.read(@source)
  end

  def test_move_with_overwrite_replaces_a_regular_file
    File.binwrite(@target, "original\n")
    result = Operations.move(@source, @destination, overwrite: true)

    assert result.ok?, result.message
    assert_nil result.path
    assert_equal "payload\n", File.read(@target)
    refute_path_exists @source
  end

  def test_move_returns_nil_and_removes_the_source
    result = Operations.move(@source, @destination)

    assert result.ok?, result.message
    assert_nil result.path
    assert_includes result.message, @target
    refute_path_exists @source
    assert_equal "payload\n", File.read(@target)
  end

  def test_copy_keeps_the_source_and_returns_its_path
    result = Operations.copy(@source, @destination)

    assert result.ok?, result.message
    assert_equal @source, result.path
    assert_equal "payload\n", File.read(@source)
    assert_equal "payload\n", File.read(@target)
  end

  def test_only_regular_files_can_be_transferred
    link_target = write("src/real.txt", "real\n")
    link = path("src/link.txt")
    File.symlink(link_target, link)
    directory = mkdir("src/subdir")

    [link, directory].each do |source|
      %i[copy move].each do |operation|
        result = Operations.transfer(source, @destination, operation, overwrite: true)
        assert result.error?, "#{operation} #{source}"
        assert_equal source, result.path
        assert_includes result.message, "Only regular files"
      end
    end
    assert File.symlink?(link)
    assert_equal "real\n", File.read(link_target)
    assert File.directory?(directory)
    assert_empty Dir.children(@destination)
  end

  def test_missing_source_is_an_error_not_an_exception
    missing = path("src/missing.txt")
    [Operations.check_transfer(missing, @destination), Operations.move(missing, @destination)].each do |result|
      assert result.error?
      assert_equal missing, result.path
      assert_includes result.message, "Cannot use that file"
    end
    assert_empty Dir.children(@destination)
  end

  def test_copy_preserves_mode_and_mtime_but_strips_setuid
    File.chmod(0o4755, @source)
    skip "filesystem refused the set-user-ID bit" unless File.stat(@source).setuid?
    stamp = Time.now - 7200
    File.utime(stamp, stamp, @source)

    result = Operations.copy(@source, @destination)
    assert result.ok?, result.message

    stat = File.stat(@target)
    assert_equal 0o755, stat.mode & 0o7777
    refute stat.setuid?
    refute stat.setgid?
    assert_equal stamp.to_i, stat.mtime.to_i
    assert_equal 0o4755, File.stat(@source).mode & 0o7777
  end

  def test_copy_over_an_existing_file_takes_the_source_mode
    File.chmod(0o640, @source)
    mode = File.stat(@source).mode & 0o7777 # not 0o640 on Windows, which only knows read-only
    File.binwrite(@target, "original\n")
    File.chmod(0o666, @target)

    assert Operations.copy(@source, @destination, overwrite: true).ok?
    assert_equal mode, File.stat(@target).mode & 0o7777
  end

  def test_dry_run_reports_without_transferring
    %i[copy move].each do |operation|
      result = Operations.transfer(@source, @destination, operation, dry_run: true)

      assert result.ok?, operation.to_s
      assert_equal @source, result.path
      assert result.message.start_with?("[dry run] would #{operation}"), result.message
    end
    assert_equal "payload\n", File.read(@source)
    refute_path_exists @target
  end

  def test_dry_run_overwrite_leaves_the_existing_file_alone
    File.binwrite(@target, "original\n")
    result = Operations.move(@source, @destination, overwrite: true, dry_run: true)

    assert result.ok?
    assert_equal @source, result.path
    assert result.message.start_with?("[dry run] would"), result.message
    assert_equal "original\n", File.read(@target)
    assert_path_exists @source
  end

  # A symbolic link can appear at the target between the check and the
  # write. Simulate that race by skipping the check: the copy is written to a
  # fresh temporary file and renamed over the name, which replaces the link
  # itself and never writes to what it points at.
  def test_copy_does_not_follow_a_symlink_planted_after_the_check
    outside = write("outside/precious.txt", "must survive\n")
    File.symlink(outside, @target)

    result = Operations.stub(:target_error, nil) do
      Operations.copy(@source, @destination, overwrite: true)
    end

    assert result.ok?, result.message
    assert_equal "must survive\n", File.read(outside)
    refute File.symlink?(@target)
    assert_equal "payload\n", File.read(@target)
  end

  # Without overwrite consent a name taken after the check must not be
  # replaced: the copy is put in place with link(2), which refuses.
  def test_copy_does_not_replace_a_file_created_after_the_check
    result = Operations.stub(:present?, false) do
      File.binwrite(@target, "arrived meanwhile\n")
      Operations.copy(@source, @destination)
    end

    assert result.error?, result.message
    assert_equal "arrived meanwhile\n", File.read(@target)
    assert_empty Dir.children(@destination).grep(/\.part\z/), "the temporary file is cleaned up"
  end

  # An interrupted copy must leave neither a partial file under the real
  # name nor a stray temporary file.
  def test_a_copy_that_fails_midway_leaves_nothing_behind
    File.binwrite(@target, "original\n")
    result = IO.stub(:copy_stream, ->(*) { raise Errno::ENOSPC }) do
      Operations.copy(@source, @destination, overwrite: true)
    end

    assert result.error?
    assert_includes result.message, "Copy failed"
    assert_equal "original\n", File.read(@target)
    assert_equal ["report.txt"], Dir.children(@destination)
  end

  # A named pipe at the target name used to pass the check, and the copy
  # then blocked forever opening it for writing.
  def test_a_fifo_at_the_target_is_refused_even_with_overwrite
    not_on :windows, because: "Windows has no named pipes"
    File.mkfifo(@target)
    check = Operations.check_transfer(@source, @destination, overwrite: true)

    assert check.error?, check.inspect
    assert_includes check.message, "not a regular file"
    assert File.pipe?(@target)
  end

  # Makes link(2) and rename(2) of the source fail as they do across
  # filesystems, while leaving the copy's own temporary file alone.
  def across_filesystems(&block)
    link = File.method(:link)
    rename = File.method(:rename)
    cross = lambda do |original|
      ->(from, to) { from == @source ? raise(Errno::EXDEV) : original.call(from, to) }
    end
    File.stub(:link, cross.call(link)) { File.stub(:rename, cross.call(rename), &block) }
  end

  # link(2) and rename(2) cannot cross filesystems; the move then falls back
  # to the copy and removes the source only afterwards.
  def test_move_across_filesystems_falls_back_to_copy_and_unlink
    File.chmod(0o640, @source)
    stamp = Time.now - 3600
    File.utime(stamp, stamp, @source)
    source_inode = File.stat(@source).ino
    mode = File.stat(@source).mode & 0o7777

    result = across_filesystems { Operations.move(@source, @destination) }

    assert result.ok?, result.message
    assert_nil result.path
    refute_path_exists @source
    assert_equal "payload\n", File.read(@target)
    assert_equal mode, File.stat(@target).mode & 0o7777
    assert_equal stamp.to_i, File.mtime(@target).to_i
    refute_equal source_inode, File.stat(@target).ino, "the fallback copy really ran"
  end

  # Reports every fsync(2) of the block's thread to a hook, which may raise in
  # its place.
  module FsyncHook
    def fsync
      Thread.current[:fsync_hook]&.call(self)
      super
    end
  end
  File.prepend(FsyncHook)

  def on_fsync(hook)
    Thread.current[:fsync_hook] = hook
    yield
  ensure
    Thread.current[:fsync_hook] = nil
  end

  # What a power cut may not take: the bytes of the copy first, then its name,
  # and only then may the original go.
  def test_a_move_across_filesystems_is_on_disk_before_the_source_is_removed
    not_on :windows, because: "Windows cannot flush a folder to the disk"
    flushed = []
    look = lambda do |file|
      assert_path_exists @source
      flushed << [file.stat.ftype, file.stat.file? ? File.read(file.path) : Dir.children(file.path)]
    end
    result = across_filesystems { on_fsync(look) { Operations.move(@source, @destination) } }

    assert result.ok?, result.message
    assert_equal [["file", "payload\n"], ["directory", ["report.txt"]]], flushed
    refute_path_exists @source
  end

  # A new folder is itself a name in its parent, and as easily lost.
  def test_new_folders_are_on_disk_before_the_source_is_removed
    not_on :windows, because: "Windows cannot flush a folder to the disk"
    flushed = []
    look = lambda do |file|
      assert_path_exists @source
      flushed << file.path if file.stat.directory?
    end
    agreed = [path("dest/2026"), path("dest/2026/Holiday")]
    result = across_filesystems do
      on_fsync(look) { Operations.move(@source, agreed.last, create_folders: agreed) }
    end

    assert result.ok?, result.message
    assert_equal [@destination, path("dest/2026"), path("dest/2026/Holiday")], flushed
    refute_path_exists @source
  end

  def test_a_new_folder_that_cannot_be_flushed_is_dropped_and_the_source_kept
    not_on :windows, because: "Windows cannot flush a folder to the disk"
    broken = ->(file) { raise Errno::EIO if file.stat.directory? }
    result = on_fsync(broken) { Operations.move(@source, path("dest/2026"), create_folders: [path("dest/2026")]) }

    assert result.error?, result.inspect
    assert_empty Dir.children(@destination)
    assert_equal "payload\n", File.read(@source)
  end

  def test_a_copy_that_cannot_be_flushed_is_dropped_and_the_source_kept
    broken = ->(file) { raise Errno::EIO if file.stat.file? }
    result = across_filesystems { on_fsync(broken) { Operations.move(@source, @destination) } }

    assert result.error?
    assert_equal @source, result.path
    assert_equal "payload\n", File.read(@source)
    assert_empty Dir.children(@destination)
  end

  def test_a_folder_that_cannot_be_flushed_keeps_the_source
    not_on :windows, because: "Windows cannot flush a folder to the disk"
    [Errno::EIO, Errno::ENOENT].each do |error|
      broken = ->(file) { raise error if file.stat.directory? }
      result = across_filesystems do
        on_fsync(broken) { Operations.move(@source, @destination, overwrite: true) }
      end

      assert result.error?, error.name
      assert_includes result.message, "copied to #{@target}, but the original could not be removed"
      assert_equal "payload\n", File.read(@source)
    end
  end

  # Not every system or filesystem has such a thing as flushing a folder.
  def test_a_folder_that_has_no_flush_does_not_stop_the_move
    unsupported = ->(file) { raise Errno::EINVAL if file.stat.directory? }
    result = across_filesystems { on_fsync(unsupported) { Operations.move(@source, @destination) } }

    assert result.ok?, result.message
    refute_path_exists @source
    assert_equal "payload\n", File.read(@target)
  end

  def test_a_move_that_cannot_drop_the_old_name_takes_the_new_one_back
    result = refusing_to_unlink(@source) { Operations.move(@source, @destination) }

    assert result.error?
    assert_equal @source, result.path
    assert_includes result.message, "Move failed"
    assert_empty Dir.children(@destination)
    assert_equal "payload\n", File.read(@source)
  end

  # Once the old name is gone the new one is all that is left of the file, so
  # taking it back would destroy it.
  def test_a_move_whose_old_name_vanished_meanwhile_keeps_the_new_one
    unlink = File.method(:unlink)
    vanished = ->(name) { unlink.call(name) && raise(Errno::ENOENT, name) }
    result = File.stub(:unlink, vanished) { Operations.move(@source, @destination) }

    assert result.ok?, result.message
    assert_equal "payload\n", File.read(@target)
  end

  def test_taking_a_move_back_never_removes_a_file_that_replaced_the_new_name
    unlink = File.method(:unlink)
    replaced = lambda do |name|
      unlink.call(@target)
      File.binwrite(@target, "someone else's\n")
      raise Errno::EACCES, name
    end
    result = File.stub(:unlink, replaced) { Operations.move(@source, @destination) }

    assert result.error?
    assert_equal "someone else's\n", File.read(@target)
    assert_equal "payload\n", File.read(@source)
  end

  def test_a_move_that_cannot_be_taken_back_says_both_names_are_one_file
    result = refusing_to_unlink(@source, @target) { Operations.move(@source, @destination) }

    assert result.error?
    assert_includes result.message, "#{@target} is now a second name for the same file"
    assert File.identical?(@source, @target)
  end

  # Here the new file is a complete copy of its own, so it stays — but the
  # outcome must not read as if nothing had happened.
  def test_a_move_across_filesystems_that_cannot_remove_the_source_says_so
    result = across_filesystems do
      refusing_to_unlink(@source) { Operations.move(@source, @destination) }
    end

    assert result.error?
    assert_equal @source, result.path
    assert_includes result.message, "copied to #{@target}, but the original could not be removed"
    assert_equal "payload\n", File.read(@source)
    assert_equal "payload\n", File.read(@target)
  end

  def test_failed_cross_filesystem_copy_keeps_the_source
    result = across_filesystems do
      Operations.stub(:copy_bytes, ->(*, **) { raise Errno::ENOSPC }) do
        Operations.move(@source, @destination)
      end
    end

    assert result.error?
    assert_equal @source, result.path
    assert_includes result.message, "Move failed"
    assert_equal "payload\n", File.read(@source)
  end
end

class TestOperationsDelete < Minitest::Test
  include OrganizerTest

  def test_deletes_a_file
    file = write("gone.txt")
    result = Operations.delete(file)

    assert result.ok?
    assert_nil result.path
    assert_includes result.message, "gone.txt"
    refute_path_exists file
  end

  def test_deleting_a_symlink_removes_only_the_link
    target = write("target.txt", "still here\n")
    File.symlink(target, path("link"))
    result = Operations.delete(path("link"))

    assert result.ok?
    assert_nil result.path
    refute File.symlink?(path("link"))
    assert_equal "still here\n", File.read(target)
  end

  def test_dry_run_reports_without_deleting
    file = write("keep.txt")
    result = Operations.delete(file, dry_run: true)

    assert result.ok?
    assert_equal file, result.path
    assert result.message.start_with?("[dry run] would delete"), result.message
    assert_path_exists file
  end

  def test_missing_file_is_an_error_not_an_exception
    result = Operations.delete(path("missing.txt"))

    assert result.error?
    assert_equal path("missing.txt"), result.path
    assert_includes result.message, "Delete failed"
  end

  def test_does_not_delete_a_directory
    directory = mkdir("subdir")
    write("subdir/inside.txt")
    result = Operations.delete(directory)

    assert result.error?
    assert_path_exists File.join(directory, "inside.txt")
  end
end

class TestOperationsNames < Minitest::Test
  include OrganizerTest

  def test_ordinary_names_are_valid_and_single_components
    ["notes.txt", ".hidden", "with space.txt", "café.txt", "-leading-dash", "x" * 255, "..."].each do |name|
      assert Operations.valid_filename?(name), name.inspect
      assert Operations.single_component?(name), name.inspect
    end
  end

  # An existing name may hold control characters (the filesystem allows
  # them); refusing to touch it would mean refusing to help clean it up. A
  # new name may not.
  def test_existing_names_with_control_characters_are_single_components_but_not_valid_new_names
    ["bell\a.txt", "line\nbreak", "esc\e[31m", "del\x7F", "tab\t", "next\u0085line", "\xFF\x01".b].each do |name|
      assert Operations.single_component?(name), name.inspect
      refute Operations.valid_filename?(name), name.inspect
    end
  end

  def test_traversal_and_separators_are_neither
    ["", ".", "..", "a/b", "/", "../x", "nul\0byte", "x" * 256, "é" * 128].each do |name|
      refute Operations.single_component?(name), name.inspect
      refute Operations.valid_filename?(name), name.inspect
    end
  end

  def test_a_backslash_is_never_valid_in_a_new_name
    refute Operations.valid_filename?("a\\b")
    if File::ALT_SEPARATOR
      refute Operations.single_component?("a\\b")
    else
      assert Operations.single_component?("a\\b")
    end
  end

  def test_non_strings_are_neither
    [nil, :name, 42, ["a"]].each do |name|
      refute Operations.single_component?(name), name.inspect
      refute Operations.valid_filename?(name), name.inspect
    end
  end

  def test_names_that_are_not_valid_utf8_do_not_raise
    name = "caf\xE9.txt"
    refute name.valid_encoding?
    assert Operations.single_component?(name)
    assert Operations.valid_filename?(name)
    assert Operations.valid_filename?(name.b)
    refute Operations.valid_filename?("#{name}\n")
  end
end

class TestOperationsResult < Minitest::Test
  PREDICATES = { ok: :ok?, ready: :ready?, conflict: :conflict?, error: :error? }.freeze

  def test_each_predicate_matches_only_its_own_status
    PREDICATES.each_key do |status|
      result = FileOrganizer::Operations::Result.new(status: status, path: "/x")
      PREDICATES.each do |other, predicate|
        assert_equal status == other, result.public_send(predicate), "#{status} #{predicate}"
      end
    end
  end

  def test_an_unknown_status_matches_no_predicate
    result = FileOrganizer::Operations::Result.new(status: :something_else)
    PREDICATES.each_value { |predicate| refute result.public_send(predicate), predicate }
  end

  def test_fields_are_keyword_initialised
    result = FileOrganizer::Operations::Result.new(status: :ready, path: "/a", target: "/b/a", exists: true)

    assert_equal "/a", result.path
    assert_equal "/b/a", result.target
    assert_equal true, result.exists
    assert_nil result.message
  end
end

# Creating the destination folder of a copy or move: refused until asked for,
# and undone when the copy or move does not work out.
class TestOperationsNewFolder < Minitest::Test
  include OrganizerTest
  include UnlinkRefusal

  def setup
    super
    @source = write("src/report.txt", "payload\n")
    @new = path("new")
    @nested = path("new/2026/Holiday")
    @levels = [@new, path("new/2026"), @nested]
  end

  # Everything +folder+ takes, as a caller agrees to it.
  def every_level(folder)
    { create_folders: Operations.missing_folders(folder) }
  end

  def test_a_missing_folder_is_reported_with_every_folder_it_takes
    check = Operations.check_transfer(@source, @nested)

    assert check.missing?, check.inspect
    assert_equal @levels, check.folders
    assert_equal "Does not exist: #{@nested}", check.message
    refute_path_exists @new
  end

  def test_nothing_is_created_unless_asked_for
    %i[copy move].each do |operation|
      [{}, { overwrite: true }, { dry_run: true }].each do |options|
        result = Operations.transfer(@source, @new, operation, **options)
        assert result.missing?, "#{operation} #{options}"
        assert_equal @source, result.path
      end
    end
    refute_path_exists @new
    assert_equal "payload\n", File.read(@source)
  end

  def test_creates_one_folder_when_asked_to
    result = Operations.copy(@source, @new, create_folders: [@new])

    assert result.ok?, result.message
    assert_equal "payload\n", File.read(path("new/report.txt"))
    assert_path_exists @source
  end

  def test_creates_every_level_that_is_missing
    result = Operations.move(@source, @nested, create_folders: @levels)

    assert result.ok?, result.message
    assert_equal "payload\n", File.read(File.join(@nested, "report.txt"))
    refute_path_exists @source
  end

  # A disk unmounted while the question was open must not have its whole tree
  # built anew under the empty mount point.
  def test_a_folder_nobody_agreed_to_is_not_created
    [[@nested], [path("new/2026"), @nested], [@new], [], [path("other")]].each do |agreed|
      result = Operations.move(@source, @nested, create_folders: agreed)
      assert result.missing?, agreed.inspect
      assert_equal @levels, result.folders
    end
    refute_path_exists @new
    assert_path_exists @source
  end

  def test_a_folder_agreed_to_that_exists_by_now_is_no_obstacle
    mkdir("new")
    assert Operations.move(@source, @nested, create_folders: @levels).ok?
  end

  def test_an_absurdly_deep_or_long_destination_is_refused_without_listing_it
    deep = path((["d"] * (Operations::NEW_FOLDERS_MAX + 1)).join("/"))
    long = path((["d"] * 20_000).join("/"))
    [deep, long].each do |folder|
      result = Operations.copy(@source, folder)
      assert result.error?, result.inspect
      assert_nil result.folders
      assert_operator result.message.bytesize, :<, 300
    end
    assert_equal ["src"], Dir.children(@dir)
  end

  # Regression: naming the folder in a message with a character its encoding
  # does not have raised, and ended the program.
  def test_an_invalid_name_in_another_encoding_is_an_error_not_an_exception
    name = "\xE9#{WINDOWS ? "\a" : "\\"}x".dup.force_encoding(Encoding::ISO_8859_1)
    result = Operations.copy(@source, name)

    assert result.error?, result.inspect
    assert_includes result.message.b, "Invalid folder name".b
  end

  def test_agreeing_to_a_new_folder_changes_nothing_for_one_that_exists
    existing = write("dest/report.txt", "original\n")
    result = Operations.copy(@source, path("dest"), create_folders: [path("dest")])

    assert result.conflict?, result.inspect
    assert_equal "original\n", File.read(existing)
  end

  def test_a_dry_run_says_which_folder_it_would_create_and_creates_none
    result = Operations.move(@source, @nested, create_folders: @levels, dry_run: true)

    assert result.ok?, result.message
    assert_equal "[dry run] would create #{@nested} and move report.txt to #{@nested}/report.txt.", result.message
    refute_path_exists @new
    assert_path_exists @source
  end

  def test_a_folder_inside_a_file_is_refused
    file = write("plain.txt")
    result = Operations.copy(@source, "#{file}/sub", create_folders: ["#{file}/sub"])

    assert result.error?, result.inspect
    assert_equal "Not a directory: #{file}", result.message
  end

  def test_a_folder_inside_one_that_is_not_writable_is_refused
    parent = mkdir("locked")
    result = File.stub(:writable?, ->(name) { name != parent }) do
      Operations.copy(@source, path("locked/sub/deeper"), **every_level(path("locked/sub/deeper")))
    end

    assert result.error?, result.inspect
    assert_equal "Directory is not writable: #{parent}", result.message
    assert_empty Dir.children(parent)
  end

  def test_folder_names_follow_the_rules_for_new_file_names
    names = ["bell\a", "esc\e[31m", "back\\slash", "csi\u009B31m", "x" * 256]
    names.delete("back\\slash") if File::ALT_SEPARATOR # there it separates two folders
    names.each do |name|
      [name, "fine/#{name}", "#{name}/fine"].each do |folder|
        result = Operations.copy(@source, path(folder), **every_level(path(folder)))
        assert result.error?, folder.inspect
        assert_includes result.message, "Invalid folder name"
      end
    end
    assert_equal ["src"], Dir.children(@dir)
  end

  # Creating a folder where a link points would put it somewhere nobody named.
  def test_a_dangling_symlink_on_the_way_is_refused
    File.symlink(path("elsewhere"), path("link"))

    [path("link"), path("link/sub")].each do |folder|
      result = Operations.copy(@source, folder, create_folders: [folder])
      assert result.error?, folder
      assert_includes result.message, "symbolic link"
    end
    refute_path_exists path("elsewhere")
  end

  def test_a_failed_copy_takes_the_new_folders_away_again
    result = IO.stub(:copy_stream, ->(*) { raise Errno::ENOSPC }) do
      Operations.copy(@source, @nested, create_folders: @levels)
    end

    assert result.error?
    assert_includes result.message, "Copy failed"
    refute_path_exists @new
    assert_equal "payload\n", File.read(@source)
  end

  def test_an_interrupted_copy_takes_the_new_folders_away_again
    assert_raises(Interrupt) do
      IO.stub(:copy_stream, ->(*) { raise Interrupt }) do
        Operations.copy(@source, @nested, create_folders: @levels)
      end
    end
    refute_path_exists @new
  end

  def test_folders_made_before_one_that_fails_are_taken_away_again
    mkdir_call = Dir.method(:mkdir)
    failing = ->(name, *rest) { name == @nested ? raise(Errno::ENOSPC, name) : mkdir_call.call(name, *rest) }
    result = Dir.stub(:mkdir, failing) { Operations.copy(@source, @nested, create_folders: @levels) }

    assert result.error?, result.inspect
    refute_path_exists @new
  end

  def test_a_new_folder_that_something_else_was_put_in_is_kept
    busy = lambda do |*|
      File.binwrite(path("new/other.txt"), "someone else's\n")
      raise Errno::ENOSPC
    end
    result = IO.stub(:copy_stream, busy) { Operations.copy(@source, @nested, create_folders: @levels) }

    assert result.error?
    assert_equal ["other.txt"], Dir.children(@new)
    assert_equal "someone else's\n", File.read(path("new/other.txt"))
  end

  def test_a_folder_that_appears_meanwhile_is_used_and_never_removed
    mkdir_call = Dir.method(:mkdir)
    raced = lambda do |name, *rest|
      mkdir_call.call(name, *rest)
      raise Errno::EEXIST, name
    end
    failed = Dir.stub(:mkdir, raced) do
      IO.stub(:copy_stream, ->(*) { raise Errno::ENOSPC }) { Operations.copy(@source, @new, create_folders: [@new]) }
    end
    assert failed.error?
    assert File.directory?(@new), "it is not ours to remove"

    Dir.rmdir(@new)
    result = Dir.stub(:mkdir, raced) { Operations.copy(@source, @new, create_folders: [@new]) }
    assert result.ok?, result.message
  end

  def test_a_symlink_that_appears_in_place_of_the_new_folder_is_refused
    outside = mkdir("outside")
    raced = lambda do |name, *|
      File.symlink(outside, name)
      raise Errno::EEXIST, name
    end
    result = Dir.stub(:mkdir, raced) { Operations.move(@source, @new, create_folders: [@new]) }

    assert result.error?, result.inspect
    assert_empty Dir.children(outside)
    assert_path_exists @source
  end

  # A file that arrives in the new folder first is not replaced: nobody was
  # asked about it.
  def test_a_file_that_appears_in_the_new_folder_is_not_replaced
    mkdir_call = Dir.method(:mkdir)
    raced = lambda do |name, *rest|
      mkdir_call.call(name, *rest)
      File.binwrite(File.join(name, "report.txt"), "arrived meanwhile\n")
    end
    result = Dir.stub(:mkdir, raced) { Operations.move(@source, @new, create_folders: [@new]) }

    assert result.error?, result.inspect
    assert_equal "arrived meanwhile\n", File.read(path("new/report.txt"))
    assert_equal "payload\n", File.read(@source)
  end

  def test_a_short_destination_is_inside_the_folder_of_the_file
    result = Operations.copy(@source, "Taxes/2026", **every_level(path("src/Taxes/2026")))

    assert result.ok?, result.message
    assert_equal "payload\n", File.read(path("src/Taxes/2026/report.txt"))
  end

  def test_a_finished_transfer_says_where_the_file_went
    target = path("new/report.txt")
    assert_equal target, Operations.copy(@source, @new, create_folders: [@new]).target
    assert_nil Operations.copy(@source, File.dirname(@source)).target, "nothing to do"
    assert_equal path("src/dest/report.txt"), Operations.move(@source, "dest", create_folders: [path("src/dest")]).target
  end
end

class TestOperationsTrash < Minitest::Test
  include TrashTest

  def test_the_file_goes_to_the_trash
    result = Operations.trash(write("notes.txt", "keep me\n"))

    assert result.ok?, result.message
    assert_nil result.path
    assert_equal "Moved notes.txt to the #{Trash.name}.", result.message
    assert_equal ["keep me\n"], trashed
    refute_path_exists path("notes.txt")
  end

  def test_dry_run_leaves_the_file_where_it_is
    file = write("notes.txt")
    result = Operations.trash(file, dry_run: true)

    assert_equal file, result.path
    assert_equal "[dry run] would move notes.txt to the #{Trash.name}.", result.message
    assert_empty trashed
    assert_path_exists file
  end

  # It says so, and that is all: nothing is deleted in its place.
  def test_without_a_trash_the_file_stays
    file = write("notes.txt")
    result, name = without_a_trash { [Operations.trash(file), Trash.name] }

    assert result.no_trash?
    refute result.ok?
    assert_equal file, result.path
    assert_equal "notes.txt cannot go to the #{name}: the disk it is on has no Trash.", result.message
    assert_path_exists file
  end

  def test_a_leftover_is_mentioned_but_the_file_is_in_the_trash
    leaves = Module.new do
      def self.put(path)
        File.unlink(path)
        raise FileOrganizer::Trash::Incomplete, "something was left behind"
      end
    end
    result, name = Trash.stub(:system, leaves) { [Operations.trash(write("notes.txt")), Trash.name] }

    assert result.ok?
    assert_nil result.path
    assert_equal "Moved notes.txt to the #{name}, but something was left behind.", result.message
  end

  def test_a_computer_that_has_no_thread_to_spare_is_an_error
    write("notes.txt", "keep me\n")
    result = Thread.stub(:new, ->(*) { raise ThreadError, "can't create Thread" }) { Operations.trash(path("notes.txt")) }

    assert result.error?
    assert_includes result.message, "can't create Thread"
    assert_equal "keep me\n", File.read(path("notes.txt"))
  end

  # Or the question whether to delete the file for good would follow.
  def test_a_ctrl_c_counts_even_if_the_move_fails_at_that_moment
    fails = Module.new { def self.put(_) = raise(FileOrganizer::Trash::Unavailable, "switched off") }
    start = Thread.method(:new)
    pressed_at_the_end = lambda do |&block|
      start.call(&block).tap do |work|
        work.define_singleton_method(:value) do
          sleep 0.01 while alive?
          Kernel.raise Interrupt # a thread has a raise of its own
        end
      end
    end
    file = write("notes.txt")

    Trash.stub(:system, fails) do
      Thread.stub(:new, pressed_at_the_end) { assert_raises(Interrupt) { Operations.trash(file) } }
    end
  end

  # The message of the system may quote a path in some other encoding.
  def test_an_error_about_an_odd_name_is_still_an_error
    refuses = Module.new { def self.put(path) = raise(Errno::EACCES, path.b) }
    write("café.txt")
    result = Trash.stub(:system, refuses) { Operations.trash(path("café.txt")) }

    assert result.error?
    assert_includes result.message, "café.txt"
  end

  def test_a_file_that_is_gone_is_an_error
    result = Operations.trash(path("gone.txt"))

    assert result.error?
    assert_nil result.path
    assert_includes result.message, "Could not move gone.txt to the #{Trash.name}"
  end
end

# Windows drops a dot or a space at the end of a name. A name can have one all
# the same, made by a program for Linux, say. Whatever is asked for such a file
# would then happen to its neighbour "notes.txt".
class TestOperationsNamesThatWindowsChanges < Minitest::Test
  include OrganizerTest

  def refusals(name)
    file = path(name)
    Operations.stub(:windows?, true) do
      [Operations.trash(file), Operations.delete(file), Operations.rename(file, "new.txt"),
       Operations.move(file, mkdir("dest")), Operations.copy(file, mkdir("dest"))]
    end
  end

  def test_such_a_file_is_left_alone_and_so_is_its_neighbour
    write("notes.txt", "keep me\n")
    ["notes.txt.", "notes.txt "].each do |name|
      refusals(name).each do |result|
        assert result.error?, result.inspect
        assert_equal path(name), result.path
        assert_includes result.message, "ends with a dot or a space"
      end
    end

    assert_equal "keep me\n", File.read(path("notes.txt"))
    assert_empty Dir.children(path("dest"))
  end

  # Windows would make it "report", and the program would look for "report.".
  def test_no_file_is_given_such_a_name
    file = write("notes.txt", "keep me\n")
    ["report.", "report "].each do |name|
      result = Operations.stub(:windows?, true) { Operations.rename(file, name) }

      assert result.error?
      assert_includes result.message, "Windows drops a dot or a space"
    end
    assert_equal ["notes.txt"], Dir.children(@dir)
  end

  # Its row would show the neighbour, and every button would act on that one.
  def test_such_a_file_is_not_listed
    ["notes.txt", "notes.txt.", "notes.txt "].each { |name| write(name) }
    entries, = Operations.stub(:windows?, true) { FileOrganizer::Directory.entries(@dir) }

    assert_equal ["notes.txt"], entries.map(&:name)
  end

  def test_elsewhere_it_is_a_name_like_any_other
    not_on :windows, because: "Windows cannot make such a name"
    write("notes.txt", "keep me\n")
    write("notes.txt.", "delete me\n")

    assert Operations.stub(:windows?, false) { Operations.delete(path("notes.txt.")) }.ok?
    assert_equal ["notes.txt"], Dir.children(@dir)
  end
end
