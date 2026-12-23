# frozen_string_literal: true

require "json"
require "open3"

module FileOrganizer
  module Trash
    # Asks a program that comes with the system, where the Trash can only be
    # reached through one. The program is named by its full path, so that
    # nothing lying in some folder is started in its place. It is handed the
    # file's path on its standard input — as data, never as part of a command
    # — and answers with one line of JSON.
    module SystemProgram
      # Moving to the Trash is a rename and takes no time, but starting the
      # program can, and macOS may first ask for access to a folder.
      TIMEOUT_SECONDS = 60

      # For what it wrote to arrive once it has ended.
      LAST_WORDS_SECONDS = 5

      module_function

      # Returns the answer as a Hash.
      def ask(command, input, timeout: TIMEOUT_SECONDS)
        output, complaint = run(command, input, timeout).map { |text| text.force_encoding(Encoding::UTF_8).scrub("?") }
        answer = parse(output)
        return answer if answer

        reason = complaint.lines.map(&:strip).reject(&:empty?).first
        raise Failed, reason ? "the system answered: #{reason}" : "the system gave no answer"
      rescue Errno::ENOENT, Errno::EACCES
        raise Unavailable, "#{File.basename(command.grep(String).first)}, which is needed to reach it, cannot be started"
      end

      def parse(output)
        answer = JSON.parse(output)
        answer if answer.is_a?(Hash)
      rescue JSON::ParserError
        nil
      end

      # Returns what it wrote to its output and to its error output.
      def run(command, input, timeout)
        Open3.popen3(*command) do |stdin, stdout, stderr, process|
          [stdin, stdout, stderr].each(&:binmode)
          readers = [stdout, stderr].map { |stream| Thread.new { stream.read } }
          hand_over(stdin, input)
          next readers.map(&:value) if process.join(timeout) && readers.all? { |reader| reader.join(LAST_WORDS_SECONDS) }

          readers.each(&:kill)
          stop(process)
          raise Failed, "the system did not answer within #{timeout} seconds"
        end
      end

      def stop(process)
        Process.kill(:KILL, process.pid)
      rescue Errno::ESRCH # it has ended just now
        nil
      end

      def hand_over(stdin, input)
        stdin.write(input.b)
        stdin.close
      rescue Errno::EPIPE # it ended without reading: its answer says why
        nil
      end
    end
  end
end
