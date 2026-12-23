# frozen_string_literal: true

# The Trash of other disks on a Mac, and what it says to files that it cannot
# take. These tests mount disk images, so they are not part of the suite and
# only run on the throwaway computers of GitHub.
abort "Only for the throwaway computers of GitHub: this mounts disks." unless ENV["GITHUB_ACTIONS"]

require_relative "../helper"

class TestMacVolumes < Minitest::Test
  include TrashTest

  def run!(*command)
    assert system(*command, out: File::NULL), command.join(" ")
  end

  # Runs the block with the folder of a disk of its own.
  def with_disk(format)
    run!("hdiutil", "create", "-size", "40m", "-fs", format, "-volname", "FileOrganizerTest", path("disk.dmg"))
    run!("hdiutil", "attach", "-nobrowse", path("disk.dmg"))
    yield "/Volumes/FileOrganizerTest"
  ensure
    system("hdiutil", "detach", "-force", "/Volumes/FileOrganizerTest", out: File::NULL)
  end

  def test_another_disk_has_a_trash_of_its_own
    ["APFS", "ExFAT"].each do |format|
      with_disk(format) do |disk|
        File.write("#{disk}/notes.txt", "keep me\n")
        location = Trash.put("#{disk}/notes.txt")

        assert location.start_with?("#{disk}/.Trashes/"), location
        assert_equal "keep me\n", File.read(location)
        refute_path_exists "#{disk}/notes.txt"
      end
      File.unlink(path("disk.dmg"))
    end
  end

  def test_a_disk_that_cannot_be_written_to
    with_disk("APFS") { |disk| File.write("#{disk}/notes.txt", "keep me\n") }
    run!("hdiutil", "attach", "-nobrowse", "-readonly", path("disk.dmg"))
    file = "/Volumes/FileOrganizerTest/notes.txt"
    result = Operations.trash(file)
    puts "    #{name}: #{result.message}"

    refute result.ok?
    assert_equal "keep me\n", File.read(file)
  ensure
    system("hdiutil", "detach", "-force", "/Volumes/FileOrganizerTest", out: File::NULL)
  end

  def test_a_locked_file
    file = write("notes.txt", "keep me\n")
    run!("chflags", "uchg", file)
    result = Operations.trash(file)
    puts "    #{name}: #{result.message}"

    refute result.ok?
    assert_equal "keep me\n", File.read(file)
  ensure
    system("chflags", "nouchg", file)
  end
end
