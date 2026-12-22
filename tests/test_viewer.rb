# frozen_string_literal: true

require_relative "helper"
require "minitest/mock"
require "rbconfig"

# Handing something to the system opener without waiting for it to close. The
# launchers here are real processes standing in for xdg-open and friends.
class TestViewerLaunch < Minitest::Test
  include OrganizerTest

  RUBY = RbConfig.ruby
  AMPLE = 30 # seconds: far longer than a launcher that exits by itself takes

  # Yields with a list that collects the pid of every process launched, and
  # ends those processes afterwards.
  def tracking_launches
    pids = []
    spawn = Process.method(:spawn)
    Process.stub(:spawn, ->(*command, **options) { spawn.call(*command, **options).tap { |pid| pids << pid } }) do
      yield pids
    end
  ensure
    pids.each do |pid|
      Process.kill(:KILL, pid)
    rescue Errno::ESRCH
      nil
    end
  end

  def test_a_launcher_that_stays_in_the_foreground_counts_as_opened
    tracking_launches do |pids|
      assert_equal true, Viewer.launch([RUBY, "-e", "sleep"], grace: 0)
      assert_equal 1, Process.kill(0, pids.first), "it is left running"
    end
  end

  # Ctrl-C in the terminal goes to a whole process group; it stops the GUI and
  # must not take the application showing the user's file with it.
  def test_a_launched_application_is_out_of_reach_of_the_terminals_ctrl_c
    tracking_launches do |pids|
      Viewer.launch([RUBY, "-e", "sleep"], grace: 0)
      refute_equal Process.getpgrp, Process.getpgid(pids.first)
    end
  end

  def test_a_launcher_that_finishes_reports_its_own_outcome
    assert_equal true, Viewer.launch([RUBY, "-e", "exit 0"], grace: AMPLE)
    assert_equal false, Viewer.launch([RUBY, "-e", "exit 3"], grace: AMPLE)
  end

  def test_a_missing_launcher_is_reported_rather_than_raised
    assert_equal false, Viewer.launch([path("no-such-opener")], grace: AMPLE)
  end

  # The path is one argument, whatever a shell would make of it.
  def test_the_path_reaches_the_launcher_untouched
    hostile = "a b; touch #{path("pwned")} $(id).txt"
    script = "File.binwrite(ARGV[0], ARGV[1])"

    assert Viewer.launch([RUBY, "-e", script, path("seen"), hostile], grace: AMPLE)
    assert_equal hostile, File.read(path("seen"))
    refute_path_exists path("pwned")
  end
end
