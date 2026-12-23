# frozen_string_literal: true

module FileOrganizer
  module Trash
    # A SystemProgram that can be asked again and again, for one that takes far
    # longer to start than to do what it is asked. Each question is one line,
    # and so is each answer, which is only given once the work is done. An
    # answer that says +more+ means that it waits for the next question;
    # otherwise it ends, and is started anew if there is one.
    class LastingProgram < SystemProgram
      def initialize(*command)
        super
        @streams = []
        @helpers = []
      end

      # Only while there is a question it has not answered. Whatever kept us
      # from hearing the answer, it was stopped, as with any SystemProgram.
      def at_work?
        @asked && !@ended
      end

      # Whether it has answered and is there for the next question.
      def waiting?
        !@asked && !look_whether_it_ended
      end

      # Returns the answer as a Hash.
      def ask(question, timeout: TIMEOUT_SECONDS)
        answer = nil
        Thread.handle_interrupt(Object => :never) do
          waits = waiting?
          @asked = true
          start_anew unless waits
          answer = Thread.handle_interrupt(Object => :immediate) { parse(text(exchange(question, timeout))) }
          @asked = answer.nil?
        ensure
          close unless answer&.delete("more")
        end
        answer || raise(Failed, no_answer(@complaint))
      end

      # Ends it, which it does by itself once there are no more questions —
      # unless it is still at work. Then it is not to go on.
      def close
        unless @asked
          @streams.first&.close
          ended_within?(LAST_WORDS_SECONDS)
        end
        stop
        clean_up
      end

      private

      def start_anew
        clean_up # one that ended while it was waiting has left something
        @streams = start
        # What nobody reads would hold it up once there is too much of it.
        Thread.handle_interrupt(Object => :immediate) { @helpers << helper { @streams.last.read } }
      end

      # Returns what it wrote, which is nothing if it ended instead.
      def exchange(question, timeout)
        input, output, = @streams
        answer = helper do
          hand_over(input, question)
          output.gets
        end
        @helpers << answer
        raise Failed, no_time(timeout) unless answer.join(timeout)

        @helpers.delete(answer).value.to_s
      end

      def hand_over(input, question)
        input.write("#{question.b}\n")
      rescue Errno::EPIPE, Errno::EINVAL # it ended without reading: its answer says why
        nil
      end

      # See SystemProgram#run about streams that are still being read.
      def clean_up
        reader = @helpers.first
        @complaint = @ended && reader&.join(LAST_WORDS_SECONDS) ? text(reader.value) : ""
        @helpers.each(&:kill)
        @streams.each(&:close) if @helpers.all? { |helper| helper.join(LAST_WORDS_SECONDS) }
        @streams = []
        @helpers = []
      end
    end
  end
end
