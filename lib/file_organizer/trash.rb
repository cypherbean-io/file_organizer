# frozen_string_literal: true

require "rbconfig"

module FileOrganizer
  # Moves a file to the Trash of the system — the Recycle Bin on Windows —
  # from where it can be put back. Only Operations calls this.
  #
  # Every system does it in its own way, each in a module of its own. What
  # they share: a file is never deleted instead. Where there is no Trash for
  # it, it stays where it is and Unavailable says so.
  module Trash
    # There is no Trash for this file. It has not been touched.
    class Unavailable < Error; end

    # It went wrong in a way that is not the system's own error.
    class Failed < Error; end

    # The file is in the Trash, but something of it was left behind.
    class Incomplete < Error; end

    TURN = Mutex.new

    module_function

    # Returns where the file is now. Whatever the system reports, the file
    # has to be gone from its place for this to count as done.
    #
    # One file goes after the other, whichever tab it comes from: that there
    # is room for it in the Recycle Bin has to hold until it is there. It can
    # have to wait for that, so whatever is to be true of it is looked at once
    # it is its turn. The block is called then, too; if it raises, the file
    # stays.
    def put(path)
      undisturbed do
        in_turn do
          yield if block_given?
          before = File.lstat(path)
          location = system.put(path)
          raise Failed, "the system reported success, but the file is still there" if there?(path, before)

          location
        end
      end
    end

    # Nobody has to wait who is to stop.
    def in_turn
      Thread.handle_interrupt(Object => :on_blocking) { TURN.lock }
      begin
        yield
      ensure
        TURN.unlock
      end
    end

    # Runs the block so that it can finish what it has begun, or undo it,
    # whether we are stopped by Ctrl-C, even pressed repeatedly, or by the end
    # of our thread. Only the wait for another program is then cut short (see
    # SystemProgram). It takes a thread of its own, as nothing can hold back a
    # Ctrl-C in the main one.
    def undisturbed(&block)
      work = Thread.new do
        Thread.current.report_on_exception = false # +value+ raises it
        Thread.handle_interrupt(Object => :never, &block)
      end
      work.value
    rescue ThreadError => e
      raise Failed, e.message
    ensure
      finish(work) if work
    end

    # Its own error is not of interest here: +value+ has raised it, unless a
    # Ctrl-C came first, and then that is what counts.
    def finish(work)
      work.kill.join
    rescue StandardError
      nil
    end

    def system
      case RbConfig::CONFIG["host_os"]
      when /darwin/i then Mac
      when /mswin|mingw|cygwin/i then Windows
      else Freedesktop
      end
    end

    # What people know it as.
    def name
      system == Windows ? "Recycle Bin" : "Trash"
    end

    def there?(path, before)
      File.lstat(path).ino == before.ino
    rescue Errno::ENOENT
      false
    end
  end
end

require_relative "trash/system_program"
require_relative "trash/lasting_program"
require_relative "trash/standby"
require_relative "trash/freedesktop"
require_relative "trash/mac"
require_relative "trash/windows"
