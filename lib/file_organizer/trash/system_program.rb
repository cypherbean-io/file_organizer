# frozen_string_literal: true

require "json"

module FileOrganizer
  module Trash
    # Asks a program that comes with the system, where the Trash can only be
    # reached through one. The program is named by its full path, so that
    # nothing lying in some folder is started in its place. It is handed its
    # question on its standard input — as data, never as part of a command —
    # and answers with one line of JSON.
    class SystemProgram
      # Moving to the Trash is a rename and takes no time, but starting the
      # program can, and macOS may first ask for access to a folder.
      TIMEOUT_SECONDS = 60

      # For what it wrote to arrive once it has ended, and for it to end once
      # it has been stopped.
      LAST_WORDS_SECONDS = 5

      # Between two looks at whether it has ended.
      PAUSE_SECONDS = 0.02

      def initialize(*command)
        @command = command
        @ended = true
      end

      # Whether the program may still be at work. However +ask+ was left — by an
      # error, an interrupt, or the end of its thread — the program was stopped
      # first; this is only false if that is certain to have worked.
      #
      # This is about the program itself. If it left the work to another one,
      # that would go on, so none of the programs asked may do that.
      def at_work?
        !@ended
      end

      # Returns the answer as a Hash.
      def ask(question, timeout: TIMEOUT_SECONDS)
        output, complaint = run(question, timeout).map { |bytes| text(bytes) }
        parse(output) || raise(Failed, no_answer(complaint))
      end

      private

      def text(bytes)
        bytes.dup.force_encoding(Encoding::UTF_8).scrub("?")
      end

      def no_answer(complaint)
        reason = complaint.lines.map(&:strip).reject(&:empty?).first
        reason ? "the system answered: #{reason}" : "the system gave no answer"
      end

      def no_time(timeout)
        "the system did not answer within #{timeout} seconds"
      end

      def parse(output)
        answer = JSON.parse(output)
        answer if answer.is_a?(Hash)
      rescue JSON::ParserError
        nil
      end

      # Returns what it wrote to its output and to its error output. The end of
      # our thread only cuts the wait short, never the start or the stop of the
      # program.
      def run(question, timeout)
        helpers = []
        Thread.handle_interrupt(Object => :never) do
          input, *answers = start
          Thread.handle_interrupt(Object => :immediate) do
            helpers << helper { hand_over(input, question) }
            answers.each { |answer| helpers << helper { answer.read } }
            wait(helpers, timeout)
          end
          helpers.drop(1).map(&:value)
        ensure
          stop
          helpers.each(&:kill)
          # Closing a stream that is still being read could take forever.
          [input, *answers].compact.each(&:close) if helpers.all? { |helper| helper.join(LAST_WORDS_SECONDS) }
        end
      end

      # Returns our ends of its input, its output and its error output.
      # Nothing waits for it in the background, as Open3 would have it: Ruby
      # does not quit before that has ended.
      def start
        @ended = false
        pipes = Array.new(3) { IO.pipe(binmode: true) }
        theirs = [pipes[0].first, pipes[1].last, pipes[2].last]
        @pid = Process.spawn(*@command, in: theirs[0], out: theirs[1], err: theirs[2])
        theirs.each(&:close)
        [pipes[0].last, pipes[1].first, pipes[2].first]
      rescue SystemCallError => e
        @ended = true # it never began
        pipes&.flatten&.each(&:close)
        raise unless e.is_a?(Errno::ENOENT) || e.is_a?(Errno::EACCES)

        program = @command.grep(String).first
        raise Unavailable, "#{File.basename(program)}, which is needed to reach it, cannot be started"
      end

      def helper
        Thread.new do
          Thread.current.report_on_exception = false
          yield
        end
      end

      def hand_over(input, question)
        input.write(question.b)
        input.close
      rescue Errno::EPIPE, Errno::EINVAL # it ended without reading: its answer says why
        nil
      end

      def wait(helpers, timeout)
        return if ended_within?(timeout) && helpers.all? { |helper| helper.join(LAST_WORDS_SECONDS) }

        raise Failed, no_time(timeout)
      end

      def stop
        return if @ended || @pid.nil?

        begin
          Process.kill(:KILL, @pid)
        rescue SystemCallError # it is ending, or cannot be stopped
          nil
        end
        ended_within?(LAST_WORDS_SECONDS)
      end

      def ended_within?(seconds)
        deadline = now + seconds
        until look_whether_it_ended
          return false if now > deadline

          sleep PAUSE_SECONDS
        end
        true
      end

      # Its number can belong to another program once this has seen it end, so
      # that is not to be missed.
      def look_whether_it_ended
        Thread.handle_interrupt(Object => :never) do
          @ended ||= !Process.wait(@pid, Process::WNOHANG).nil?
        rescue Errno::ECHILD
          @ended = true
        end
      end

      def now
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end
    end
  end
end
