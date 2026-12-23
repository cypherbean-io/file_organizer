# frozen_string_literal: true

require "fileutils"
require "securerandom"

module FileOrganizer
  module Trash
    # The Trash that Linux desktops share, by the rules of
    # https://specifications.freedesktop.org/trash/latest/ : the file goes to
    # "files", and "info" gets a record of where it was and when it left.
    #
    # A file is only ever renamed into a Trash on its own disk. If that disk
    # has none and none can be made, there is no Trash for it.
    module Freedesktop
      NAME_MAX_BYTES = 255
      RECORD = ".trashinfo"

      # Names tried with a number before giving a random one, and how many in
      # all before giving up.
      NUMBERED_NAMES = 100
      NAMES = 110

      module_function

      def put(path)
        folder = File.realpath(File.dirname(path))
        path = join(folder, File.basename(path))
        refuse_what_is_in_the_trash(path)
        device = File.lstat(folder).dev # not the file's, which some file systems make up

        if (trash = home_trash(device))
          store(path, trash, path)
        else
          top = top_folder(path, device)
          store(path, volume_trash(top), path.b.delete_prefix(top.b).delete_prefix("/"))
        end
      rescue Errno::EXDEV
        raise Unavailable, "the Trash is on another disk"
      end

      # As bytes: names need not be valid text, and joining such a one to
      # another can raise.
      def join(*names)
        names.map(&:b).join("/").squeeze("/").force_encoding(Encoding::UTF_8)
      end

      # Moves +path+ into +trash+, recorded as having been at +origin+. The
      # record comes first and stakes out the name, so that two programs
      # never settle on the same one.
      def store(path, trash, origin)
        text = "[Trash Info]\nPath=#{escape(origin)}\nDeletionDate=#{Time.now.strftime('%Y-%m-%dT%H:%M:%S')}\n"
        entry = File.lstat(path)
        (1..NAMES).each do |number|
          name = name_in_trash(File.basename(path), number)
          target = join(trash, "files", name)
          next if Operations.present?(target)

          moved = with_record(join(trash, "info", name + RECORD), text, target, entry) do
            Operations.rename_without_clobber(path, target, false)
            true
          ensure
            # Interrupted halfway, the file has both names.
            Operations.discard(target) if Operations.same_entry?(path, target)
          end
          return target if moved
        end
        raise Failed, "no free name was found in the Trash"
      end

      # Runs the block, which is to move the file +entry+ to +target+. False
      # if one of the two names turned out to be taken. However this ends, the
      # record only stays if the file has arrived.
      def with_record(record, text, target, entry)
        created = false
        File.open(record, File::WRONLY | File::CREAT | File::EXCL | SafeFile::NOFOLLOW, 0o600) do |file|
          created = true
          file.write(text)
          file.flush
        end
        yield
      rescue Errno::EEXIST
        false
      ensure
        Operations.discard(record) if created && !arrived?(target, entry)
      end

      def arrived?(target, entry)
        there = File.lstat(target)
        there.dev == entry.dev && there.ino == entry.ino
      rescue SystemCallError
        false
      end

      # The same name if it is free, then with a number. It only has to be
      # unique: the record knows the real one.
      def name_in_trash(name, number)
        name = name.b
        extension = File.extname(name)
        extension = "" if extension.bytesize > 32
        mark = "" if number == 1
        mark ||= ".#{number <= NUMBERED_NAMES ? number : SecureRandom.hex(8)}"
        room = NAME_MAX_BYTES - RECORD.bytesize - mark.bytesize - extension.bytesize
        stem = name.delete_suffix(extension)
        stem = stem.byteslice(0, [room, 0].max).force_encoding(Encoding::UTF_8).scrub("").b if stem.bytesize > room
        (stem + mark + extension).force_encoding(Encoding::UTF_8)
      end

      def escape(path)
        path.b.gsub(%r{[^A-Za-z0-9\-_.~/]}n) { |byte| format("%%%02X", byte.ord) }
      end

      # --- finding the Trash --------------------------------------------------

      # The user's own Trash, if it is on the disk +device+. Made if need be.
      def home_trash(device)
        trash = home_trash_path
        return if trash.nil?

        nearest = trash
        nearest = File.dirname(nearest) until File.exist?(nearest)
        return unless File.stat(nearest).dev == device

        FileUtils.mkdir_p(File.dirname(trash), mode: 0o700)
        [trash, File.join(trash, "files"), File.join(trash, "info")].each { |folder| make_folder(folder) }
        trash
      end

      def home_trash_path
        data = ENV["XDG_DATA_HOME"].to_s
        data = File.join(Dir.home, ".local/share") unless data.start_with?("/")
        File.join(data, "Trash")
      rescue ArgumentError # no home folder
        nil
      end

      # The Trash of a disk with the top folder +top+: a folder of our own
      # in the one it has for everyone, or else right at the top. Anyone may
      # be able to write there, so nothing is used that is a link or belongs
      # to some other user, who could swap what is in it.
      def volume_trash(top)
        shared = File.join(top, ".Trash")
        trash = own_folder(File.join(shared, Process.uid.to_s)) if safely_shared?(shared)
        trash ||= own_folder(File.join(top, ".Trash-#{Process.uid}"))
        unless trash && %w[files info].all? { |name| own_folder(File.join(trash, name)) }
          raise Unavailable, "the disk it is on has no Trash, and none can be made there"
        end

        trash
      end

      def safely_shared?(folder)
        stat = File.lstat(folder)
        stat.directory? && stat.sticky? && [0, Process.uid].include?(stat.uid)
      rescue SystemCallError
        false
      end

      def own_folder(folder)
        make_folder(folder)
        stat = File.lstat(folder)
        folder if stat.directory? && stat.owned?
      rescue SystemCallError
        nil
      end

      def make_folder(folder)
        Dir.mkdir(folder, 0o700)
      rescue Errno::EEXIST
        nil
      end

      # The outermost folder above +path+ that is still on the same disk.
      def top_folder(path, device)
        folder = File.dirname(path)
        folder = File.dirname(folder) until folder == "/" || File.lstat(File.dirname(folder)).dev != device
        folder
      end

      def refuse_what_is_in_the_trash(path)
        home = Directory.resolve(home_trash_path)
        uid = Process.uid
        return unless (home && path.b.start_with?("#{home}/".b)) ||
                      path.b.match?(%r{/\.Trash(-#{uid}|/#{uid})/(files|info)/}n)

        raise Unavailable, "it is in the Trash already"
      end
    end
  end
end
