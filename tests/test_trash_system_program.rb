# frozen_string_literal: true

require "rbconfig"
require_relative "helper"

class TestTrashSystemProgram < Minitest::Test
  include OrganizerTest

  SystemProgram = FileOrganizer::Trash::SystemProgram

  # Asks a program that is this piece of Ruby.
  def ask(code, input = "", **options)
    SystemProgram.ask([RbConfig.ruby, "-rjson", "-e", code], input, **options)
  end

  def failure(code, **options)
    assert_raises(FileOrganizer::Trash::Failed) { ask(code, **options) }.message
  end

  def test_the_input_arrives_as_it_is
    input = "it's $(x) \"ü\"\n%PATH%"

    assert_equal input, ask("puts JSON.generate(input: $stdin.read.force_encoding('UTF-8'))", input)["input"]
  end

  def test_a_program_that_is_not_there_means_there_is_no_way_to_the_trash
    assert_raises(FileOrganizer::Trash::Unavailable) { SystemProgram.ask([path("missing")], "") }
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
end
