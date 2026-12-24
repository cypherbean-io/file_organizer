# frozen_string_literal: true

require "rbconfig"
require_relative "helper"

class TestTrashSystemProgram < Minitest::Test
  include OrganizerTest

  SystemProgram = FileOrganizer::Trash::SystemProgram

  # Asks a program that is this piece of Ruby.
  def ask(code, input = "", **options)
    program(code).ask(input, **options)
  end

  def program(code)
    SystemProgram.new(RbConfig.ruby, "-rjson", "-e", code)
  end

  def failure(code, **options)
    assert_raises(FileOrganizer::Trash::Failed) { ask(code, **options) }.message
  end

  def test_the_input_arrives_as_it_is
    input = "it's $(x) \"ü\"\n%PATH%"

    assert_equal input, ask("puts JSON.generate(input: $stdin.read.force_encoding('UTF-8'))", input)["input"]
  end

  def test_a_program_that_is_not_there_means_there_is_no_way_to_the_trash
    assert_raises(FileOrganizer::Trash::Unavailable) { SystemProgram.new(path("missing")).ask("") }
  end

  def test_what_the_program_complains_about_is_passed_on
    assert_includes failure("abort 'not allowed'"), "not allowed"
  end

  def test_no_answer_and_a_senseless_one_are_failures
    ["", "puts 'done'", "puts '[1]'", "puts '1'"].each { |code| assert_includes failure(code), "no answer" }
  end

  def test_a_program_that_does_not_read_its_input_is_heard_all_the_same
    assert_equal({ "ok" => true }, ask("puts JSON.generate(ok: true)", "x" * (1 << 20)))
  end

  def test_a_program_that_hangs_is_stopped
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    _, complaints = capture_io { assert_includes failure("sleep 30", timeout: 1), "within 1 second" }
    assert_empty complaints
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 10
  end

  # Whoever quits must not leave it at work on the file.
  def test_an_interrupted_program_is_stopped
    [:kill, ->(thread) { thread.raise(Interrupt) }].each do |interrupt|
      slow = program("sleep 1; File.write(#{path('done').dump}, '')")
      asking = Thread.new { slow.ask("") }
      asking.report_on_exception = false
      sleep 0.3
      assert slow.at_work?
      _, complaints = capture_io do
        interrupt.to_proc.call(asking)
        begin
          asking.join
        rescue Interrupt
          nil
        end
      end

      refute slow.at_work?
      assert_empty complaints
      sleep 1
      refute_path_exists path("done")
    end
  end

  # Stuck on a network drive, say. In a process of its own, as this is about
  # how that one ends.
  def test_a_program_that_cannot_be_stopped_does_not_keep_us_from_quitting
    code = <<~RUBY
      require #{File.expand_path('../lib/file_organizer', __dir__).dump}
      program = FileOrganizer::Trash::SystemProgram
      program.send(:remove_const, :LAST_WORDS_SECONDS)
      program::LAST_WORDS_SECONDS = 0.3
      Process.define_singleton_method(:kill) { |*| 1 }
      asked = program.new(#{RbConfig.ruby.dump}, "-e", "sleep 6")
      Thread.new { asked.ask("") }
      sleep 0.5
      at_exit { puts asked.at_work? }
    RUBY
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    answer = IO.popen([RbConfig.ruby, "-e", code], &:read)

    assert_equal "true\n", answer
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 5
  end

  def test_a_program_is_not_at_work_once_it_has_answered_or_could_not_be_started
    done = program("puts JSON.generate(ok: true)")
    done.ask("")
    missing = SystemProgram.new(path("missing"))
    assert_raises(FileOrganizer::Trash::Unavailable) { missing.ask("") }

    refute done.at_work?
    refute missing.at_work?
  end
end
