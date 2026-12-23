# frozen_string_literal: true

module FileOrganizer
  module Trash
    # Lends a LastingProgram to one after the other and keeps it in between, so
    # that of several files only the first has to wait for it to start. Whoever
    # comes while it is lent out waits for their turn: what it finds out about
    # the Trash for one file has to hold until that file is there.
    class Standby
      # So long it is kept without being needed.
      REST_SECONDS = 30

      # The block makes a new program, not yet started.
      def initialize(&make)
        @make = make
        @turn = Mutex.new
      end

      def lend
        # Nobody has to wait who is to stop.
        Thread.handle_interrupt(Object => :on_blocking) { @turn.lock }
        begin
          program = take || @make.call
          yield program
        ensure
          keep(program) if program&.waiting?
          @turn.unlock
        end
      end

      private

      # This, +keep+ and +take_resting+ are only for whoever has the turn.
      def take
        @alarm&.kill
        take_resting
      end

      def keep(program)
        @alarm = Thread.new { end_later(program) }
        @resting = program
      rescue ThreadError # nothing would end it later
        program.close
      end

      # Only the wait can be cut short: by +take+, or because we are quitting.
      # Then it notices by itself that there is nobody left to ask it.
      def end_later(program)
        Thread.handle_interrupt(Object => :never) do
          Thread.handle_interrupt(Object => :immediate) { sleep REST_SECONDS }
          program = @turn.synchronize { @resting.equal?(program) ? take_resting : nil }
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
