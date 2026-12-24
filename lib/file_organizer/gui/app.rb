# frozen_string_literal: true

require "digest"

module FileOrganizer
  module Gui
    # Routing and request handling for the GUI.
    #
    # Three rules guard every request before it can touch a file:
    #
    # * the Host header must name our own loopback address, so a hostile page
    #   cannot reach the server by resolving a name to 127.0.0.1;
    # * every page and API request must carry the one-time session key, which
    #   only the terminal that launched the program has printed;
    # * files are addressed by opaque ids that decode to a single path
    #   component inside the directory being reviewed — never by path.
    class App
      WEB_ROOT = File.join(__dir__, "web")

      # The interface's own files. They hold no information about the user's
      # files, so they are the only thing served without the session key —
      # the browser asks for them before any script of ours can run.
      ASSETS = {
        "/" => ["index.html", "text/html; charset=utf-8"],
        "/assets/app.css" => ["app.css", "text/css; charset=utf-8"],
        "/assets/app.js" => ["app.js", "text/javascript; charset=utf-8"],
        "/assets/favicon.svg" => ["favicon.svg", "image/svg+xml"]
      }.freeze

      # The page loads no code, styles, fonts or images from anywhere but this
      # server, and cannot be framed or submit a form anywhere.
      CSP = "default-src 'none'; script-src 'self'; style-src 'self'; " \
            "img-src 'self' data:; media-src 'self'; connect-src 'self'; " \
            "form-action 'none'; base-uri 'none'; frame-ancestors 'none'"

      MAX_RANGE_BYTES = 16 * 1024 * 1024

      # Routes that change a file or hand it to another program. Read-only mode
      # refuses every one of them on the server, whatever the page shows.
      MUTATING_ROUTES = %w[/api/rename /api/copy /api/move /api/trash /api/delete /api/open].freeze

      # What a read may be labelled: from our page, or "none", which is the
      # person's own doing — a picture opened in a tab of its own, say.
      READING_SITES = %w[same-origin none].freeze

      UNAUTHORIZED = "Not authorized. Open the address that file_organizer printed in your terminal " \
                     "— it carries the one-time key for this session."

      # An extra copy was to go, but none is known to stay.
      class NoCopyStays < Error; end

      def initialize(session:, token:, hosts:, origin:, on_quit: nil)
        @session = session
        @token = token
        @hosts = hosts
        @origin = origin
        @on_quit = on_quit
      end

      def call(request)
        return Response.text("Unexpected Host header.", status: 403) unless allowed_host?(request)

        request.get? ? handle_get(request) : handle_post(request)
      rescue StandardError => e
        warn("file_organizer: GUI error: #{e.class}: #{Console.safe(e.message)}")
        Response.json({ "status" => "error", "message" => "The program hit an internal error." }, status: 500)
      end

      private

      # --- routing ------------------------------------------------------------

      def handle_get(request)
        path = request.path
        return asset(path) if ASSETS.key?(path) && path != "/"
        return Response.text(UNAUTHORIZED, status: 403) unless authorized?(request)
        # The page is exempt: the browser comes to it from the launch page, a
        # local file, and so labels that one request cross-site.
        return asset("/") if path == "/"
        return cross_origin_refusal unless same_origin?(request, sites: READING_SITES)

        case path
        when "/api/session" then session_payload
        when "/api/files" then files_payload
        when "/api/file" then file_payload(request)
        when "/api/text" then text_payload(request)
        when "/api/raw" then raw_payload(request)
        when "/api/hash" then hash_payload(request)
        when "/api/duplicates" then duplicates_payload(request)
        else Response.text("Not found.", status: 404)
        end
      end

      def handle_post(request)
        return Response.text(UNAUTHORIZED, status: 403) unless authorized?(request)
        return cross_origin_refusal unless same_origin?(request)
        return read_only_refusal if @session.read_only? && MUTATING_ROUTES.include?(request.path)

        case request.path
        when "/api/rename" then rename(request)
        when "/api/copy" then transfer(request, :copy)
        when "/api/move" then transfer(request, :move)
        when "/api/trash" then trash(request)
        when "/api/delete" then delete(request)
        when "/api/open" then open_file(request)
        when "/api/folder" then change_folder(request)
        when "/api/quit" then quit
        else Response.text("Not found.", status: 404)
        end
      end

      # --- guards -------------------------------------------------------------

      def allowed_host?(request)
        host = request.header("host")
        host.nil? || @hosts.include?(host.downcase)
      end

      def authorized?(request)
        provided = request.header("x-session-token") || request.param("t")
        provided.is_a?(String) && secure_equal?(provided, @token)
      end

      # Compares digests so the check does not leak the key's prefix through
      # its own running time.
      def secure_equal?(given, expected)
        Digest::SHA256.digest(given) == Digest::SHA256.digest(expected) &&
          given.bytesize == expected.bytesize
      end

      # Browsers label where a request comes from; one labelled as coming from
      # anywhere but our page is refused even if it somehow has the key.
      def same_origin?(request, sites: ["same-origin"])
        origin = request.header("origin")
        site = request.header("sec-fetch-site")
        (origin.nil? || origin == @origin) && (site.nil? || sites.include?(site))
      end

      def cross_origin_refusal
        Response.text("Cross-origin request refused.", status: 403)
      end

      # --- reads --------------------------------------------------------------

      def asset(path)
        name, content_type = ASSETS.fetch(path)
        body = File.binread(File.join(WEB_ROOT, name))
        extra = path == "/" ? { "Content-Security-Policy" => CSP } : {}
        Response.asset(body, content_type: content_type, extra_headers: extra)
      rescue SystemCallError
        Response.text("Missing interface file: #{name}", status: 500)
      end

      def session_payload
        directory = @session.directory
        parent = @session.parent
        subdirectories, more = @session.subdirectories
        Response.json({
                        "directory" => Console.safe(directory),
                        "exactPath" => shown_exactly?(directory),
                        "parent" => (Console.safe(parent) if parent && shown_exactly?(parent)),
                        "subdirectories" => subdirectories.filter_map { |name| directory_entry(directory, name) },
                        "moreSubdirectories" => more,
                        "recentFolders" => recent_folders,
                        "mode" => @session.mode.to_s,
                        "readOnly" => @session.read_only?,
                        "dryRun" => @session.dry_run?,
                        "trashName" => Trash.name,
                        "version" => VERSION,
                        "separator" => File::SEPARATOR
                      })
      end

      def directory_entry(directory, name)
        path = File.join(directory, name)
        { "name" => Console.safe(name), "path" => Console.safe(path) } if shown_exactly?(path)
      end

      def recent_folders
        folders = @session.recent_folders.select { |folder| shown_exactly?(folder) }
        folders.map { |folder| Console.safe(folder) }
      end

      # Whether the page can be given +path+ to pick from. It sends a pick back
      # as it was shown, so a path that has to be altered to be shown is left
      # out: it would come back as that of another folder, which may well
      # exist, or which the program would offer to create.
      def shown_exactly?(path)
        Console.safe(path).b == path.b
      end

      def files_payload
        listing = @session.listing
        generation = listing[:generation]
        Response.json({
                        "directory" => Console.safe(listing[:directory]),
                        "generation" => generation,
                        "truncated" => listing[:truncated],
                        "limit" => Session::MAX_ENTRIES,
                        "files" => listing[:entries].map do |info|
                          Presenter.summary(info, id: @session.id_for(info.name, generation))
                        end
                      })
      end

      def file_payload(request)
        with_file(request) do |info, generation|
          Response.json(Presenter.detail(info, id: @session.id_for(info.name, generation)))
        end
      end

      def text_payload(request)
        with_file(request) do |info|
          next failure("A preview in the page is only available for text-based files.") unless info.textual?

          lines, truncated = Viewer.text_preview(info.path)
          Response.json({ "status" => "ok", "lines" => lines, "truncated" => truncated })
        end
      end

      def raw_payload(request)
        with_file(request) do |info|
          type = info.regular? ? Presenter.content_type(info.content_format) : nil
          next Response.text("This file is not served to the page.", status: 415) if type.nil?

          total = info.size
          offset, length, satisfiable = byte_range(request.header("range"), total)
          next unsatisfiable_range(total) unless satisfiable

          Response.file(info.path, content_type: type, offset: offset, length: length, total: total)
        end
      end

      def hash_payload(request)
        with_file(request) do |info|
          next failure("Checksums are only available for regular files.") unless info.regular?

          status, digest = @session.checksum(info)
          case status
          when :ok then Response.json({ "status" => "ok", "sha256" => digest })
          when :busy
            failure("The checksum of this file is already being computed — it will appear when ready.", "busy" => true)
          else failure("Stopped before the checksum was finished.")
          end
        rescue SystemCallError, IOError => e
          failure("Could not compute checksum: #{e.message}")
        end
      end

      # The page says which folder it is showing, as every id does for it
      # elsewhere: these are the ids of whatever folder is open now. That is
      # looked at before anything is forgotten, and again afterwards.
      def duplicates_payload(request)
        shown = request.param("generation")
        return stale_file unless shown == @session.generation.to_s

        found = @session.duplicates(fresh: request.param("fresh") == "1")
        generation = found[:generation]
        return stale_file unless shown == generation.to_s

        Response.json({
                        "status" => "ok",
                        "truncated" => found[:truncated],
                        "pending" => found[:pending].map do |info|
                          { "id" => @session.id_for(info.name, generation),
                            "name" => Console.safe(info.name), "size" => info.size }
                        end,
                        "groups" => found[:groups].map do |group|
                          group.map { |info| @session.id_for(info.name, generation) }
                        end
                      })
      end

      # --- writes -------------------------------------------------------------

      def rename(request)
        with_file(request) do |info, generation|
          new_name = request.string("name").to_s
          next failure("A new name is required.") if new_name.empty?

          result = Operations.rename(info.path, new_name, dry_run: @session.dry_run?)
          @session.renamed(info, result.path) if result.ok? && result.path
          report(result, generation)
        end
      end

      # Replacing a file that is already there cannot be undone, so — as in
      # the terminal — it takes the word "yes", checked here and not only in
      # the page. Folders that are not there are only created for a request
      # that names them; until then the answer says which they are.
      #
      def transfer(request, operation)
        with_file(request) do |info, generation|
          next transfer_file(request, operation, info, generation) if operation == :copy

          @session.taking_away(info) { transfer_file(request, operation, info, generation) }
        end
      end

      def transfer_file(request, operation, info, generation)
        copy_that_stays(request, info)
        destination = request.string("destination").to_s
        return failure("A destination folder is required.") if destination.empty?

        overwrite = request.json["overwrite"] == true
        if overwrite && request.string("confirm") != "yes"
          return failure("Overwriting needs the word 'yes' as confirmation.")
        end

        result = Operations.transfer(info.path, destination, operation,
                                     overwrite: overwrite, dry_run: @session.dry_run?,
                                     create_folders: agreed_folders(request, info.path, destination))
        # A file that was there already is no error, but it went nowhere.
        transferred = result.ok? && !result.target.nil?
        @session.remember_folder(File.dirname(result.target)) if transferred
        report(result, generation, "transferred" => transferred,
                                   "folders" => (result.folders || []).map { |folder| Console.safe(folder) },
                                   "recentFolders" => recent_folders)
      end

      # The missing folders the request agrees to have created. The page agrees
      # by sending back the list it was given, so what it names is compared with
      # what is missing now, in the form it was shown; it is never used as a path.
      def agreed_folders(request, path, destination)
        agreed = request.json["createFolders"]
        return [] unless agreed.is_a?(Array)

        missing = Operations.check_transfer(path, destination).folders || []
        missing.select { |folder| agreed.include?(Console.safe(folder)) }
      end

      # The status "no_trash" means that the file is still in its place. The
      # page then offers to delete it for good, in a request of its own.
      def trash(request)
        with_file(request) do |info, generation|
          @session.taking_away(info) do
            copy = copy_that_stays(request, info)
            # It may have had to wait for another file to be gone.
            result = Operations.trash(info.path, dry_run: @session.dry_run?) do
              raise NoCopyStays if copy && !@session.still_stays?(info, copy)
            end
            report(result, generation, "note" => result.note == true)
          end
        end
      end

      # A file selected because it is an extra copy comes with the ids of the
      # +copies+ that stay behind. If none of them is there any more, this is
      # the last one, and nobody has agreed to moving that. Returns the one
      # that stays, or nil if it is about no copies. To be asked inside
      # +taking_away+.
      def copy_that_stays(request, info)
        return unless request.json.key?("copies")

        @session.copy_that_stays(info, request.json["copies"]) || raise(NoCopyStays)
      end

      # The typed confirmation is enforced here, not only in the page: nothing
      # is deleted unless the request says so in as many words.
      def delete(request)
        with_file(request) do |info, generation|
          next failure("Deleting needs the word 'yes' as confirmation.") unless request.string("confirm") == "yes"

          result = @session.taking_away(info) { Operations.delete(info.path, dry_run: @session.dry_run?) }
          report(result, generation)
        end
      end

      # The system picks the application from the extension, so a file whose
      # extension disagrees with its content — a common disguise — is only
      # opened once the request confirms it in as many words.
      def open_file(request)
        with_file(request) do |info|
          unless info.openable?
            next failure("Opening is disabled for this file (executable content, a launcher file type, " \
                         "or not a regular file).")
          end
          if info.extension_mismatch? && request.string("confirm") != "yes"
            next needs_confirmation("This file's extension disagrees with its actual content — a common " \
                                    "disguise. The system will pick the application from the extension, " \
                                    "not from the content.")
          end
          next success("[dry run] would hand the file to the system default application.") if @session.dry_run?
          if Viewer.open_with_default_app(info.path, wait: false)
            next success("Opened with the system default application.")
          end

          failure("Could not open the file (no system opener available).")
        end
      end

      # System and home directories are almost never what someone means to
      # reorganize, so — as in the terminal — moving into one takes an
      # explicit "yes", unless nothing can be changed anyway.
      def change_folder(request)
        path = request.string("path").to_s
        return failure("A folder is required.") if path.empty?

        if guarded_folder?(path) && request.string("confirm") != "yes"
          return needs_confirmation("#{path} is a system or home directory — its files are almost " \
                                    "certainly not what you meant to reorganize.")
        end

        error = @session.change_directory(path)
        return failure(capitalize(error)) if error

        success("Now reviewing #{@session.directory}.")
      end

      def guarded_folder?(path)
        !@session.read_only? && Directory.guarded?(File.expand_path(path))
      rescue ArgumentError
        false
      end

      def quit
        # Answer first, stop a moment later, so the page can say goodbye.
        @session.stop!
        Thread.new do
          sleep(0.25)
          @on_quit&.call
        end
        success("Stopping. You can close this tab.")
      end

      # --- helpers ------------------------------------------------------------

      # Resolves the requested file once and hands it, with the folder
      # generation its id was issued in, to the block, so no handler ever sees
      # a client-supplied path.
      def with_file(request)
        lookup = @session.lookup(request.param("id") || request.string("id"))
        return stale_file if lookup.error == :stale
        return missing_file if lookup.info.nil?

        yield lookup.info, lookup.generation
      rescue NoCopyStays
        no_copy_stays
      end

      def no_copy_stays
        Response.json({ "status" => "alone",
                        "message" => "No other copy of this file is known to stay in the folder." })
      end

      def missing_file
        Response.json({ "status" => "error", "message" => "That file is no longer there." }, status: 404)
      end

      # The page is showing a folder the program has since left (another tab
      # changed it). Acting on the id now would hit a different file.
      def stale_file
        Response.json({ "status" => "error", "stale" => true,
                        "message" => "The folder changed since this page loaded it — showing it again now." },
                      status: 409)
      end

      def report(result, generation, extra = {})
        Response.json({
                        "status" => result.status.to_s,
                        "message" => Console.safe(result.message),
                        "id" => result.path && @session.id_for(File.basename(result.path), generation)
                      }.merge(extra))
      end

      def success(message)
        Response.json({ "status" => "ok", "message" => Console.safe(message) })
      end

      def failure(message, extra = {})
        Response.json({ "status" => "error", "message" => Console.safe(message) }.merge(extra))
      end

      # Nothing was done; repeat the request with "confirm": "yes" to go ahead.
      def needs_confirmation(message)
        Response.json({ "status" => "confirm", "message" => Console.safe(message) })
      end

      def read_only_refusal
        Response.json({ "status" => "error",
                        "message" => "Read-only mode: nothing can be modified, opened, or deleted." }, status: 403)
      end

      def capitalize(text)
        text.to_s.sub(/\A./, &:upcase)
      end

      def unsatisfiable_range(total)
        Response.new(status: 416,
                     headers: { "Content-Type" => "text/plain; charset=utf-8",
                                "Content-Range" => "bytes */#{total}" })
      end

      # Single "bytes=first-last" ranges only — all a browser needs to seek in
      # an audio or video element. Returns [offset, length, satisfiable?].
      def byte_range(header, total)
        match = header && /\Abytes=(\d{0,15})-(\d{0,15})\z/.match(header.strip)
        return [0, total, true] if match.nil? || total.zero?

        first, last = match.captures
        offset, finish = first.empty? ? suffix_range(last, total) : prefix_range(first, last, total)
        return [0, total, false] if offset.nil? || finish < offset || offset >= total

        [offset, [finish - offset + 1, MAX_RANGE_BYTES].min, true]
      end

      def suffix_range(last, total)
        length = last.to_i
        return [nil, 0] if last.empty? || length.zero?

        [[total - length, 0].max, total - 1]
      end

      def prefix_range(first, last, total)
        offset = first.to_i
        finish = last.empty? ? total - 1 : [last.to_i, total - 1].min
        [offset, finish]
      end
    end
  end
end
