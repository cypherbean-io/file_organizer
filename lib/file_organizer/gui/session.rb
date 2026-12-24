# frozen_string_literal: true

module FileOrganizer
  module Gui
    # The state the GUI keeps between requests: which directory is being
    # reviewed, how (read-only, dry run), and what it already knows about the
    # content of the files in it. Worker threads share a single Session, so
    # every read and write of that state goes through the mutex.
    class Session
      # Only this many directory entries are listed, so a directory with an
      # absurd number of them cannot exhaust memory or the page.
      MAX_ENTRIES = 5_000

      # How many detections are remembered before that memory is reset.
      MAX_DETECTIONS = 20_000

      # How many checksums are remembered before the oldest is forgotten. All
      # those of one listing have to fit, or looking for duplicates in a full
      # one would never be done.
      MAX_CHECKSUMS = MAX_ENTRIES

      # How many ids +copy_that_stays+ looks at, since each one takes a look at the
      # disk. The page sends no more than that.
      MAX_COPIES = 20

      # The answer to "which file does this id mean?". +error+ is :stale when
      # the id was handed out for a folder the session has since left, and
      # :missing when it names nothing usable here.
      Lookup = Struct.new(:info, :generation, :error, keyword_init: true)

      ID_FORMAT = /\A([0-9a-z]{1,12})\.([A-Za-z0-9_-]{1,700})\z/

      attr_reader :mode

      def initialize(directory, mode: :general, read_only: false, dry_run: false)
        @lock = Mutex.new
        @directory = directory
        @generation = 1
        @mode = mode
        @read_only = read_only
        @dry_run = dry_run && !read_only
        @stopped = false
        @detections = {}
        @checksums = {}
        @hashing = {}
        @leaving = Hash.new(0)
        @recent_folders = RecentFolders.new
      end

      # Read-only refuses every action that changes a file or hands it to
      # another program; it wins over dry run.
      def read_only?
        @read_only
      end

      def dry_run?
        @dry_run
      end

      def directory
        @lock.synchronize { @directory }
      end

      # Counts folder changes. Every file id carries the generation it was
      # handed out in, so a page still showing an earlier folder — another
      # tab, or a request already in flight — cannot act on a file of the
      # same name in the folder that replaced it.
      def generation
        @lock.synchronize { @generation }
      end

      # Returns nil on success, or a lowercase reason why the directory cannot
      # be used.
      def change_directory(path)
        expanded = File.expand_path(path)
        error = Directory.error(expanded)
        return error if error

        @lock.synchronize do
          @directory = expanded
          @generation += 1
          @detections.clear
        end
        nil
      rescue ArgumentError => e # File.expand_path on "~nosuchuser"
        e.message
      end

      # The folder as it is right now: { directory:, generation:,
      # entries: [FileInfo], truncated: }. The directory is re-read every time,
      # so the page never shows a listing that the filesystem has moved on
      # from, but a file's content is only examined again when the file
      # itself has changed.
      def listing
        directory, generation = @lock.synchronize { [@directory, @generation] }
        entries, truncated = Directory.entries(directory, limit: MAX_ENTRIES)
        entries.each { |info| reuse_detection(info) }
        { directory: directory, generation: generation, entries: entries, truncated: truncated }
      end

      # The opaque id the page uses for the file +name+ in the folder of
      # +generation+: the generation, then the name in URL-safe Base64.
      def id_for(name, generation = self.generation)
        "#{generation.to_s(36)}.#{Gui.encode_id(name)}"
      end

      # Resolves an opaque id from the browser to a fresh FileInfo.
      #
      # This is the only route from a request to the filesystem, and the reason
      # a crafted id cannot reach outside the directory being reviewed: the
      # decoded name has to be a single path component, and it is joined onto
      # the current directory rather than used as a path of its own — and only
      # if the id was handed out for that directory.
      def lookup(id)
        match = id.is_a?(String) && ID_FORMAT.match(id)
        return Lookup.new(error: :missing) unless match

        name = Gui.decode_id(match[2])
        return Lookup.new(error: :missing) if name.nil? || !Operations.single_component?(name)
        return Lookup.new(error: :missing) if Operations.mistakable?(name)

        directory, current = @lock.synchronize { [@directory, @generation] }
        return Lookup.new(error: :stale) unless match[1].to_i(36) == current

        info = FileInfo.new(File.join(directory, name))
        return Lookup.new(error: :missing) unless info.regular? || info.symlink?

        Lookup.new(info: reuse_detection(info), generation: current)
      rescue SystemCallError
        Lookup.new(error: :missing)
      end

      # The FileInfo an id resolves to, or nil.
      def find(id)
        lookup(id).info
      end

      # Returns [names, truncated?] for the real subdirectories.
      def subdirectories
        Directory.subdirectories(directory)
      end

      def parent
        current = directory
        parent = File.dirname(current)
        parent == current ? nil : parent
      end

      # Remembers +folder+ as one a file was copied or moved to.
      def remember_folder(folder)
        @recent_folders.add(folder)
      end

      # The folders files last went to, latest first, without the current one.
      def recent_folders
        @recent_folders.list(except: directory)
      end

      # SHA-256 of a regular file, as [:ok, hex]. A checksum is remembered
      # against the file's content_key, and only one is ever computed per
      # file at a time: asking again while it runs gives [:busy, nil] rather
      # than a second full read of what may be a very large file. Gives
      # [:stopped, nil] when the program stopped meanwhile. Raises
      # SystemCallError or IOError when the file cannot be read.
      def checksum(info)
        key = info.content_key
        @lock.synchronize do
          return [:ok, recall(key)] if @checksums.key?(key)
          return [:busy, nil] if @hashing.key?(key)

          @hashing[key] = true
        end

        begin
          digest = SafeFile.sha256(info.path, stop: -> { stopped? })
        ensure
          @lock.synchronize { @hashing.delete(key) }
        end
        return [:stopped, nil] if digest.nil?

        @lock.synchronize { remember(key, digest) }
        [:ok, digest]
      end

      # Tells the session that the file it knew as +info+ now has the path
      # +path+. Its checksum is kept, or a large file would have to be read
      # again only for having a new name.
      def renamed(info, path)
        now = FileInfo.new(path)
        return unless now.regular? && now.same_content_as?(info)

        @lock.synchronize do
          digest = @checksums.delete(info.content_key)
          remember(now.content_key, digest) if digest
        end
      rescue SystemCallError
        nil # gone again already, so there is nothing to remember
      end

      # Which files of the folder, as it is right now, have the same content —
      # as far as their checksums are remembered; +pending+ are the files whose
      # +checksum+ is still needed to tell. No file is read here, so the answer
      # is quick however large they are. Gives { generation:, pending:
      # [FileInfo], groups: [[FileInfo]], truncated: }; see Duplicates.groups
      # for the order.
      #
      # With +fresh+, the checksums of these files are forgotten first, so that
      # all of them are read anew. What a checksum is remembered against is the
      # size and the dates of a file, and there are ways to write to one that
      # show in neither.
      def duplicates(fresh: false)
        directory, generation = @lock.synchronize { [@directory, @generation] }
        entries, truncated = Directory.entries(directory, limit: MAX_ENTRIES)
        candidates = Duplicates.candidates(entries)
        known = @lock.synchronize do
          candidates.each { |info| @checksums.delete(info.content_key) } if fresh
          candidates.to_h { |info| [info, recall(info.content_key)] }
        end
        { generation: generation, truncated: truncated,
          pending: candidates.reject { |info| known[info] },
          groups: Duplicates.groups(candidates) { |info| known[info] } }
      end

      # Returns one of the files +ids+ stand for that has, at this moment, the
      # same content as +info+ without being that file under another name. A file
      # that has changed since its checksum was remembered, or that was never
      # read, is not known to be a copy of anything. For one that is, the two
      # are compared byte by byte: a checksum is remembered against the size
      # and the dates of a file, and not every change shows in those.
      #
      # A file that is leaving does not stay. Asked inside +taking_away+, two
      # requests cannot each rely on the file the other one moves: either this
      # one sees that the other file is leaving, or it looks for it only once
      # it has left.
      def copy_that_stays(info, ids)
        digest = @lock.synchronize { recall(info.content_key) }
        return unless digest && ids.is_a?(Array)

        ids.first(MAX_COPIES).each do |id|
          other = find(id)
          next if other.nil? || other.path == info.path || (info.inode && info.inode == other.inode)
          next unless stays_as_it_is?(other) && @lock.synchronize { recall(other.content_key) } == digest

          return other if same_bytes?(info, other) && still_stays?(info, other)
        rescue SystemCallError, IOError
          next
        end
        nil
      end

      # Whether what +copy_that_stays+ found still holds, without reading the
      # files again.
      def still_stays?(info, other)
        stays_as_it_is?(other) && unchanged?(info)
      rescue SystemCallError
        false
      end

      # Runs the block, which is about to move or delete +info+, and counts the
      # file as leaving until that is done: the file itself, by whatever name
      # and path it is asked for meanwhile, and whatever is at its path, should
      # another program save it anew.
      def taking_away(info)
        marks = marks_of(info)
        @lock.synchronize { marks.each { |mark| @leaving[mark] += 1 } }
        yield
      ensure
        @lock.synchronize { marks.each { |mark| @leaving.delete(mark) if (@leaving[mark] -= 1).zero? } }
      end

      # Tells long-running work (a checksum of a huge file) to give up: the
      # program is stopping.
      def stop!
        @lock.synchronize { @stopped = true }
      end

      def stopped?
        @lock.synchronize { @stopped }
      end

      private

      # Files that turn out to differ had a checksum that was out of date.
      def same_bytes?(info, other)
        same = SafeFile.same_content?(info.path, other.path, stop: -> { stopped? })
        @lock.synchronize { [info, other].each { |file| @checksums.delete(file.content_key) } } if same == false
        same
      end

      # In this order: see +copy_that_stays+.
      def stays_as_it_is?(info)
        @lock.synchronize { marks_of(info).none? { |mark| @leaving.key?(mark) } } && unchanged?(info)
      end

      # What a file is recognised by among those that are leaving.
      def marks_of(info)
        [info.path, info.inode].compact
      end

      def unchanged?(info)
        FileInfo.new(info.path).content_key == info.content_key
      end

      # Makes room for one more checksum. Call with the lock held.
      def remember(key, digest)
        @checksums.shift while @checksums.size >= MAX_CHECKSUMS
        @checksums[key] = digest
      end

      # A remembered checksum, or nil. What was last asked for is the last to
      # be forgotten. Call with the lock held.
      def recall(key)
        digest = @checksums.delete(key)
        @checksums[key] = digest if digest
        digest
      end

      # Type detection reads the head of the file. It is remembered against
      # FileInfo#content_key — which changes whenever the file is replaced,
      # resized or written to — so refreshing a large folder does not re-read
      # every file in it. Returns +info+.
      def reuse_detection(info)
        return info unless info.regular?

        key = info.content_key
        cached = @lock.synchronize { @detections[key] }
        if cached
          info.detection = cached
        else
          detection = info.detection
          @lock.synchronize do
            @detections.clear if @detections.size >= MAX_DETECTIONS
            @detections[key] = detection
          end
        end
        info
      end
    end
  end
end
