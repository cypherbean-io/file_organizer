# frozen_string_literal: true

module FileOrganizer
  module Trash
    # Lends out a LastingProgram and keeps it afterwards for whoever comes
    # next, so that of several files only the first has to wait for it to
    # start. Nobody waits for anybody: whoever comes while it is lent out gets
    # one of their own.
    class Standby
      # So long it is kept without being needed.
      REST_SECONDS = 30

      # The block makes a new program, not yet started.
      def initialize(&make)
        @make = make
        @lock = Mutex.new
      end

      # With +anew+ it is one that nobody has asked before or will ask later.
      def lend(anew: false)
        program = (take unless anew) || @make.call
        yield program
      ensure
        if anew
          program&.close
        elsif program&.waiting?
          keep(program)
        end
      end

      private

      # Whoever takes it from +@resting+, with the lock held, is the only one
      # to have it.
      def take
        @lock.synchronize do
          @alarm&.kill
          take_resting
        end
      end

      def keep(program)
        surplus = @lock.synchronize do
          alarm = Thread.new { end_later(program) }
          @alarm&.kill
          @alarm = alarm
          former, @resting = @resting, program
          former
        end
        surplus&.close
      rescue ThreadError # nothing would end it later
        program.close
      end

      # Only the wait can be cut short: by +take+, or because we are quitting.
      # Then it notices by itself that there is nobody left to ask it.
      def end_later(program)
        Thread.handle_interrupt(Object => :never) do
          Thread.handle_interrupt(Object => :immediate) { sleep REST_SECONDS }
          program = @lock.synchronize { @resting.equal?(program) ? take_resting : nil }
          program&.close
        end
      end

      def take_resting
        program, @resting = @resting, nil
        program
      end
    end
  end
end
