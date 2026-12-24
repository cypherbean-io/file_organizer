# frozen_string_literal: true

require "digest"

module FileOrganizer
  # Opens files for reading without ever following a symbolic link.
  #
  # Every path the program reads has been classified with lstat first.
  # Re-opening it with O_NOFOLLOW makes sure the bytes that get read still
  # come from the regular file that was classified, and not from something
  # swapped in behind it. O_NONBLOCK keeps a named pipe from parking the
  # process forever in open(2) if one appears at that path, and the fstat
  # after opening refuses it before a read could park it instead.
  #
  # Windows has neither flag. What Ruby calls O_NONBLOCK there has the value
  # of O_WRONLY, and a file opened with it cannot be read at all. In place of
  # O_NOFOLLOW, the file that was opened is compared with the entry at that
  # path itself, before anything is read from it.
  module SafeFile
    NOFOLLOW = defined?(File::NOFOLLOW) ? File::NOFOLLOW : 0
    ACCESS_MODES = File::RDONLY | File::WRONLY | File::RDWR
    NONBLOCK = defined?(File::NONBLOCK) && (File::NONBLOCK & ACCESS_MODES).zero? ? File::NONBLOCK : 0
    CHUNK_BYTES = 1 << 20
    FLAGS = File::RDONLY | NOFOLLOW | NONBLOCK | (defined?(File::BINARY) ? File::BINARY : 0)

    module_function

    def open(path)
      io = File.open(path, FLAGS)
      begin
        raise Errno::EINVAL, "not a regular file: #{path}" unless io.stat.file?
        raise Errno::ELOOP, path if NOFOLLOW.zero? && followed_link?(io, path)
      rescue SystemCallError
        io.close
        raise
      end
      io.binmode
      return io unless block_given?

      begin
        yield io
      ensure
        io.close
      end
    end

    # Whether +io+, opened from +path+, is some other file than the entry at
    # +path+ itself: what a link there points to, or what was there before.
    def followed_link?(io, path)
      entry = File.lstat(path)
      entry.symlink? || entry.ino != io.stat.ino
    end

    # Reads at most +length+ bytes; returns nil at end of file.
    def read(path, length)
      open(path) { |io| io.read(length) }
    end

    # Streamed in 1 MiB chunks, so even a huge file never lands in memory,
    # and read without following a link so the digest describes the file
    # that was inspected rather than whatever a link now points at. +stop+,
    # when given, is asked between chunks; returns nil if it said to stop.
    def sha256(path, stop: nil)
      digest = Digest::SHA256.new
      open(path) do |io|
        while (chunk = io.read(CHUNK_BYTES))
          return nil if stop&.call

          digest.update(chunk)
        end
      end
      digest.hexdigest
    end

    # Whether two files hold the same bytes, read the same way. Returns nil if
    # +stop+ said to stop before that was certain.
    def same_content?(path, other, stop: nil)
      open(path) do |one|
        open(other) do |two|
          loop do
            return nil if stop&.call

            chunk = one.read(CHUNK_BYTES)
            return false unless chunk == two.read(CHUNK_BYTES)
            return true if chunk.nil?
          end
        end
      end
    end
  end
end
