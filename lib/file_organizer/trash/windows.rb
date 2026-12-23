# frozen_string_literal: true

require "securerandom"

module FileOrganizer
  module Trash
    # Windows: asks the shell itself (IFileOperation) through PowerShell, which
    # comes with every Windows.
    #
    # Windows deletes a file for good when it cannot recycle it, and says
    # nothing. Two things keep that from happening: windows.ps1 stops it
    # where it knows beforehand, and the file has a second name until it has
    # been seen in the Recycle Bin. Only the first protects the files that are
    # in there already.
    module Windows
      SCRIPT = File.expand_path("windows.ps1", __dir__)

      # The script is read by a command rather than run as a file, which most
      # computers do not allow. Its path is handed over in the environment and
      # so is no part of the command. Some computers do not allow this either.
      LOADER = "try { & ([ScriptBlock]::Create([IO.File]::ReadAllText($env:FILE_ORGANIZER_SCRIPT))) } " \
               "catch { ConvertTo-Json -Compress @{ unavailable = 'this computer does not let PowerShell reach it' } }"

      # How often, and after what pause, dropping the second name is tried
      # again: a virus scanner may be reading the file, say.
      DROP_TRIES = 10
      DROP_PAUSE_SECONDS = 0.2

      # Starting PowerShell takes far longer than moving a file.
      POWERSHELL = Standby.new { LastingProgram.new(*command) }

      module_function

      def put(path)
        path = File.expand_path(path)
        stat = File.lstat(path)
        mode = stat.mode
        spare = File.join(File.dirname(path), ".file_organizer-#{SecureRandom.hex(8)}.keep")
        kept = give_second_name(path, spare)
        POWERSHELL.lend do |program|
          location = recycle(program, path, stat.size, kept)
          return location unless kept
          raise Failed, "it is not where Windows says" unless same_file?(location, spare)

          recycled = true
          unless drop(spare, location, mode)
            raise Incomplete, "a second name for it, #{File.basename(spare)}, could not be removed from its folder"
          end

          location
        ensure
          # As long as Windows may be at work, the second name is all that is
          # sure to be left of the file.
          put_back(path, spare, mode) if !recycled && !program.at_work? && Operations.present?(spare)
        end
      end

      # Returns whether the file has the second name now; some disks have no
      # such thing. Windows announces that it will recycle a file even if that
      # is too big for the Recycle Bin, and then deletes it. This name keeps
      # it.
      def give_second_name(path, spare)
        return false if File.symlink?(path)

        File.link(path, spare)
        true
      rescue SystemCallError, NotImplementedError
        false
      end

      # The shell goes by the settings of the Recycle Bin from when PowerShell
      # was started. Once they have changed, that does nothing any more but say
      # that it is outdated, and end.
      def recycle(program, path, size, kept)
        question = { "path" => path.tr("/", "\\"), "size" => size }
        answer = program.ask(question)
        answer = program.ask(question) if answer["outdated"]
        raise Failed, "somebody is changing the settings of the Recycle Bin" if answer["outdated"]
        return answer["location"].tr("\\", "/") if answer["location"]
        raise Unavailable, answer["unavailable"] if answer["unavailable"]
        raise Unavailable, "Windows would have deleted it for good" if answer["deleted"] && kept
        raise Failed, "Windows deleted it for good" if answer["deleted"]

        raise Failed, answer["message"] || "Windows gave no reason"
      end

      # Unlike the numbers in File::Stat, this also holds for very long paths.
      def same_file?(path, spare)
        !File.symlink?(path) && File.identical?(path, spare)
      end

      # Only gives the file its old name if that is free.
      def put_back(path, spare, mode)
        File.link(spare, path) unless same_file?(path, spare)
        return if drop(spare, path, mode)

        raise Failed, "it is in its place, but a second name for it, #{File.basename(spare)}, could not be removed"
      rescue SystemCallError
        raise Failed, "it could not get its old name back, and is now called #{File.basename(spare)}"
      end

      # Returns whether the second name is gone. +other+ is the name that
      # stays. Dropping a name takes the write protection off the file, which
      # is one and the same under both, so it is put on again.
      def drop(spare, other, mode)
        tries = 0
        begin
          File.unlink(spare)
        rescue SystemCallError
          return false if (tries += 1) >= DROP_TRIES

          sleep DROP_PAUSE_SECONDS
          retry
        end
        true
      ensure
        protect(other, mode) if (mode & 0o222).zero?
      end

      def protect(path, mode)
        File.chmod(mode & 0o777, path)
      rescue SystemCallError
        nil
      end

      def command
        system = ENV.fetch("SystemRoot", "C:/Windows")
        [{ "FILE_ORGANIZER_SCRIPT" => SCRIPT }, File.join(system, "System32/WindowsPowerShell/v1.0/powershell.exe"),
         "-NoLogo", "-NoProfile", "-NonInteractive", "-Command", LOADER]
      end
    end
  end
end
