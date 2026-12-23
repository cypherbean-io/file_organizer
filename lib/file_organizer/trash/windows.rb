# frozen_string_literal: true

module FileOrganizer
  module Trash
    # Windows: asks the shell itself (IFileOperation) through PowerShell, which
    # comes with every Windows. See windows.ps1 for how that makes sure that a
    # file is never deleted where there is no Recycle Bin for it.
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

        answer = SystemProgram.ask([{ "FILE_ORGANIZER_SCRIPT" => SCRIPT }, program, *arguments], path.tr("/", "\\"))
        return answer["location"].tr("\\", "/") if answer["location"]
        raise Unavailable, answer["unavailable"] if answer["unavailable"]

        raise Failed, answer["message"] || "the system gave no reason"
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
