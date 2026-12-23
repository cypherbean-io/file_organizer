# frozen_string_literal: true

# Where Windows has no Recycle Bin for a file, it deletes it for good without
# a word. These tests bring that about in every way known and check that the
# file is still there afterwards.
#
# They change the settings of the Recycle Bin, so they are not part of the
# suite and only run on the throwaway computers of GitHub.
abort "Only for the throwaway computers of GitHub: this changes the Recycle Bin." unless ENV["GITHUB_ACTIONS"]

require_relative "../helper"

class TestRecycleBinLimits < Minitest::Test
  include OrganizerTest

  BINS = 'HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\BitBucket\Volume'

  def assert_kept(file)
    error = assert_raises(Trash::Unavailable) do
      location = Trash.put(file)
      flunk "went to #{location.inspect}"
    end
    puts "    #{name}: #{error.message}"
    assert_path_exists file
  end

  def run!(*command)
    assert system(*command, out: File::NULL), command.join(" ")
  end

  # Runs the block with a setting for the Recycle Bin of the disk of +dir+.
  def with_bin(setting, value)
    volume = `mountvol #{@dir[0, 2]} /L`[/\{[^}]+\}/]
    key = "#{BINS}\\#{volume}"
    run!("reg", "add", key, "/v", "MaxCapacity", "/t", "REG_DWORD", "/d", "5000", "/f")
    run!("reg", "add", key, "/v", "NukeOnDelete", "/t", "REG_DWORD", "/d", "0", "/f")
    run!("reg", "add", key, "/v", setting, "/t", "REG_DWORD", "/d", value.to_s, "/f")
    yield
  ensure
    system("reg", "delete", key, "/f", out: File::NULL) if volume
  end

  def on_the_network(file)
    "//localhost/#{file[0]}$#{file[2..]}"
  end

  def test_with_these_settings_the_recycle_bin_works
    with_bin("NukeOnDelete", 0) { assert_path_exists Trash.put(write("notes.txt")) }
  end

  def test_a_recycle_bin_that_is_switched_off
    with_bin("NukeOnDelete", 1) { assert_kept(write("notes.txt")) }
  end

  def test_a_file_too_big_for_the_recycle_bin
    with_bin("MaxCapacity", 1) { assert_kept(write("big.bin", "\0" * (3 << 20))) }
  end

  def test_a_network_folder
    file = on_the_network(write("notes.txt"))
    assert_path_exists file

    assert_kept(file)
  end

  def test_a_network_folder_with_a_drive_letter
    run!("net", "use", "Q:", "//localhost/#{@dir[0]}$".tr("/", "\\"))
    file = "Q:#{write('notes.txt')[2..]}"
    assert_path_exists file

    assert_kept(file)
  ensure
    system("net", "use", "Q:", "/delete", "/y", out: File::NULL)
  end

  # Whichever way this goes, the file has to be somewhere.
  def test_a_folder_with_a_drive_letter_of_its_own
    run!("subst", "S:", @dir)
    write("notes.txt", "keep me\n")
    kept = begin
      Trash.put("S:/notes.txt")
    rescue Trash::Unavailable, Trash::Failed => e
      puts "    #{name}: #{e.message}"
      path("notes.txt")
    end

    assert_equal "keep me\n", File.read(kept)
  ensure
    system("subst", "S:", "/d")
  end

  def test_a_path_longer_than_windows_programs_expect
    folder = File.join(@dir, *Array.new(6) { "long" * 15 })
    FileUtils.mkdir_p(folder)
    file = File.join(folder, "notes.txt")
    File.write(file, "keep me\n")
    kept = begin
      Trash.put(file)
    rescue Trash::Unavailable, Trash::Failed => e
      puts "    #{name}: #{e.message}"
      file
    end

    assert_equal "keep me\n", File.read(kept)
  end

  def test_a_file_in_use
    file = write("notes.txt", "keep me\n")
    File.open(file) do
      Trash.put(file)
    rescue Trash::Unavailable, Trash::Failed => e
      puts "    #{name}: #{e.message}"
      assert_equal "keep me\n", File.read(file)
    end
  end
end
