# frozen_string_literal: true

module FileOrganizer
  # The folders files were last copied or moved to, latest first, so that the
  # next file can be sent to one of them without spelling it out again. Kept in
  # memory only: the list is gone when the program stops.
  #
  # The GUI's worker threads share one, so the list is only ever looked at or
  # replaced under the lock. The filesystem is asked outside it, so that a
  # folder on a disk that does not answer cannot hold up the other threads.
  class RecentFolders
    LIMIT = 6

    def initialize
      @lock = Mutex.new
      @folders = []
    end

    # A folder that is not there — a dry run only imagines creating one — is
    # not worth a place in the list.
    def add(folder)
      return unless File.directory?(folder)

      @lock.synchronize { @folders = [folder, *(@folders - [folder])].first(LIMIT) }
    end

    # The folders that are still there, without +except+: the folder being
    # reviewed, where the files already are.
    def list(except: nil)
      folders = @lock.synchronize { @folders.dup }
      folders.select { |folder| folder != except && File.directory?(folder) }
    end
  end
end
