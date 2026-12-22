# frozen_string_literal: true

require "rbconfig"

module FileOrganizer
  # Opens files with the OS default application, or previews text files
  # directly in the terminal.
  module Viewer
    PREVIEW_BYTES = 8192
    PREVIEW_LINES = 40

    # How long to wait for a launcher's verdict before taking it to have
    # worked (see +launch+).
    LAUNCH_GRACE_SECONDS = 2

    # cmd.exe re-parses the command line it is handed, so a path containing
    # any of these cannot be passed through "start" safely at all. Such a
    # path is refused rather than quoted and hoped for.
    WINDOWS_UNSAFE = /["%&<>^|]/.freeze

    module_function

    # Launches the platform opener with an argument vector — the path is
    # never interpolated into a shell command, so file names containing
    # shell metacharacters cannot inject commands. Returns true on success,
    # false if no opener exists or it failed.
    #
    # The terminal interface waits: the opener may run a viewer in that very
    # terminal, which must not share it with our prompt. The GUI does not.
    def open_with_default_app(path, wait: true)
      command = opener_command(File.expand_path(path))
      return false if command.nil?

      wait ? !!system(*command) : launch(command)
    end

    # Hands the GUI's launch page (see Gui.write_launch_page) to the system
    # browser, again as an argument vector, and quietly: the browser's own
    # chatter does not belong in the terminal.
    def open_in_browser(page)
      return false unless File.extname(page) == ".html"

      command = opener_command(File.expand_path(page))
      return false if command.nil?

      launch(command)
    end

    # Starts a launcher without being held up by it. Most hand over and exit at
    # once, and then their exit status is the answer; but some (xdg-open on a
    # desktop it does not recognize) stay for as long as the application runs,
    # so one still running after +grace+ seconds is taken to have worked.
    #
    # It gets a process group of its own, where there is such a thing: Ctrl-C in
    # the terminal reaches our whole group, and stopping the GUI must not take
    # the user's browser or an open document with it.
    def launch(command, grace: LAUNCH_GRACE_SECONDS)
      group = Process.respond_to?(:setpgid) ? { pgroup: true } : {}
      pid = Process.spawn(*command, in: File::NULL, out: File::NULL, err: File::NULL, **group)
      launcher = Process.detach(pid)
      launcher.join(grace).nil? || !!launcher.value.success?
    rescue SystemCallError # no such launcher
      false
    end

    def opener_command(absolute_path)
      case RbConfig::CONFIG["host_os"]
      when /darwin/i then ["open", absolute_path]
      when /linux|bsd|solaris/i then ["xdg-open", absolute_path]
      when /mswin|mingw|cygwin/i then windows_command(absolute_path)
      end
    end

    def windows_command(absolute_path)
      return nil if absolute_path.match?(WINDOWS_UNSAFE)

      ["cmd", "/c", "start", "", absolute_path]
    end

    # Returns [lines, truncated?]. Lines are already sanitized for display.
    def text_preview(path)
      size = File.size(path)
      data = SafeFile.read(path, PREVIEW_BYTES).to_s
      text = TypeDetector.utf16_text(data) || data.force_encoding(Encoding::UTF_8).scrub("?")
      all_lines = text.gsub("\t", "    ").lines
      lines = all_lines.first(PREVIEW_LINES).map { |line| Console.safe(line.chomp) }
      truncated = size > data.bytesize || all_lines.size > PREVIEW_LINES
      [lines, truncated]
    rescue SystemCallError, IOError => e
      [["(could not read file: #{Console.safe(e.message)})"], false]
    end
  end
end
