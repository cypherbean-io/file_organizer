# frozen_string_literal: true

require "rbconfig"
require "securerandom"

module FileOrganizer
  # The file operations themselves, with no user interaction: every input is
  # validated, nothing is overwritten unless the caller explicitly asks for
  # it, no operation ever writes through a symbolic link, and the outcome is
  # reported through a Result. Both front ends (the interactive CLI and the
  # GUI) go through this module, so the safety rules live in exactly one
  # place.
  #
  # Each change comes in two halves. +check_rename+ and +check_transfer+
  # validate a request without touching anything, so the terminal can ask
  # for confirmation in between; +rename+ and +transfer+ repeat that check
  # themselves before acting, so a caller that skips straight to them (the
  # GUI) gets exactly the same protection.
  #
  # Result#path follows the convention used throughout the program: the file's
  # current path after the operation, or nil when the file no longer exists at
  # any path we track (deleted, or moved away). With +dry_run+ nothing is
  # written and the unchanged path always comes back. Messages are returned
  # raw — each front end sanitizes them for its own medium.
  module Operations
    FILENAME_MAX_BYTES = 255

    # Every folder that has to be created is named in full to whoever is to
    # agree to it, which stops making sense — and gets expensive — long before
    # a path is as long as a request to the GUI can make it.
    PATH_MAX_BYTES = 4096
    NEW_FOLDERS_MAX = 32

    # A file name that is not valid UTF-8 must not make the validation itself
    # raise, so the checks below are byte-wise. \p{Cc} covers C0, DEL and C1;
    # C0 and DEL are single bytes, C1 is this two-byte sequence in UTF-8.
    C1_BYTES = /\xC2[\x80-\x9F]/n

    # +target+ is where the file would go; +exists+ says whether something is
    # already there. Both are set on the :ready result of a check. A copy or
    # move that went ahead (or, in a dry run, would have) says where to in
    # +target+ too. +folders+ are the folders that have to be created first,
    # outermost first. +note+ is set if the message is worth reading although
    # all went well.
    Result = Struct.new(:status, :path, :message, :target, :exists, :folders, :note, keyword_init: true) do
      def ok?
        status == :ok
      end

      # A check passed: the operation may go ahead once the user agrees.
      def ready?
        status == :ready
      end

      # The operation was refused because it would have destroyed something;
      # retry with overwrite: true to go ahead.
      def conflict?
        status == :conflict
      end

      # The operation was refused because +folders+ are not there; retry with
      # create_folders: naming them all to have them created.
      def missing?
        status == :missing
      end

      # The file is still in its place, because there is no Trash for it.
      # Whether to delete it for good instead is another question.
      def no_trash?
        status == :no_trash
      end

      def error?
        status == :error
      end
    end

    # Windows drops these at the end of a name. For a name that has them all
    # the same it would act on another file, the one without.
    WINDOWS_DROPS = /[. ]\z/n

    module_function

    # --- rename ---------------------------------------------------------------

    def check_rename(path, new_name)
      return mistakable(path) if mistakable?(path)
      unless valid_filename?(new_name)
        return failure(path, "Invalid name: no path separators, control characters, '.' or '..'.")
      end

      if mistakable?(new_name)
        return failure(path, "Invalid name: Windows drops a dot or a space at the end of a name.")
      end

      return success(path, "The name is unchanged — nothing to do.") if new_name == File.basename(path)

      target = File.join(File.dirname(path), new_name)
      if present?(target) && !case_only_rename?(path, target)
        return conflict(path, "A file named #{new_name} already exists")
      end

      ready(path, target, exists: false)
    end

    def rename(path, new_name, dry_run: false)
      check = check_rename(path, new_name)
      return check unless check.ready?

      label = "#{File.basename(path)} to #{new_name}"
      return preview(path, "rename #{label}") if dry_run

      rename_without_clobber(path, check.target, case_only_rename?(path, check.target))
      success(check.target, "Renamed to #{new_name}.")
    rescue SystemCallError => e
      failure(path, "Rename failed: #{e.message}")
    end

    # On a case-insensitive filesystem "notes.txt" and "Notes.TXT" name the
    # same directory entry, so renaming one to the other is a rename, not a
    # collision. It has to be that very entry — compared with lstat, which
    # does not follow links — and a name that differs only in case: a
    # symlink and the file it points at, or two hard links to one file, are
    # separate entries, and renaming one onto the other would destroy it.
    def case_only_rename?(path, target)
      return false unless same_entry?(path, target)

      fold_case(File.basename(path)) == fold_case(File.basename(target))
    end

    def same_entry?(path, target)
      a = File.lstat(path)
      b = File.lstat(target)
      a.dev == b.dev && a.ino == b.ino
    rescue SystemCallError
      false
    end

    def fold_case(name)
      name.unicode_normalize(:nfc).downcase(:fold)
    rescue ArgumentError, Encoding::CompatibilityError # not valid UTF-8
      name.b.downcase
    end

    # --- trash and delete -----------------------------------------------------

    # Never deletes anything: where there is no Trash the file stays. The block
    # is called right before the file goes; if it raises, the file stays, too.
    def trash(path, dry_run: false, &before)
      return mistakable(path) if mistakable?(path)

      name = File.basename(path)
      return preview(path, "move #{name} to the #{Trash.name}") if dry_run

      Trash.put(path, &before)
      success(nil, "Moved #{name} to the #{Trash.name}.")
    rescue Trash::Incomplete => e
      message = text("Moved ", name, " to the #{Trash.name}, but ", e.message, ".")
      Result.new(status: :ok, message: message, note: true)
    rescue Trash::Unavailable => e
      message = text(name, " cannot go to the #{Trash.name}: ", e.message, ".")
      Result.new(status: :no_trash, path: path, message: message)
    rescue Trash::Failed, SystemCallError => e
      failure(present?(path) ? path : nil, text("Could not move ", name, " to the #{Trash.name}: ", e.message, "."))
    end

    # Joined as bytes: a name and the system's message about it can be in
    # different encodings, and joining those can raise.
    def text(*parts)
      parts.map(&:b).join.force_encoding(Encoding::UTF_8)
    end

    # Looks at the path as it is: File.basename drops them on Windows as well.
    def mistakable?(path)
      windows? && WINDOWS_DROPS.match?(path.b)
    end

    def mistakable(path)
      failure(path, "Windows cannot tell this file from another one, because its name ends with a dot or a space.")
    end

    def windows?
      RbConfig::CONFIG["host_os"].match?(/mswin|mingw|cygwin/i)
    end

    def delete(path, dry_run: false)
      return mistakable(path) if mistakable?(path)
      return preview(path, "delete #{File.basename(path)}") if dry_run

      File.unlink(path) # removes a symlink itself, never its target
      success(nil, "Deleted #{File.basename(path)}.")
    rescue SystemCallError => e
      failure(path, "Delete failed: #{e.message}")
    end

    # --- copy and move --------------------------------------------------------

    def copy(path, destination, **options)
      transfer(path, destination, :copy, **options)
    end

    def move(path, destination, **options)
      transfer(path, destination, :move, **options)
    end

    # A :ready result means the transfer may go ahead; :conflict means a file
    # is already at the target and only overwrite: true lets it be replaced;
    # :missing means the destination folder is not there; :ok means there is
    # nothing to do; :error says why it is refused.
    #
    # +create_folders+ are the folders the user has agreed to have created. It
    # is a list and not a yes or no because what is missing can change while
    # the question is open: when a disk is unmounted, a yes to one new folder on
    # it must not build its whole tree under the empty mount point.
    #
    # A relative destination is taken from the folder the file is in, not from
    # wherever the program was started.
    def check_transfer(path, destination, overwrite: false, create_folders: [])
      return mistakable(path) if mistakable?(path)
      return failure(path, "Only regular files can be copied or moved.") unless File.lstat(path).file?

      destination_dir = File.expand_path(destination, File.dirname(path))
      if destination_dir.bytesize > PATH_MAX_BYTES
        return failure(path, "That destination is too long: at most #{PATH_MAX_BYTES} bytes.")
      end

      folders = missing_folders(destination_dir)
      error = folders.empty? ? destination_error(destination_dir) : new_folder_error(folders)
      return failure(path, error) if error
      return missing(path, folders) if (folders - create_folders).any?

      target = File.join(destination_dir, File.basename(path))
      return ready(path, target, exists: false, folders: folders) if folders.any?

      # Before asking whether it is the same file, which follows a link: one
      # that leads back to the source is not a copy of it.
      error = target_error(target)
      return failure(path, error) if error

      if File.identical?(path, target)
        return success(path, "Source and destination are the same file — nothing to do.")
      end

      exists = present?(target)
      return conflict(path, "#{File.basename(path)} already exists in #{destination_dir}") if exists && !overwrite

      ready(path, target, exists: exists)
    rescue SystemCallError => e
      failure(path, "Cannot use that file: #{e.message}")
    rescue ArgumentError, EncodingError => e # File.expand_path on "~nosuchuser"
      failure(path, e.message)
    end

    def transfer(path, destination, operation, overwrite: false, create_folders: [], dry_run: false)
      check = check_transfer(path, destination, overwrite: overwrite, create_folders: create_folders)
      return check unless check.ready?
      return preview_transfer(path, check, operation) if dry_run

      with_new_folders(check.folders) do
        if operation == :copy
          copy_bytes(path, check.target, replace: check.exists)
          success(path, "Copied to #{check.target}.", target: check.target)
        else
          move_bytes(path, check.target, replace: check.exists)
          success(nil, "Moved to #{check.target}.", target: check.target)
        end
      end
    rescue SystemCallError, IOError, ArgumentError => e
      failure(path, "#{operation.capitalize} failed: #{e.message}")
    end

    def preview_transfer(path, check, operation)
      creating = "create #{check.folders.last} and " if check.folders.any?
      preview(path, "#{creating}#{operation} #{File.basename(path)} to #{check.target}", target: check.target)
    end

    # --- names ----------------------------------------------------------------

    # A name the user asks us to create: a single path component, and free of
    # control characters, which have no business in a new file name.
    def valid_filename?(name)
      return false unless single_component?(name)
      return false if name.include?("/") || name.include?("\\")
      return false if name.each_byte.any? { |byte| byte < 0x20 || byte == 0x7F }
      return false if C1_BYTES.match?(name.b)

      true
    end

    # A name that already exists in a directory, which the filesystem allows to
    # contain almost anything. Rejecting the separators and ".." is what makes
    # path traversal through a crafted name impossible; a control character in
    # an existing name is only a display problem, and refusing to touch such a
    # file would mean refusing to help clean it up.
    def single_component?(name)
      return false unless name.is_a?(String)
      return false if name.empty? || name.bytesize > FILENAME_MAX_BYTES
      return false if [".", ".."].include?(name)
      return false if name.include?("\0")

      separators = [File::SEPARATOR, File::ALT_SEPARATOR].compact
      separators.none? { |separator| name.include?(separator) }
    end

    # --- checks ---------------------------------------------------------------

    def destination_error(dir)
      return "Broken symbolic link: #{dir}" if File.symlink?(dir) && !File.exist?(dir)

      error = Directory.error(dir, access: :write)
      error&.sub(/\A./, &:upcase)
    end

    # The folders that have to be created for +dir+ to exist, outermost first;
    # empty when it is there already, whatever it is.
    def missing_folders(dir)
      folders = []
      while absent?(dir) && dir != File.dirname(dir)
        folders.unshift(dir)
        dir = File.dirname(dir)
      end
      folders
    end

    # Nothing by that name. A link counts as something, even one that leads
    # nowhere, and so does a name we are not allowed to look up. EINVAL is
    # what Windows says to a name that it does not allow.
    def absent?(path)
      File.lstat(path)
      false
    rescue Errno::ENOENT, Errno::ENOTDIR, Errno::ENAMETOOLONG, Errno::EINVAL
      true
    rescue SystemCallError
      false
    end

    # The folder the first new one goes into has to be usable like any other
    # destination, and the new names have to be ones we would give a file.
    #
    # The message is plain ASCII: the name may be in an encoding that has no
    # character for anything fancier, and joining the two would raise.
    def new_folder_error(folders)
      if folders.size > NEW_FOLDERS_MAX
        return "That destination needs #{folders.size} new folders: at most #{NEW_FOLDERS_MAX} are created at once."
      end

      invalid = folders.map { |folder| File.basename(folder) }.find { |name| !valid_filename?(name) }
      if invalid
        return "Invalid folder name (no path separators or control characters, " \
               "at most #{FILENAME_MAX_BYTES} bytes): #{invalid}"
      end

      destination_error(File.dirname(folders.first))
    end

    # A destination name that is taken by anything but a plain file is
    # refused outright. Writing through a symbolic link would put the data
    # wherever the link points — outside the directory the user picked, and
    # under a name the confirmation never mentioned. A directory at that name
    # would quietly turn "replace that file" into "put it inside", and a named
    # pipe or device would swallow the copy or hang it.
    def target_error(target)
      stat = File.lstat(target)
      name = File.basename(target)
      return "#{name} in that directory is a symbolic link — refusing to write through it." if stat.symlink?
      return "#{name} in that directory is a directory, not a file." if stat.directory?
      return "#{name} in that directory is not a regular file — refusing to replace it." unless stat.file?

      nil
    rescue Errno::ENOENT
      nil
    end

    def present?(path)
      File.exist?(path) || File.symlink?(path)
    end

    # --- filesystem -----------------------------------------------------------

    # Creates +folders+ (outermost first), then runs the block. When that does
    # not work out — or is interrupted — the ones created here are removed
    # again, so that a copy or move reported as failed has changed nothing.
    # rmdir(2) only ever removes an empty folder, so nothing that was put in
    # one meanwhile can be lost.
    #
    # Each new name is flushed to disk like that of a copy (see
    # +flush_directory+): a move to another disk removes the original, which
    # must not hang on a folder a power cut can still take.
    def with_new_folders(folders)
      made = []
      finished = false
      folders.each do |folder|
        made << folder if make_folder(folder)
        flush_directory(File.dirname(folder))
      end
      result = yield
      finished = true
      result
    ensure
      made.reverse_each { |folder| remove_empty_folder(folder) } unless finished
    end

    # Returns whether the folder was created here. One that something else
    # created since the check will do as well, but not a link at that name:
    # mkdir(2) does not follow one, and neither do we.
    def make_folder(folder)
      Dir.mkdir(folder)
      true
    rescue Errno::EEXIST
      raise unless File.lstat(folder).directory?

      false
    end

    def remove_empty_folder(folder)
      Dir.rmdir(folder)
    rescue SystemCallError
      nil
    end

    # A case-only rename is the one rename that has to replace the name it
    # goes to (it is the same entry). Anything else must not clobber a name
    # taken in the moment since the check.
    def rename_without_clobber(path, target, case_only)
      return File.rename(path, target) if case_only
      return put_in_place(path, target, replace: false) if File.lstat(path).file?

      # link(2) on a symlink follows it on some systems, so a link is
      # renamed directly, after one more look at the target.
      raise Errno::EEXIST, target if present?(target)

      File.rename(path, target)
    end

    # Gives +from+ the name +to+. With replace: false the name is staked out
    # with link(2), which fails if something took it since the check, and
    # only then is the old name dropped — rename(2) would silently replace
    # it. Where hard links are not supported it falls back to the rename,
    # after one more look. rename(2) replaces a name itself, never what a
    # link at that name points to.
    def put_in_place(from, to, replace:)
      return File.rename(from, to) if replace

      begin
        File.link(from, to)
      rescue Errno::EEXIST, Errno::EXDEV
        raise
      rescue SystemCallError
        raise Errno::EEXIST, to if present?(to)

        return File.rename(from, to)
      end
      drop_old_name(from, to)
    end

    # The second half of a rename made with link(2): +from+ and +to+ are now
    # two names for one file. If the old one cannot be dropped — the folder
    # may not allow it — the new one is taken back, so that a rename or move
    # reported as failed has changed nothing. It is only taken back while it
    # is still that file, and never once the old name is gone, since it is
    # then all that is left of the file.
    def drop_old_name(from, to)
      File.unlink(from)
    rescue Errno::ENOENT
      nil
    rescue SystemCallError => e
      discard(to) if same_entry?(from, to)
      raise unless same_entry?(from, to)

      raise e.class, "#{from} could not be removed, and #{to} is now a second name for the same file"
    end

    # The copy is written under a temporary name in the destination directory
    # and only put in place once it is complete, so an interrupted copy never
    # leaves a truncated file under the real name, and a file it replaces
    # survives until the new one is ready. The temporary file is created with
    # O_EXCL and O_NOFOLLOW, its permissions are set through the descriptor
    # and its timestamps with lutime, so a link planted along the way can
    # redirect none of it. Permission bits and timestamps are carried over;
    # set-user-ID and set-group-ID bits are not. With +flush+ the bytes are on
    # disk before the copy gets its name.
    def copy_bytes(source, target, replace:, flush: false)
      stat = File.lstat(source)
      temp = File.join(File.dirname(target), ".file_organizer-#{SecureRandom.hex(8)}.part")
      flags = File::WRONLY | File::CREAT | File::EXCL | SafeFile::NOFOLLOW
      File.open(temp, flags, 0o600) do |output|
        output.binmode
        SafeFile.open(source) { |input| IO.copy_stream(input, output) }
        output.chmod(stat.mode & 0o777)
        output.fsync if flush
      end
      set_times(temp, stat)
      put_in_place(temp, target, replace: replace)
      temp = nil
    ensure
      discard(temp) if temp
    end

    # rename(2) and link(2) work on names, so a move cannot write through a
    # link either. Across filesystems it falls back to the copy above, and
    # the source is only removed once that succeeded and has reached the disk,
    # so a power cut cannot take both. If it cannot be removed, the complete
    # copy stays, and the error says that it is there.
    def move_bytes(source, target, replace:)
      put_in_place(source, target, replace: replace)
    rescue Errno::EXDEV
      copy_bytes(source, target, replace: replace, flush: true)
      remove_copied(source, target)
    end

    def remove_copied(source, target)
      flush_directory(File.dirname(target))
      begin
        File.unlink(source)
      rescue Errno::ENOENT
        nil
      end
    rescue SystemCallError => e
      raise e.class, "copied to #{target}, but the original could not be removed"
    end

    # A new name is only safe once the folder holding it is on disk as well.
    # Windows and some filesystems have no way to ask for that, and a folder
    # may allow new files but not reading; those are left at the flushed file.
    def flush_directory(directory)
      File.open(directory, &:fsync)
    rescue Errno::EACCES, Errno::EPERM, Errno::EINVAL, Errno::EISDIR, Errno::EBADF, Errno::ENOTSUP, NotImplementedError
      nil
    end

    def set_times(path, stat)
      File.lutime(stat.atime, stat.mtime, path)
    rescue NotImplementedError # no lutimes(2) here, and no symlinks to fear
      File.utime(stat.atime, stat.mtime, path)
    end

    def discard(path)
      File.unlink(path)
    rescue SystemCallError
      nil
    end

    # --- results --------------------------------------------------------------

    def ready(path, target, exists:, folders: [])
      Result.new(status: :ready, path: path, target: target, exists: exists, folders: folders)
    end

    def preview(path, description, target: nil)
      success(path, "[dry run] would #{description}.", target: target)
    end

    def success(path, message, target: nil)
      Result.new(status: :ok, path: path, message: message, target: target)
    end

    def failure(path, message)
      Result.new(status: :error, path: path, message: message)
    end

    def conflict(path, message)
      Result.new(status: :conflict, path: path, message: message)
    end

    def missing(path, folders)
      Result.new(status: :missing, path: path, message: "Does not exist: #{folders.last}", folders: folders)
    end
  end
end
