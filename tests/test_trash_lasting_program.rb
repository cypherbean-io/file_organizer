# frozen_string_literal: true

require "rbconfig"
require_relative "helper"

class TestTrashLastingProgram < Minitest::Test
  include OrganizerTest

  LastingProgram = FileOrganizer::Trash::LastingProgram
  Failed = FileOrganizer::Trash::Failed

  # Answers every question until there are no more, with +code+ in between.
  def lasting(code = "")
    program("$stdout.sync = true\nwhile (line = $stdin.gets)\nnumber, text = JSON.parse(line).values_at('number', 'text')\n" \
            "#{code}\nputs JSON.generate(asked: text, by: Process.pid, number: number, more: true)\nend")
  end

  # Answers one question, and says so, before it goes on with +code+.
  def once(code)
    program("puts JSON.generate(by: Process.pid, number: JSON.parse($stdin.gets)['number'], more: true); $stdout.flush; #{code}")
  end

  def ask(program, text = "", **options)
    program.ask({ "text" => text }, **options)
  end

  def program(code)
    @program = LastingProgram.new(RbConfig.ruby, "-rjson", "-e", code)
  end

  def teardown
    @program&.close
    super
  end

  def gone?(pid)
    50.times do
      Process.kill(0, pid)
      sleep 0.1
    end
    false
  rescue Errno::ESRCH, Errno::EPERM, Errno::EINVAL
    true
  end

  def test_one_program_answers_several_questions
    asking = lasting
    answers = %w[one two ü].map { |question| ask(asking, question) }

    assert_equal(%w[one two ü], answers.map { |answer| answer["asked"] })
    assert_equal 1, answers.map { |answer| answer["by"] }.uniq.size
    assert_equal %w[asked by], answers.first.keys
  end

  def test_with_its_answer_it_is_done_and_waits_for_the_next_question
    asking = lasting
    refute asking.waiting?
    ask(asking)

    refute asking.at_work?
    assert asking.waiting?
  end

  def test_one_that_does_not_wait_for_more_is_started_anew
    brief = program("puts JSON.generate(asked: JSON.parse($stdin.gets)['text'], by: Process.pid)")
    first = ask(brief, "one")
    refute brief.at_work?
    refute brief.waiting?
    second = ask(brief, "two")

    assert_equal(%w[one two], [first, second].map { |answer| answer["asked"] })
    refute_equal first["by"], second["by"]
  end

  # By a Ctrl-C, say, which reaches every program in the window.
  def test_one_that_ended_while_it_was_waiting_is_started_anew
    asking = lasting
    before = ask(asking)["by"]
    Process.kill(:KILL, before)
    sleep 0.5

    refute asking.waiting?
    refute_equal before, ask(asking)["by"]
  end

  # What it says later must not be taken for the answer to another question.
  def test_one_that_does_not_answer_in_time_is_stopped
    asking = lasting("sleep 30 if text == 'slow'")
    before = ask(asking, "quick")["by"]
    error = assert_raises(Failed) { ask(asking, "slow", timeout: 0.5) }

    assert_includes error.message, "within 0.5 seconds"
    refute asking.at_work?
    answer = ask(asking, "again")
    assert_equal "again", answer["asked"]
    refute_equal before, answer["by"]
  end

  def test_one_that_is_interrupted_is_stopped
    asking = lasting("if text == 'slow' then sleep 1; File.write(#{path('done').dump}, '') end")
    ask(asking, "quick")
    waiting = Thread.new { ask(asking, "slow") }
    waiting.report_on_exception = false
    sleep 0.3
    assert asking.at_work?
    waiting.kill.join

    refute asking.at_work?
    refute asking.waiting?
    sleep 1
    refute_path_exists path("done")
  end

  def test_a_senseless_answer_is_a_failure_and_ends_it
    ["puts 'hello'", "puts '[1]'", "exit", "abort 'not allowed'"].each do |code|
      asking = program("$stdout.sync = true; $stdin.gets; #{code}; sleep 30")
      error = assert_raises(Failed, code) { ask(asking) }

      assert_includes error.message, code.include?("abort") ? "not allowed" : "no answer"
      refute asking.at_work?
      refute asking.waiting?
    end
  end

  # Something it says once too often is about the question before.
  def test_an_answer_only_counts_for_its_own_question
    asking = lasting("puts JSON.generate(asked: 'stray', number: number, more: true) if text == 'one'")
    assert_equal "stray", ask(asking, "one")["asked"]
    sleep 0.2
    error = assert_raises(Failed) { ask(asking, "two") }

    assert_includes error.message, "no answer"
    refute asking.waiting?
    assert_equal "three", ask(asking, "three")["asked"]
  end

  # Without a number it is its last word, whatever it is about.
  def test_an_answer_without_a_number_only_counts_once_it_has_ended
    asking = program("puts JSON.generate(ok: true); $stdout.flush; sleep 30")

    assert_equal({ "ok" => true }, ask(asking))
    refute asking.at_work?
    refute asking.waiting?
  end

  def test_one_that_said_its_last_word_and_cannot_be_stopped_may_be_at_work
    asking = program("puts JSON.generate(ok: true); $stdout.flush; sleep 30")
    with_constant(FileOrganizer::Trash::SystemProgram, :LAST_WORDS_SECONDS, 0.2) do
      Process.stub(:kill, ->(*) { raise Errno::EPERM }) { assert_equal({ "ok" => true }, ask(asking)) }
    end

    assert asking.at_work?
    refute asking.waiting?
  ensure
    asking.close
  end

  def test_one_that_does_not_read_its_question_is_heard_all_the_same
    assert_equal({ "ok" => true }, ask(program("puts JSON.generate(ok: true)"), "x" * (1 << 20)))
  end

  def test_much_that_it_complains_about_does_not_hold_it_up
    asking = lasting("warn 'x' * 200_000")

    2.times { assert_equal "", ask(asking, "", timeout: 10)["asked"] }
  end

  def test_a_program_that_is_not_there_means_there_is_no_way_to_the_trash
    missing = LastingProgram.new(path("missing"))

    2.times { assert_raises(FileOrganizer::Trash::Unavailable) { ask(missing) } }
    refute missing.at_work?
  end

  def test_closing_it_lets_it_end_by_itself
    asking = once("$stdin.read; File.write(#{path('bye').dump}, '')")
    ended = ask(asking)["by"]
    asking.close

    assert_path_exists path("bye")
    assert gone?(ended)
    asking.close
  end

  def test_one_that_does_not_want_to_end_is_made_to
    asking = once("sleep 30")
    ended = ask(asking)["by"]
    with_constant(FileOrganizer::Trash::SystemProgram, :LAST_WORDS_SECONDS, 0.3) { asking.close }

    assert gone?(ended)
  end

  # In a process of its own, as this is about how that one ends.
  def test_it_neither_keeps_us_from_quitting_nor_stays_behind
    code = <<~RUBY
      require #{File.expand_path('../lib/file_organizer', __dir__).dump}
      answers = "$stdin.each_line { |line| puts JSON.generate(by: Process.pid, number: JSON.parse(line)['number'], more: true); $stdout.flush }"
      asking = FileOrganizer::Trash::LastingProgram.new(#{RbConfig.ruby.dump}, "-rjson", "-e", answers)
      Thread.new { FileOrganizer::Trash.undisturbed { puts asking.ask({})["by"] } }.join
    RUBY
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    pid = IO.popen([RbConfig.ruby, "-e", code], &:read).to_i

    assert_operator pid, :>, 0
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 5
    assert gone?(pid)
  end
end
