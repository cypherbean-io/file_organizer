# frozen_string_literal: true

module FileOrganizer
  module Trash
    # Lends a LastingProgram to one after the other (Trash.put sees to that) and
    # keeps it in between, so that of several files only the first has to wait
    # for it to start.
    class Standby
      # So long it is kept without being needed.
      REST_SECONDS = 30

      # The block makes a new program, not yet started.
      def initialize(&make)
        @make = make
        @lock = Mutex.new
      end

      def lend
        program = take || @make.call
        yield program
      ensure
        keep(program) if program&.waiting?
      end

      private

      def take
        @lock.synchronize do
          @alarm&.kill
          take_resting
        end
      end

      def keep(program)
        @lock.synchronize do
          @alarm = Thread.new { end_later(program) }
          @resting = program
        end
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

      # Whoever takes it from +@resting+, with the lock held, is the only one
      # to have it.
      def take_resting
        program, @resting = @resting, nil
        program
      end
    end
  end
end
