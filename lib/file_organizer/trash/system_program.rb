# frozen_string_literal: true

require "json"
require "open3"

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

      def initialize(*command)
        @command = command
        @ended = true
      end

      # False while the program may still be at work. However +ask+ was left —
      # by an error, an interrupt, or the end of its thread — the program was
      # stopped first; this says whether that is certain to have worked.
      def ended?
        @ended
      end

      # Returns the answer as a Hash.
      def ask(question, timeout: TIMEOUT_SECONDS)
        output, complaint = run(question, timeout).map { |text| text.force_encoding(Encoding::UTF_8).scrub("?") }
        answer = parse(output)
        return answer if answer

        reason = complaint.lines.map(&:strip).reject(&:empty?).first
        raise Failed, reason ? "the system answered: #{reason}" : "the system gave no answer"
      end

      private

      def parse(output)
        answer = JSON.parse(output)
        answer if answer.is_a?(Hash)
      rescue JSON::ParserError
        nil
      end

      # Returns what it wrote to its output and to its error output. The end of
      # our thread only cuts the conversation short, never the start or the
      # stop of the program.
      def run(question, timeout)
        Thread.handle_interrupt(Object => :never) do
          *streams, process = start
          Thread.handle_interrupt(Object => :immediate) { converse(*streams, process, question, timeout) }
        ensure
          @ended = stop(process) if process
          streams&.each(&:close)
        end
      end

      def start
        @ended = false
        Open3.popen3(*@command).each { |part| part.binmode if part.is_a?(IO) }
      rescue SystemCallError => e
        @ended = true # it never began
        raise unless e.is_a?(Errno::ENOENT) || e.is_a?(Errno::EACCES)

        program = @command.grep(String).first
        raise Unavailable, "#{File.basename(program)}, which is needed to reach it, cannot be started"
      end

      def converse(stdin, stdout, stderr, process, question, timeout)
        readers = [stdout, stderr].map { |stream| Thread.new { stream.read } }
        hand_over(stdin, question)
        unless process.join(timeout) && readers.all? { |reader| reader.join(LAST_WORDS_SECONDS) }
          raise Failed, "the system did not answer within #{timeout} seconds"
        end

        readers.map(&:value)
      ensure
        readers&.each { |reader| reader.kill.join }
      end

      def hand_over(stdin, question)
        stdin.write(question.b)
        stdin.close
      rescue Errno::EPIPE # it ended without reading: its answer says why
        nil
      end

      # Returns whether the program is certain to have ended. The thread that
      # waits for it cannot be relied on for that: when we are being stopped
      # ourselves, so is that thread.
      def stop(process)
        return true if !process.alive? && process.value

        kill(process.pid)
        deadline = now + LAST_WORDS_SECONDS
        until reaped?(process.pid)
          return false if now > deadline

          sleep 0.01
        end
        true
      end

      def kill(pid)
        Process.kill(:KILL, pid)
      rescue Errno::ESRCH, Errno::EPERM # it is ending, or cannot be stopped
        nil
      end

      def reaped?(pid)
        !Process.wait(pid, Process::WNOHANG).nil?
      rescue Errno::ECHILD
        true
      end

      def now
        Process.clock_gettime(Process::CLOCK_MONOTONIC)
      end
    end
  end
end
