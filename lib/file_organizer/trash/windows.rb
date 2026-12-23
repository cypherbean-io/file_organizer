# frozen_string_literal: true

require "json"
require "securerandom"

module FileOrganizer
  module Trash
    # Windows: asks the shell itself (IFileOperation) through PowerShell, which
    # comes with every Windows.
    #
    # Windows deletes a file for good when it cannot recycle it, and says
    # nothing. Two things keep that from happening: windows.ps1 stops it
    # where it knows beforehand, and the file has a second name until it has
    # been seen in the Recycle Bin.
    module Windows
      SCRIPT = File.expand_path("windows.ps1", __dir__)

      # The script is read by a command rather than run as a file, which most
      # computers do not allow. Its path is handed over in the environment and
      # so is no part of the command.
      LOADER = "& ([ScriptBlock]::Create([IO.File]::ReadAllText($env:FILE_ORGANIZER_SCRIPT)))"

      module_function

      def put(path)
        # Windows drops a dot or a space at the end of a name, and would take
        # some other file for this one.
        raise Unavailable, "its name ends with a dot or a space" if path.end_with?(".", " ")

        spare = spare_name(path)
        location = recycle(path, spare)
        finish(location, spare) if spare
        spare = nil
        location
      ensure
        put_back(path, spare) if spare
      end

      # A second name for the file, or nil where the disk has no such thing.
      # Windows announces that it will recycle a file even if that is too big
      # for the Recycle Bin, and then deletes it. This name keeps it.
      def spare_name(path)
        return if File.symlink?(path)

        spare = File.join(File.dirname(path), ".file_organizer-#{SecureRandom.hex(8)}.keep")
        File.link(path, spare)
        spare
      rescue SystemCallError, NotImplementedError
        nil
      end

      def recycle(path, spare)
        question = JSON.generate("path" => path.tr("/", "\\"), "mustFit" => spare.nil?)
        answer = SystemProgram.ask([{ "FILE_ORGANIZER_SCRIPT" => SCRIPT }, program, *arguments], question)
        return answer["location"].tr("\\", "/") if answer["location"]
        raise Unavailable, answer["unavailable"] if answer["unavailable"]
        raise Unavailable, "it is too big for the Recycle Bin" if answer["deleted"] && spare
        raise Failed, "Windows deleted it for good" if answer["deleted"]

        raise Failed, answer["message"] || "Windows gave no reason"
      end

      # The spare name goes once the file has been seen in the Recycle Bin.
      # Dropping a name takes the write protection off the file, which is one
      # and the same under both.
      def finish(location, spare)
        raise Failed, "it is not where Windows says" unless same_file?(location, spare)

        protected_mode = File.stat(spare).mode & 0o222 == 0
        File.unlink(spare)
        File.chmod(0o444, location) if protected_mode
      end

      # Unlike the numbers in File::Stat, this also holds for very long paths.
      def same_file?(path, spare)
        !File.symlink?(path) && File.identical?(path, spare)
      end

      # Only gives the file its old name if that is free.
      def put_back(path, spare)
        return Operations.discard(spare) if same_file?(path, spare)

        Operations.put_in_place(spare, path, replace: false)
      rescue Errno::EEXIST
        raise Failed, "another file has taken its place, and it is now called #{File.basename(spare)}"
      end

      def program
        File.join(ENV.fetch("SystemRoot", "C:/Windows"), "System32/WindowsPowerShell/v1.0/powershell.exe")
      end

      def arguments
        ["-NoLogo", "-NoProfile", "-NonInteractive", "-Command", LOADER]
      end
    end
  end
end
