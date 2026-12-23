# frozen_string_literal: true

require_relative "helper"
require "minitest/mock"

class TestCLIMenuParsing < Minitest::Test
  include OrganizerTest

  def setup
    super
    @cli = CLI.new([@dir])
  end

  def normalize(input)
    @cli.send(:normalize, input)
  end

  def test_single_letters_and_full_words_select_actions
    assert_equal :trash, normalize("d")
    assert_equal :trash, normalize("delete")
    assert_equal :trash, normalize("DELETE")
    assert_equal :delete, normalize("p")
    assert_equal :move, normalize("m")
    assert_equal :quit, normalize("q")
  end

  def test_enter_advances_to_the_next_file
    assert_equal :next, normalize("")
  end

  # Regression: matching on the first letter alone meant that typing "done"
  # started a delete and "move it later" moved the file outright.
  def test_words_that_merely_start_with_an_action_letter_are_not_actions
    ["done", "dir", "move it later", "rename?", "copy that", "nope please", "ok"].each do |input|
      assert_nil normalize(input), input
    end
  end
end

# The rule lives in FileInfo so the terminal and the GUI share it.
class TestOpenGuards < Minitest::Test
  include OrganizerTest

  def openable?(name, content)
    FileInfo.new(write(name, content)).openable?
  end

  def test_plain_documents_can_be_opened
    assert openable?("notes.txt", "hello\n")
  end

  def test_executable_content_cannot_be_opened
    refute openable?("tool", "\x7FELF\x02\x01\x01\x00padding".b)
  end

  def test_files_with_the_executable_bit_cannot_be_opened
    not_on :windows, because: "Windows has no permission bits"
    file = write("run.txt", "hello\n")
    File.chmod(0o755, file)
    refute FileInfo.new(file).openable?
  end

  # A .desktop entry is inert text that tells the desktop to run an arbitrary
  # command line; xdg-open on one executes it.
  def test_launcher_file_types_cannot_be_opened_whatever_the_content_looks_like
    refute openable?("innocent.desktop", "[Desktop Entry]\nExec=rm -rf ~\n")
    refute openable?("shortcut.lnk", "plain text\n")
    refute openable?("installer.msi", "plain text\n")
    refute openable?("LOUD.DESKTOP", "[Desktop Entry]\n")
  end

  # Text that a script host or a desktop runs when it is "opened".
  def test_script_and_launcher_types_the_content_check_cannot_see_are_refused
    {
      "invoice.js" => %(var s=new ActiveXObject("WScript.Shell");\n),
      "invoice.JSE" => "encoded\n",
      "tool.msc" => "<?xml version=\"1.0\"?><MMC_ConsoleFile/>\n",
      "x.terminal" => "<?xml version=\"1.0\"?><plist/>\n",
      "x.fileloc" => "<?xml version=\"1.0\"?><plist/>\n",
      "s.settingcontent-ms" => "<PCSettings/>\n",
      "disk.iso" => "plain\n",
      "applet.jnlp" => "<?xml version=\"1.0\"?><jnlp/>\n"
    }.each { |name, content| refute openable?(name, content), name }
    assert openable?("readme.md", "# hello\n")
  end

  # An editor on one system, an interpreter on the next: nothing in the
  # content says which, so a script is refused with or without a #! line.
  def test_python_and_shell_scripts_are_refused_without_a_shebang
    %w[tool.py tool.pyc tool.pyo tool.pyw tool.pyz tool.pyzw setup.sh SETUP.SH].each do |name|
      refute openable?(name, "print('hello')\n"), name
    end
    assert FileInfo.new(path("tool.py")).textual?, "it can still be previewed"
  end

  def test_a_symlink_is_never_handed_to_the_opener
    File.symlink(write("real.txt"), path("link.txt"))
    refute FileInfo.new(path("link.txt")).openable?
  end
end

class TestCLIReadOnlyMode < Minitest::Test
  include OrganizerTest

  def test_menu_offers_no_action_that_changes_anything
    info = FileInfo.new(write("notes.txt"))
    prompt = CLI.new(["--read-only", @dir]).send(:menu_prompt, info)

    ["[o]pen", "[r]ename", "[c]opy", "[m]ove", "[d]elete"].each do |entry|
      refute_includes prompt, entry
    end
    assert_includes prompt, "[v]iew"
    assert_includes prompt, "[h]ash"
  end

  def test_mutating_actions_are_refused
    cli = CLI.new(["--read-only", @dir])
    %i[open rename copy move trash delete].each do |action|
      refute answering { cli.send(:permitted?, action) }
    end
    assert answering { cli.send(:permitted?, :view) }
    assert answering { cli.send(:permitted?, :hash) }
  end

  def test_a_whole_session_leaves_every_file_untouched
    file = write("notes.txt", "original\n")
    answering("d", "yes", "r", "other.txt", "y", "q") { CLI.new(["--read-only", @dir]).run }

    assert_equal "original\n", File.read(file)
    assert_includes output, "Read-only mode"
  end
end

class TestCLISession < Minitest::Test
  include OrganizerTest

  # Regression: any word starting with "d" used to open the delete prompt.
  def test_an_unrecognized_word_does_nothing
    file = write("keep.txt")
    answering("done", "q") { CLI.new([@dir]).run }

    assert_includes output, "Unrecognized option"
    assert_path_exists file
  end

  def test_a_folder_one_file_went_to_is_offered_for_the_next
    write("a.txt")
    write("b.txt")
    answering("m", "sorted", "y", "m", "1", "y") { CLI.new([@dir]).run }

    assert_equal %w[a.txt b.txt], Dir.children(path("sorted")).sort
  end

  def test_dry_run_reports_a_delete_without_performing_it
    file = write("keep.txt")
    answering("p", "yes", "q") { CLI.new(["--dry-run", @dir]).run }

    assert_includes output, "[dry run] would delete"
    assert_path_exists file
  end

  def test_dry_run_reports_a_move_to_the_trash_without_performing_it
    file = write("keep.txt")
    answering("d", "y", "q") { CLI.new(["--dry-run", @dir]).run }

    assert_includes output, "[dry run] would move"
    assert_path_exists file
  end

  def test_read_only_wins_when_both_flags_are_given
    cli = CLI.new(["--dry-run", "--read-only", @dir])
    refute cli.send(:dry_run?)
    refute answering { cli.send(:permitted?, :delete) }
  end

  def test_end_of_input_quits_rather_than_choosing_an_action
    file = write("keep.txt")
    answering { CLI.new([@dir]).run }

    assert_path_exists file
  end

  def test_system_and_home_directories_need_an_explicit_confirmation
    %w[/ /etc /etc/nginx /usr/local/bin /var].each do |directory|
      assert Directory.guarded?(directory), directory
    end
    assert Directory.guarded?(File.expand_path(Dir.home))
    refute Directory.guarded?(@dir)
    refute Directory.guarded?("/etcetera"), "a prefix of a guarded name is not inside it"
  end

  def test_declining_the_guarded_directory_prompt_reviews_nothing
    cli = CLI.new([@dir])
    refute answering("y") { cli.send(:confirm_guarded_directory, "/etc") }
    assert_includes output, "Cancelled"
    assert answering("yes") { cli.send(:confirm_guarded_directory, "/etc") }
    assert CLI.new(["--read-only", @dir]).send(:confirm_guarded_directory, "/etc")
  end

  def test_scan_lists_files_and_symlinks_but_never_subdirectories
    write("a.txt")
    File.symlink(write("b.txt"), path("link"))
    mkdir("subdir")
    write("subdir/c.txt")

    names = CLI.new([@dir]).send(:scan, @dir).map(&:name)
    assert_equal %w[a.txt b.txt link], names.sort
  end

  # Reading the head of every file up front made listing a large directory
  # pay for content it may never show.
  def test_general_mode_does_not_read_file_contents_while_listing
    3.times { |i| write("f#{i}.bin", "\x00" * 4096) }

    files = nil
    assert_equal 0, count_file_opens { files = CLI.new([@dir]).send(:scan, @dir) }
    assert_equal 3, files.size

    assert_equal 1, count_file_opens { files.first.detection }
    assert_equal 0, count_file_opens { files.first.detection }
  end
end

class TestChecksum < Minitest::Test
  include OrganizerTest

  def checksum(file)
    SafeFile.sha256(file)
  end

  def test_matches_the_digest_of_the_whole_file
    content = "a" * ((1 << 20) + 12_345) # spans more than one read chunk
    file = write("big.bin", content)

    assert_equal Digest::SHA256.hexdigest(content), checksum(file)
  end

  def test_handles_an_empty_file
    assert_equal Digest::SHA256.hexdigest(""), checksum(write("empty.bin", ""))
  end

  def test_does_not_follow_a_symlink
    File.symlink(write("real.bin", "content"), path("link"))

    assert_raises(SystemCallError) { checksum(path("link")) }
  end

  def test_stops_when_asked
    file = write("big.bin", "a" * ((1 << 20) * 2))
    assert_nil SafeFile.sha256(file, stop: -> { true })
  end

  # A named pipe swapped in after the lstat used to park the reader forever
  # once some process held it open; it is now refused on sight.
  def test_refuses_anything_but_a_regular_file
    not_on :windows, because: "Windows has no named pipes"
    File.mkfifo(path("pipe"))
    writer = File.open(path("pipe"), File::RDWR)
    error = assert_raises(SystemCallError) { SafeFile.read(path("pipe"), 16) }
    assert_includes error.message, "not a regular file"
  ensure
    writer&.close
  end
end

# Error messages from the system quote the path, and a file name can hold
# anything — so they are as untrusted as the name itself.
class TestCLIErrorMessages < Minitest::Test
  include OrganizerTest

  HOSTILE = "a#{OrganizerTest::GARBLING}.txt"

  def assert_escaped(text)
    refute_includes text, GARBLING
    assert_includes text, GARBLING_SHOWN
  end

  def test_a_failed_checksum_shows_the_name_escaped
    file = write(HOSTILE)
    info = FileInfo.new(file)
    File.unlink(file)
    answering { CLI.new([@dir]).send(:show_checksum, info) }

    assert_includes output, "Could not compute checksum"
    assert_escaped output
  end

  def test_a_failed_preview_shows_the_name_escaped
    file = write(HOSTILE)
    info = FileInfo.new(file).tap(&:detection)
    File.unlink(file)
    answering { CLI.new([@dir]).send(:view_file, info) }

    assert_includes output, "could not read file"
    assert_escaped output
  end

  # The new name cannot hold control characters, but the folder's can.
  def test_a_file_lost_right_after_its_rename_shows_the_path_escaped
    info = FileInfo.new(write("dir#{GARBLING}/before.txt"))
    renamed = path("dir#{GARBLING}/after.txt")
    unlink = File.method(:unlink)
    answering("after.txt", "y") do
      File.stub(:unlink, ->(name) { unlink.call(name) && unlink.call(renamed) }) do
        CLI.new([@dir]).send(:rename_file, info)
      end
    end

    assert_includes output, "Could not re-read the file"
    assert_escaped output
  end

  # What a "*" in a folder with a hostile file name turns into.
  def test_a_rejected_option_is_shown_escaped
    _, err = capture_io { assert_raises(SystemExit) { CLI.new(["--x#{GARBLING}"]) } }

    assert_includes err, "invalid option"
    assert_escaped err
  end
end

# A listing can be hours old by the time its last file comes up, and a prompt
# can sit unanswered for as long, so nothing decided earlier is relied on.
class TestCLIFreshDetails < Minitest::Test
  include OrganizerTest

  # Standard input from someone who does something else to the folder before
  # typing the first answer.
  class LateInput < StringIO
    def initialize(lines, &change)
      super(lines.map { |line| "#{line}\n" }.join)
      @change = change
    end

    def gets(*)
      @change&.call
      @change = nil
      super
    end
  end

  def review(*lines, &change)
    original = $stdin
    out, = capture_io do
      $stdin = LateInput.new(lines, &change)
      CLI.new([@dir]).run
    end
    out
  ensure
    $stdin = original
  end

  def test_a_file_changed_since_the_listing_is_shown_as_it_is_now
    write("a.txt")
    write("b.txt", "old\n")
    out = review("n", "q") { write("b.txt", "x" * 777) }

    assert_includes out, "777 bytes"
  end

  def test_a_file_swapped_for_a_symlink_at_the_prompt_is_not_opened
    file = write("work/a.txt")
    outside = write("outside.txt")
    @dir, root = path("work"), @dir
    opened = []
    out = Viewer.stub(:open_with_default_app, ->(name, **) { opened << name }) do
      review("o", "q") do
        File.unlink(file)
        File.symlink(outside, file)
      end
    end

    assert_empty opened
    assert_includes out, "Opening is disabled"
  ensure
    @dir = root if root
  end

  def test_a_file_gone_at_the_prompt_is_skipped
    file = write("a.txt")
    write("b.txt")
    out = review("h", "q") { File.unlink(file) }

    assert_includes out, "Skipping a.txt"
    assert_includes out, "File 2 of 2"
  end

  def test_a_file_replaced_by_a_folder_is_skipped
    write("a.txt")
    file = write("b.txt")
    out = review("n") do
      File.unlink(file)
      Dir.mkdir(file)
    end

    assert_includes out, "Skipping b.txt"
    assert_includes out, "All files reviewed."
  end
end

class TestCLIDirectoryArgument < Minitest::Test
  include OrganizerTest

  UNKNOWN_USER = "~no_such_user_here"

  def test_an_unknown_home_directory_is_an_error_not_a_crash
    [[UNKNOWN_USER], ["--gui", UNKNOWN_USER]].each do |arguments|
      _, err = capture_io { assert_raises(SystemExit) { CLI.new(arguments).run } }
      assert_match(/\Afile_organizer: .*no_such_user_here/, err)
    end
  end

  def test_an_unknown_home_directory_at_the_prompt_asks_again
    assert_nil answering(UNKNOWN_USER, "") { CLI.new([]).send(:resolve_directory) }
    assert_includes output, "no_such_user_here"
    assert_equal 2, output.scan("Directory to organize").size
  end

  # The filesystem allows a name that is not valid UTF-8, and so must we.
  def test_a_folder_name_that_is_not_valid_utf8_can_be_reviewed
    not_on :mac, because: "names are always valid text there"
    folder = path("caf\xE9")
    Dir.mkdir(folder)
    File.write(File.join(folder, "a.txt"), "hello\n")
    answering("q") { CLI.new([folder]).run }

    assert_includes output, "1 file(s) to review"
    assert_includes output, "a.txt"
  end
end
