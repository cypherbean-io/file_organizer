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

      File.write(file, "keep me\n")
      assert_kept(file) # nobody has set how much fits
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
      files = Array.new(4) { |i| "V:/photos/#{i}.bin" }
      files.each { |file| File.binwrite(file, "\0" * (2 << 20)) }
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

  # Temporary: what Windows says about a Recycle Bin.
  def test_what_windows_says
    ask = lambda do |label|
      script = <<~'POWERSHELL'
        Add-Type -Namespace T -Name Q -MemberDefinition '[DllImport("shell32.dll", CharSet = CharSet.Unicode)] public static extern int SHQueryRecycleBinW(string root, [In, Out] byte[] info);'
        $info = New-Object byte[] 24; $info[0] = 24
        $clock = [Diagnostics.Stopwatch]::StartNew()
        $result = [T.Q]::SHQueryRecycleBinW('V:\', $info)
        "result $result, bytes $([BitConverter]::ToInt64($info, 8)), items $([BitConverter]::ToInt64($info, 16)), $($clock.ElapsedMilliseconds) ms"
      POWERSHELL
      said = IO.popen(["powershell.exe", "-NoProfile", "-NonInteractive", "-Command", script], err: %i[child out], &:read)
      volume = `mountvol V: /L`[/\{[^}]+\}/]
      puts "    #{name}: #{label}: #{said.strip} | #{`reg query "#{BINS}\\#{volume}" 2>&1`.split.join(' ')}"
    end
    with_disk("ntfs") do |file|
      end_powershell
      ask.call("untouched")
      File.write(file, "x" * 1000)
      puts "    #{name}: #{Trash.put(file)}"
      ask.call("after one file of 1000 bytes")
      File.symlink(@dir, "V:/link") rescue puts("no link")
      took = seconds { 800.times { |i| File.write("V:/photos/#{i}.txt", "x" * 100); Trash.put("V:/photos/#{i}.txt") } }
      ask.call("after 800 more in #{took.round(1)} s")
    end
  ensure
    end_powershell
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

  # Quitting while PowerShell is still at it must not cost the file, not even
  # one that Windows would delete.
  def test_quitting_at_any_moment_never_loses_the_file
    with_bin("MaxCapacity", 1) do
      [0.1, 0.4, 0.6, 0.8, 1.0, 1.2, 1.5, 2.0].each do |wait|
        file = write("big.bin", "\0" * (3 << 20))
        program = "require #{File.expand_path('../../lib/file_organizer', __dir__).dump}; " \
                  "Thread.new { FileOrganizer::Trash.put(#{file.dump}) }; sleep #{wait}"
        system(RbConfig.ruby, "-e", program, out: File::NULL, err: File::NULL)
        sleep 1
        left = Dir.children(@dir).select { |name| File.size(path(name)) == 3 << 20 }
        puts "    #{name}: after #{wait} s: #{left.inspect}"

        refute_empty left, "after #{wait} s"
        left.each { |name| File.unlink(path(name)) }
      end
    end
  end

  # The same for one that comes later, when PowerShell is running already.
  def test_quitting_during_a_later_file_never_loses_it
    with_bin("MaxCapacity", 1) do
      [0.0, 0.02, 0.05, 0.1, 0.2, 0.4].each do |wait|
        first = write("first.txt")
        file = write("big.bin", "\0" * (3 << 20))
        before = powershells
        program = "require #{File.expand_path('../../lib/file_organizer', __dir__).dump}; " \
                  "first = Queue.new; " \
                  "Thread.new { FileOrganizer::Trash.put(#{first.dump}); first << 1; FileOrganizer::Trash.put(#{file.dump}) }; " \
                  "first.pop; sleep #{wait}"
        took = seconds { system(RbConfig.ruby, "-e", program, out: File::NULL, err: File::NULL) }
        sleep 1
        left = Dir.children(@dir).select { |name| File.size(path(name)) == 3 << 20 }
        puts "    #{name}: after #{wait} s: #{left.inspect}, #{took.round(1)} s in all"

        refute_empty left, "after #{wait} s"
        assert_equal before, powershells, "none stays behind"
        left.each { |name| File.unlink(path(name)) }
      end
    end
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
