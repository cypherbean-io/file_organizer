# frozen_string_literal: true

require "rbconfig"
require_relative "helper"

class TestTrashStandby < Minitest::Test
  include OrganizerTest

  Standby = FileOrganizer::Trash::Standby

  # One that is played by the test, since what matters is only who gets it.
  class Program
    attr_accessor :closed

    def initialize(stays)
      @stays = stays
    end

    def waiting?
      @stays && !closed
    end

    def close
      self.closed = true
    end
  end

  def setup
    super
    @made = []
  end

  def standby(stays: true)
    Standby.new { Program.new(stays).tap { |program| @made << program } }
  end

  def test_the_next_one_gets_the_same_program
    standby = standby()
    lent = Array.new(3) { standby.lend { |program| program } }

    assert_equal 1, lent.uniq.size
    refute lent.first.closed
  end

  def test_what_the_block_gives_and_raises_comes_through
    standby = standby()

    assert_equal 7, standby.lend { 7 }
    assert_raises(ArgumentError) { standby.lend { raise ArgumentError } }
    standby.lend { nil }
    assert_equal 1, @made.size
  end

  # As from several tabs.
  def test_whoever_comes_meanwhile_waits_for_their_turn
    standby = standby()
    at_once = most = 0
    Array.new(8) do
      Thread.new do
        5.times do
          standby.lend do
            most = [most, at_once += 1].max
            sleep 0.005
            at_once -= 1
          end
        end
      end
    end.each(&:join)

    assert_equal 1, most
    assert_equal 1, @made.size
  end

  def test_whoever_waits_for_their_turn_can_give_up
    standby = standby()
    lent = Queue.new
    back = Queue.new
    first = Thread.new { standby.lend { lent.push(1) && back.pop } }
    lent.pop
    second = Thread.new { FileOrganizer::Trash.undisturbed { standby.lend { flunk } } }
    sleep 0.2

    assert second.kill.join(2), "it goes on waiting"
    back.push(1)
    first.join
    assert_equal 7, standby.lend { 7 }
  end

  def test_the_turn_passes_on_from_whoever_is_stopped
    standby = standby()
    lent = Queue.new
    first = Thread.new { standby.lend { lent.push(1) && sleep } }
    lent.pop
    first.kill.join

    assert_equal 7, Thread.new { standby.lend { 7 } }.join(2)&.value
  end

  def test_one_that_is_not_waiting_is_not_kept
    standby = standby(stays: false)
    2.times { standby.lend { nil } }

    assert_equal 2, @made.size
  end

  def test_it_is_ended_after_a_while_without_a_question
    with_constant(Standby, :REST_SECONDS, 0.3) do
      standby = standby()
      3.times do
        standby.lend { sleep 0.2 }
        sleep 0.2
      end
      refute @made.first.closed, "it was needed again each time"
      sleep 0.5

      assert @made.first.closed
      standby.lend { nil }
      assert_equal 2, @made.size
    end
  end

  def test_it_is_not_ended_while_it_is_lent_out
    with_constant(Standby, :REST_SECONDS, 0.1) do
      standby = standby()
      standby.lend { nil }
      standby.lend do |program|
        sleep 0.4
        refute program.closed
      end
    end
  end

  def test_without_the_means_to_end_it_later_it_is_ended_at_once
    standby = standby()
    Thread.stub(:new, ->(*) { raise ThreadError, "can't create Thread" }) { standby.lend { nil } }

    assert @made.first.closed
    standby.lend { nil }
    assert_equal 2, @made.size
  end

  # In a process of its own, as this is about how that one ends.
  def test_it_does_not_keep_us_from_quitting
    code = <<~RUBY
      require #{File.expand_path('../lib/file_organizer', __dir__).dump}
      program = Struct.new(:waiting?).new(true)
      trash = FileOrganizer::Trash
      trash.undisturbed { trash::Standby.new { program }.lend { puts "lent" } }
    RUBY
    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)

    assert_equal "lent\n", IO.popen([RbConfig.ruby, "-e", code], &:read)
    assert_operator Process.clock_gettime(Process::CLOCK_MONOTONIC) - started, :<, 5
  end
end
