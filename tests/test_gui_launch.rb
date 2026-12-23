# frozen_string_literal: true

require_relative "helper"
require_relative "../lib/file_organizer/gui"
require "minitest/mock"
require "socket"

# Pointing the browser at the GUI must not put the session key where other
# users can read it.
class TestGuiLaunch < Minitest::Test
  include OrganizerTest

  URL = "http://127.0.0.1:4321/?t=secret-key_123"

  def test_the_browser_is_handed_a_private_page_not_the_address
    launch_dir, handed = announced

    refute_includes handed, "secret-key", "a command line is readable by every user"
    assert_equal ".html", File.extname(handed)
    assert_includes File.read(handed), URL
    assert_equal launch_dir, File.dirname(handed)
    assert_includes output, "Opening your browser"
  ensure
    FileUtils.remove_entry(launch_dir) if launch_dir && File.directory?(launch_dir)
  end

  def test_the_page_with_the_address_is_for_the_user_alone
    not_on :windows, because: "Windows has no permission bits"
    launch_dir, handed = announced

    assert_equal 0o600, File.stat(handed).mode & 0o777
    assert_equal 0o700, File.stat(launch_dir).mode & 0o777
  ensure
    FileUtils.remove_entry(launch_dir) if launch_dir && File.directory?(launch_dir)
  end

  # Returns the folder of the page that the browser is given, and the page.
  def announced
    handed = nil
    session = Gui::Session.new(@dir)
    launch_dir = Viewer.stub(:open_in_browser, ->(page) { handed = page; true }) do
      answering { Gui.announce(session, URL, true) }
    end
    [launch_dir, handed]
  end

  # Regression: the server only started answering once the launcher returned,
  # which on some desktops is when the browser is closed again.
  def test_the_page_is_served_while_the_browser_is_still_being_launched
    launching = Queue.new
    launched = Queue.new
    gui = nil
    Viewer.stub(:open_in_browser, ->(page) { launching << page; launched.pop; true }) do
      gui = Thread.new do
        answering { Gui.start(directory: @dir) }
      rescue Interrupt # what Ctrl-C raises in the thread running the server
        :interrupted
      end
      page = launching.pop(timeout: 10)
      host, target = File.read(page).match(%r{url=http://([^/]+)(/[^"]*)}).captures

      assert_match(%r{\AHTTP/1\.1 200 }, first_line_from(host, target))
      launched << true
      gui.raise(Interrupt)
      assert gui.join(10), "the GUI did not stop"
      refute_path_exists File.dirname(page), "the page with the key is removed on exit"
    end
  ensure
    launched << true
    gui&.kill
  end

  def first_line_from(host, target)
    socket = TCPSocket.new(*host.split(":"))
    socket.write("GET #{target} HTTP/1.1\r\nHost: #{host}\r\nConnection: close\r\n\r\n")
    socket.wait_readable(5) ? socket.gets : "no answer"
  ensure
    socket&.close
  end

  def test_a_launch_page_that_cannot_be_written_leaves_the_address_to_the_user
    session = Gui::Session.new(@dir)
    launch_dir = Dir.stub(:mktmpdir, ->(*) { raise Errno::ENOSPC }) do
      answering { Gui.announce(session, URL, true) }
    end

    assert_nil launch_dir
    assert_includes output, URL
    assert_includes output, "No browser could be launched"
  end

  def test_no_page_is_written_when_no_browser_is_wanted
    session = Gui::Session.new(@dir)
    assert_nil answering { Gui.announce(session, URL, false) }
    assert_includes output, URL
  end

  def test_the_page_escapes_what_it_embeds
    dir, page = Gui.write_launch_page(%(http://127.0.0.1:1/?t=a"&<b>))
    html = File.read(page)

    refute_includes html, %(a"&<b>)
    assert_includes html, "a&quot;&amp;&lt;b&gt;"
  ensure
    FileUtils.remove_entry(dir) if dir
  end

  def test_only_html_pages_are_handed_to_the_browser
    refute Viewer.open_in_browser(URL)
  end
end
