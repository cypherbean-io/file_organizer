# frozen_string_literal: true

module FileOrganizer
  # The interactive half of the file operations: prompts, confirmations and
  # terminal-safe reporting. All validation and every filesystem call lives in
  # Operations, which the GUI shares. Every change is confirmed before it
  # happens, and replacing something that is already there takes the whole
  # word "yes".
  #
  # Return convention: each action returns the file's current path after the
  # operation, or nil when the file no longer exists at any path we track
  # (deleted, or moved away). With +dry_run+ nothing is written and the
  # unchanged path always comes back.
  #
  # +recent+ is the RecentFolders a copy or move offers to pick from, and adds
  # its own destination to.
  module Actions
    module_function

    def rename(path, dry_run: false)
      new_name = Console.ask("New file name (blank to cancel):")
      return path if new_name.nil? || new_name.empty?

      check = Operations.check_rename(path, new_name)
      unless check.ready?
        report(check, cancelled: "rename cancelled")
        return path
      end

      old_name = Console.safe(File.basename(path))
      return path unless Console.confirm?("Rename #{old_name} to #{Console.safe(new_name)}?")

      finish(Operations.rename(path, new_name, dry_run: dry_run))
    end

    # Can be undone, so a y/N will do. Where there is no Trash, deleting for
    # good is offered in its place, and takes the whole word "yes".
    def trash(path, dry_run: false)
      return path unless Console.confirm?("Move #{Console.safe(File.basename(path))} to the #{Trash.name}?")

      result = Operations.trash(path, dry_run: dry_run)
      return finish(result) unless result.no_trash?

      report(result)
      delete(path, dry_run: dry_run)
    end

    def delete(path, dry_run: false)
      label = Console.safe(File.basename(path))
      return path unless Console.confirm_exactly_yes?("Permanently delete #{label}?")

      finish(Operations.delete(path, dry_run: dry_run))
    end

    def copy(path, dry_run: false, recent: RecentFolders.new)
      transfer(path, :copy, dry_run: dry_run, recent: recent)
    end

    def move(path, dry_run: false, recent: RecentFolders.new)
      transfer(path, :move, dry_run: dry_run, recent: recent)
    end

    # Kept for callers that validate a name before asking for anything else.
    def valid_filename?(name)
      Operations.valid_filename?(name)
    end

    def transfer(path, operation, dry_run: false, recent: RecentFolders.new)
      input = ask_destination(recent.list(except: File.dirname(path)))
      return path if input.nil? || input.empty?

      check = Operations.check_transfer(path, input)
      return finish(check) unless check.ready? || check.conflict? || check.missing?
      return path unless confirm_transfer(path, check, operation)

      result = Operations.transfer(path, input, operation, overwrite: check.conflict?,
                                                           create_folders: check.folders || [], dry_run: dry_run)
      recent.add(File.dirname(result.target)) if result.ok? && result.target
      finish(result)
    end

    # Only a number exactly as it is shown picks from the list. Anything else
    # is a path — "2026" is a perfectly good name for a folder — and what was
    # picked is named in full by the confirmation that follows.
    def ask_destination(folders)
      return Console.ask("Destination directory (blank to cancel):") if folders.empty?

      Console.say("  Recent destinations:")
      folders.each.with_index(1) { |folder, number| Console.say("    #{number}  #{Console.safe(folder)}") }
      input = Console.ask("Destination directory, or a number from the list (blank to cancel):")
      choice = (1..folders.size).find { |number| number.to_s == input }
      choice ? folders[choice - 1] : input
    end

    # A transfer onto a free name takes a y/N, and so does one into a folder
    # that has to be created; replacing a file that is already there is
    # irreversible and takes the whole word "yes".
    def confirm_transfer(path, check, operation)
      name = Console.safe(File.basename(path))
      if check.missing?
        confirm_new_folders(check, "#{operation} #{name} there")
      elsif check.conflict?
        Console.confirm_exactly_yes?("#{Console.safe(check.message)}. Overwrite it?")
      else
        destination = Console.safe(File.dirname(check.target))
        Console.confirm?("#{operation.capitalize} #{name} to #{destination}?")
      end
    end

    # Names every folder that would be created, so that a mistyped path is
    # seen for what it is before it becomes a tree of folders.
    def confirm_new_folders(check, purpose)
      report(check)
      folders = check.folders.map { |folder| Console.safe(folder) }
      return Console.confirm?("Create #{folders.first} and #{purpose}?") if folders.one?

      Console.say("  New folders:")
      folders.each { |folder| Console.say("    #{folder}") }
      Console.confirm?("Create them and #{purpose}?")
    end

    def finish(result)
      report(result)
      result.path
    end

    # Messages can contain file names and errno text, so they are sanitized
    # before they reach the terminal.
    def report(result, cancelled: nil)
      message = Console.safe(result.message)
      message = "#{message} — #{cancelled}." if result.conflict? && cancelled
      Console.say("  #{message}")
    end
  end
end
