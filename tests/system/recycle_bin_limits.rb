# frozen_string_literal: true

# Where Windows has no Recycle Bin for a file, it deletes it for good without
# a word. These tests bring that about in every way known and check that the
# file is still there afterwards.
#
# They change the settings of the Recycle Bin, so they are not part of the
# suite and only run on the throwaway computers of GitHub.
abort "Only for the throwaway computers of GitHub: this changes the Recycle Bin." unless ENV["GITHUB_ACTIONS"]

require "English"
require_relative "../helper"

class TestRecycleBinLimits < Minitest::Test
  include OrganizerTest

  BINS = 'HKCU\Software\Microsoft\Windows\CurrentVersion\Explorer\BitBucket\Volume'
  POLICIES = 'HKCU\Software\Microsoft\Windows\CurrentVersion\Policies\Explorer'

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

  # Runs the block with a setting for the Recycle Bin of a disk. PowerShell
  # does not notice that it has changed, so it is started anew.
  def with_bin(setting, value, disk: @dir[0, 2], anew: true)
    end_powershell if anew
    volume = `mountvol #{disk} /L`[/\{[^}]+\}/]
    key = "#{BINS}\\#{volume}"
    run!("reg", "add", key, "/v", "MaxCapacity", "/t", "REG_DWORD", "/d", "5000", "/f")
    run!("reg", "add", key, "/v", "NukeOnDelete", "/t", "REG_DWORD", "/d", "0", "/f")
    run!("reg", "add", key, "/v", setting, "/t", "REG_DWORD", "/d", value.to_s, "/f")
    yield
  ensure
    system("reg", "delete", key, "/f", out: File::NULL) if volume
    end_powershell if anew
  end

  def end_powershell
    Trash::Windows::POWERSHELL.send(:take)&.close
  end

  # Runs the block with a disk of its own. With exFAT it knows no second names
  # for files, like most USB sticks and many external disks.
  def with_disk(format)
    image = "#{@dir[0, 2]}\\file_organizer_test.vhd"
    diskpart("create vdisk file=\"#{image}\" maximum=100", "select vdisk file=\"#{image}\"", "attach vdisk",
             "create partition primary", "format fs=#{format} quick label=test", "assign letter=V")
    FileUtils.mkdir_p("V:/photos")
    yield "V:/photos/notes.txt"
  ensure
    detach = write("detach.txt", "select vdisk file=\"#{image}\"\r\ndetach vdisk")
    system("diskpart", "/s", detach.tr("/", "\\"), out: File::NULL)
    File.unlink(image)
  end

  def diskpart(*commands)
    script = write("diskpart.txt", commands.join("\r\n"))
    run!("diskpart", "/s", script.tr("/", "\\"))
  end

  def test_a_disk_without_second_names
    with_disk("exfat") do |file|
      File.write(file, "keep me\n")
      assert_raises(SystemCallError, NotImplementedError) { File.link(file, "#{file}.link") }

      with_bin("MaxCapacity", 1, disk: "V:") do
        File.write("V:/photos/big.bin", "\0" * (3 << 20))
        assert_kept("V:/photos/big.bin")
        location = Trash.put(file)
        puts "    #{name}: #{location}"
        assert_equal "keep me\n", File.read(location)
      end

      # Nobody has set how much fits, so Windows does.
      File.write(file, "keep me\n")
      assert_equal "keep me\n", File.read(Trash.put(file))
      File.write("V:/photos/big.bin", "\0" * (30 << 20))
      assert_kept("V:/photos/big.bin")
    end
  end

  # Or else a USB stick could not be taken out. A disk that is in use cannot be
  # checked either.
  def test_a_disk_can_be_taken_out_while_powershell_is_waiting
    with_disk("ntfs") do |file|
      File.write(file, "keep me\n")
      with_bin("NukeOnDelete", 0, disk: "V:") do
        puts "    #{name}: #{Trash.put(file)}"
        assert_equal 1, powershells
        said = IO.popen(["chkdsk", "V:", "/F"], "r+", err: %i[child out]) do |io|
          io.close_write
          io.read
        end
        assert_equal 0, $CHILD_STATUS.exitstatus, said
      end
    end
  end

  def powershells
    `tasklist /FI "IMAGENAME eq powershell.exe" /FO CSV /NH`.scan(/^"powershell.exe"/i).size
  end

  def seconds
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    yield
    Process.clock_gettime(Process::CLOCK_MONOTONIC) - started
  end

  def test_only_the_first_of_several_files_has_to_wait_for_powershell
    with_bin("NukeOnDelete", 0) do
      files = Array.new(20) { |i| write("folder/notes #{i}.txt", "number #{i}\n") }
      locations = []
      times = files.map { |file| seconds { locations << Trash.put(file) } }
      puts "    #{name}: #{times.map { |time| time.round(2) }.inspect}"

      assert_equal(Array.new(20) { |i| "number #{i}\n" }, locations.map { |location| File.read(location) })
      assert_equal(Array.new(20, 1), locations.map { |location| File.stat(location).nlink })
      assert_equal 1, powershells
      assert_operator times.drop(1).sum / 19, :<, 0.5
      File.rename(path("folder"), path("other"))
      Dir.rmdir(path("other"))
    end
  end

  # It would go by those from before, in part or in full.
  def test_settings_that_change_while_powershell_is_waiting_count_at_once
    changes = [["NukeOnDelete", 1], ["MaxCapacity", 1], ["NukeOnDelete", 0]]
    changes.permutation(2).each do |before, after|
      end_powershell
      with_bin(*before, anew: false) { put_somewhere("small.txt", "small\n") }
      with_bin(*after, anew: false) do
        said = put_somewhere("big.bin", "\0" * (3 << 20))
        puts "    #{name}: from #{before.join(' ')} to #{after.join(' ')}: #{said}"
        assert_equal after == ["NukeOnDelete", 0], !File.exist?(path("big.bin"))
      end
    end
  ensure
    end_powershell
  end

  def put_somewhere(name, content)
    said = kept = Trash.put(write(name, content))
  rescue Trash::Unavailable, Trash::Failed => e
    said, kept = e.message, path(name)
  ensure
    assert_equal content, File.binread(kept)
    said
  end

  # Windows makes room in a full Recycle Bin by deleting what has been there
  # longest, which could be the first of the very files that go there now.
  def test_files_that_only_fit_one_by_one_do_not_push_each_other_out
    with_disk("ntfs") do
      end_powershell
      files = big_ones
      places = with_bin("MaxCapacity", 5, disk: "V:", anew: false) { files.map { |file| try_to_put(file) } }
      assert_all_there(places)
      assert_equal files.last(2), places.last(2)
      refute_includes files, places.first
      refute_includes files, places[1]

      # Having been told so, somebody raises the limit.
      places = with_bin("MaxCapacity", 50, disk: "V:", anew: false) { places.map { |place| files.include?(place) ? try_to_put(place) : place } }
      assert_all_there(places)
      assert_empty files & places
    end
  ensure
    end_powershell
  end

  # As from several tabs. Each could find room for its own file.
  def test_files_that_go_at_once_do_not_push_each_other_out
    with_disk("ntfs") do
      with_bin("MaxCapacity", 5, disk: "V:") do
        places = big_ones.map { |file| Thread.new { try_to_put(file) } }.map(&:value)
        assert_all_there(places)
        assert_equal 2, places.grep(/RECYCLE/).size
      end
    end
  end

  # It is a share of the disk, in percent.
  def test_a_size_that_an_administrator_laid_down_counts_too
    with_disk("ntfs") do
      with_policy("RecycleBinSize", 5) do
        places = big_ones.map { |file| try_to_put(file) }
        assert_all_there(places)
        assert_equal 2, places.grep(/RECYCLE/).size
      end
    end
  end

  # Then its Recycle Bin is not the one of the drive that the path begins with.
  def test_a_disk_in_a_folder_has_a_recycle_bin_of_its_own
    folder = mkdir("disk")
    with_disk("ntfs") do
      run!("mountvol", folder.tr("/", "\\"), `mountvol V: /L`.strip)
      with_bin("MaxCapacity", 5, disk: "V:") do
        places = big_ones.map { |file| try_to_put(file.sub("V:", folder)) }
        assert_all_there(places)
        assert_equal 2, places.grep(/RECYCLE/).size
      end
    ensure
      system("mountvol", folder.tr("/", "\\"), "/D")
    end
  end

  def big_ones(count = 4)
    Array.new(count) { |i| "V:/photos/#{i}.bin".tap { |file| File.binwrite(file, "\0" * (2 << 20)) } }
  end

  def with_policy(name, value, key: POLICIES)
    end_powershell
    run!("reg", "add", key, "/v", name, "/t", "REG_DWORD", "/d", value.to_s, "/f")
    yield
  ensure
    system("reg", "delete", key, "/v", name, "/f", out: File::NULL)
    end_powershell
  end

  # Temporary: what Windows does if it is not kept from it.
  def unchecked(format = "ntfs", &block)
    script = write("unchecked.ps1", File.read(Trash::Windows::SCRIPT).sub("$obstacle = Obstacle $question", "$obstacle = $null"))
    with_constant(Trash::Windows, :SCRIPT, script) { with_disk(format, &block) }
  ensure
    end_powershell
  end

  def watch(label, files = big_ones, limit: 14)
    end_powershell
    places = files.map { |file| try_to_put(file) }
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    seen = [[0, places.size]]
    while (time = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started) < limit
      there = places.count { |place| File.exist?(place) }
      seen << [time.round(1), there] if there != seen.last.last
      sleep 0.1
    end
    volume = `mountvol V: /L`[/\{[^}]+\}/]
    puts "    #{name}: #{label}: #{seen.inspect} | #{`reg query "#{BINS}\\#{volume}" 2>&1`.split.drop(1).join(' ')}"
    system("powershell.exe", "-NoProfile", "-Command", "Clear-RecycleBin -DriveLetter V -Force", out: File::NULL, err: File::NULL)
  end

  def test_what_windows_does
    unchecked do
      with_bin("MaxCapacity", 5, disk: "V:") { watch("set 5") }
      with_policy("RecycleBinSize", 5) { watch("policy 5 for the user, nothing set before") }
      with_bin("MaxCapacity", 50, disk: "V:") { with_policy("RecycleBinSize", 5) { watch("policy 5, set 50") } }
    end
  end

  def test_what_windows_does_too
    unchecked do
      with_policy("RecycleBinSize", 5, key: POLICIES.sub("HKCU", "HKLM")) { watch("policy 5 for the computer") }
      with_bin("MaxCapacity", 5, disk: "V:") { with_policy("RecycleBinSize", 50) { watch("policy 50, set 5") } }
      watch("nothing set", big_ones(8))
    end
  end

  def test_what_windows_counts
    unchecked("ntfs unit=64k") do
      files = Array.new(120) { |i| "V:/photos/#{i}.txt".tap { |file| File.write(file, "x" * 2000) } }
      with_bin("MaxCapacity", 5, disk: "V:") { watch("120 files of 2000 bytes in clusters of 64 kB, set 5", files) }
    end
  end

  # Returns where the file is afterwards.
  def try_to_put(file)
    Trash.put(file)
  rescue Trash::Unavailable => e
    puts "    #{name}: #{e.message}"
    file
  end

  def assert_all_there(places)
    sleep 2
    puts "    #{name}: #{places.map { |place| [place, File.exist?(place)] }.inspect}"
    assert_equal [2 << 20] * places.size, places.map { |place| File.size?(place) }
  end

  # As on a computer whose administrator allows PowerShell only the harmless.
  def test_a_computer_that_restricts_powershell
    end_powershell
    restricted = "$ExecutionContext.SessionState.LanguageMode = 'ConstrainedLanguage'; #{Trash::Windows::LOADER}"
    with_constant(Trash::Windows, :LOADER, restricted) { assert_kept(write("notes.txt")) }
    assert_path_exists Trash.put(write("notes.txt"))
  end

  def test_a_protected_file_that_cannot_go_is_still_protected
    file = write("notes.txt")
    File.chmod(0o444, file)
    with_bin("NukeOnDelete", 1) { assert_kept(file) }

    refute File.writable?(file)
  ensure
    File.chmod(0o666, file)
  end

  # "notes.txt." can only be made in a roundabout way, but then it is there.
  def test_a_name_that_windows_cannot_tell_from_another
    neighbour = write("notes.txt", "keep me\n")
    run!("cmd", "/c", "copy", neighbour.tr("/", "\\"), "\\\\?\\#{path('notes.txt.').tr('/', '\\')}")
    assert_includes Dir.children(@dir), "notes.txt."

    assert_equal ["notes.txt"], FileOrganizer::Directory.entries(@dir).first.map(&:name)
    [Operations.trash(path("notes.txt.")), Operations.delete(path("notes.txt."))].each do |result|
      puts "    #{name}: #{result.message}"
      assert result.error?
    end
    assert_equal "keep me\n", File.read(neighbour)
  ensure
    system("cmd", "/c", "del", "\\\\?\\#{path('notes.txt.').tr('/', '\\')}")
  end

  # Has the program believe that a file is empty, and so fits. Then Windows
  # says that it will recycle it, and deletes it.
  UNAWARE = <<~RUBY
    require #{File.expand_path('../../lib/file_organizer', __dir__).dump}
    FileOrganizer::Trash::Windows.singleton_class.prepend(Module.new do
      def recycle(program, path, _size, kept)
        super(program, path, 0, kept)
      end
    end)
  RUBY

  # Runs the block with a file that Windows would delete.
  def with_a_file_windows_deletes
    with_disk("ntfs") do
      with_bin("MaxCapacity", 1, disk: "V:") { yield "V:/photos/big.bin" }
    end
  end

  # Runs +program+ in a process of its own that is unaware of sizes.
  def unaware(program)
    IO.popen([RbConfig.ruby, "-e", "#{UNAWARE}\n#{program}"], err: File::NULL, &:read)
  end

  def big_files
    Dir.glob("V:/photos/{*,.*.keep}").select { |file| File.file?(file) && File.size(file) == 3 << 20 }
  end

  def test_a_file_that_windows_deletes_after_all_is_put_back
    with_a_file_windows_deletes do |file|
      File.binwrite(file, "\0" * (3 << 20))
      said = unaware("puts FileOrganizer::Operations.trash(#{file.dump}).message")
      puts "    #{name}: #{said}"

      assert_includes said, "would have deleted it"
      assert_equal [file], big_files
    end
  end

  # Quitting while PowerShell is still at it must not cost the file, not even
  # one that Windows would delete.
  def test_quitting_at_any_moment_never_loses_the_file
    with_a_file_windows_deletes do |file|
      [0.1, 0.3, 0.4, 0.5, 0.6, 0.8, 1.0, 1.5].each do |wait|
        assert_survives(file, wait) do
          unaware("Thread.new { FileOrganizer::Trash.put(#{file.dump}) rescue nil }; sleep #{wait}")
        end
      end
    end
  end

  # Right when Windows has deleted it, and it only has its second name left.
  def test_quitting_the_moment_windows_has_deleted_the_file_does_not_lose_it
    with_a_file_windows_deletes do |file|
      said = Array.new(8) do
        assert_survives(file, 0) do
          unaware("$stdout.sync = true; Thread.new { FileOrganizer::Trash.put(#{file.dump}) rescue nil; print 'late'; exit! }; " \
                  "nil while File.exist?(#{file.dump}); print 'caught'")
        end
      end
      puts "    #{name}: #{said.tally}"
      assert_includes said, "caught"
    end
  end

  # The same for one that comes later, when PowerShell is running already.
  def test_quitting_during_a_later_file_never_loses_it
    with_a_file_windows_deletes do |file|
      [0.0, 0.01, 0.02, 0.03, 0.05, 0.1, 0.4].each do |wait|
        File.write("V:/photos/first.txt", "first\n")
        before = powershells
        assert_survives(file, wait) do
          unaware("first = Queue.new; " \
                  "Thread.new { FileOrganizer::Trash.put('V:/photos/first.txt') rescue exit!; first << 1; " \
                  "FileOrganizer::Trash.put(#{file.dump}) rescue nil }; first.pop; sleep #{wait}")
        end
        assert_equal before, powershells, "none stays behind"
      end
    end
  end

  def assert_survives(file, wait)
    label = "after #{wait} s"
    File.binwrite(file, "\0" * (3 << 20))
    said = nil
    took = seconds { said = yield }
    assert_operator took, :>=, wait, "it was not quit when it should have been"
    sleep 1
    puts "    #{name}: #{label}: #{big_files.inspect}, #{took.round(1)} s in all"
    refute_empty big_files, label
    big_files.each { |left| File.unlink(left) }
    said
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
    folder = File.join(@dir, "long" * 30)
    FileUtils.mkdir_p(folder)
    file = File.join(folder, "#{'notes' * 25}.txt")
    assert_operator file.size, :>, 260
    File.write(file, "keep me\n")
    kept = begin
      Trash.put(file)
    rescue Trash::Unavailable, Trash::Failed => e
      puts "    #{name}: #{e.message}"
      file
    end

    assert_equal "keep me\n", File.read(kept)
    assert_empty Dir.children(folder) - [File.basename(file)]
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
