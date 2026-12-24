# frozen_string_literal: true

require_relative "helper"
require_relative "../lib/file_organizer/gui"

require "digest"
require "json"

# Drives Gui::App in-process: Request objects in, Response objects out. No
# socket is opened and no server thread is started.
module GuiAppTest
  include OrganizerTest

  TOKEN = "k" * 32
  HOST = "127.0.0.1:1234"
  ORIGIN = "http://127.0.0.1:1234"
  PNG = ("\x89PNG\r\n\x1A\n".b + "\x00\x00\x00\x0DIHDR".b + ("\x00".b * 48)).freeze

  attr_reader :app, :session

  def setup
    super
    build_app
  end

  def build_app(directory: @dir, read_only: false, dry_run: false, on_quit: nil)
    @session = Gui::Session.new(directory, read_only: read_only, dry_run: dry_run)
    @app = Gui::App.new(session: @session, token: TOKEN, hosts: [HOST, "localhost:1234"],
                        origin: ORIGIN, on_quit: on_quit)
  end

  # Header keys are lowercase, as Connection produces them. A nil value drops
  # the header altogether.
  def request(method, target, headers: {}, body: "")
    app.call(Gui::Request.new(method: method, target: target, headers: headers.compact, body: body))
  end

  def get(target, token: TOKEN, headers: {})
    base = { "host" => HOST, "x-session-token" => token }
    request("GET", target, headers: base.merge(headers))
  end

  # What the page's own fetch() sends for a write.
  def post(path, body = {}, token: TOKEN, headers: {})
    base = { "host" => HOST, "x-session-token" => token, "origin" => ORIGIN,
             "sec-fetch-site" => "same-origin", "content-type" => "application/json" }
    request("POST", path, headers: base.merge(headers), body: JSON.generate(body))
  end

  def json(response)
    JSON.parse(response.body)
  end

  # The id the session hands out for +name+ in the folder it is showing now.
  def id(name)
    session.id_for(name)
  end

  def listed_names
    json(get("/api/files"))["files"].map { |file| file["name"] }
  end

  # Replaces the system opener for the duration of the block, so no test ever
  # launches a real application. Yields the list of paths it was handed, and
  # the list of options that came with them.
  def stub_opener(result = true)
    calls = []
    options_given = []
    original = Viewer.method(:open_with_default_app)
    replace_opener do |file, **options|
      calls << file
      options_given << options
      result
    end
    yield calls, options_given
  ensure
    replace_opener(original) if original
  end

  # Removing the method first keeps `ruby -w` quiet about the redefinition.
  def replace_opener(implementation = nil, &block)
    Viewer.singleton_class.send(:remove_method, :open_with_default_app)
    Viewer.define_singleton_method(:open_with_default_app, implementation || block)
  end
end

class TestGuiAppAuthorization < Minitest::Test
  include GuiAppTest

  def test_interface_assets_are_served_without_the_session_key
    { "/assets/app.css" => "app.css", "/assets/app.js" => "app.js",
      "/assets/favicon.svg" => "favicon.svg" }.each do |route, file|
      response = get(route, token: nil)

      assert_equal 200, response.status, route
      assert_equal Gui::App::ASSETS[route][1], response.headers["Content-Type"]
      assert_equal File.binread(File.join(Gui::App::WEB_ROOT, file)), response.body
    end
  end

  def test_the_page_itself_needs_the_session_key
    assert_equal 403, get("/", token: nil).status

    page = get("/?t=#{TOKEN}", token: nil)
    assert_equal 200, page.status
    assert_equal "text/html; charset=utf-8", page.headers["Content-Type"]
    assert_equal Gui::App::CSP, page.headers["Content-Security-Policy"]
  end

  def test_every_api_read_needs_the_session_key
    write("notes.txt")
    file = id("notes.txt")
    ["/api/session", "/api/files", "/api/file?id=#{file}", "/api/text?id=#{file}",
     "/api/raw?id=#{file}", "/api/hash?id=#{file}", "/api/duplicates?generation=1", "/api/nope"].each do |target|
      response = get(target, token: nil)
      assert_equal 403, response.status, target
      assert_includes response.body, "Not authorized", target
    end
  end

  def test_every_api_write_needs_the_session_key
    notes = write("notes.txt", "keep me\n")
    destination = mkdir("dest")
    body = { "id" => id("notes.txt"), "name" => "renamed.txt", "destination" => destination,
             "confirm" => "yes", "path" => destination }

    stub_opener do |calls|
      (Gui::App::MUTATING_ROUTES + ["/api/folder", "/api/quit"]).each do |route|
        assert_equal 403, post(route, body, token: nil).status, route
      end
      assert_empty calls
    end
    assert_equal "keep me\n", File.read(notes)
    assert_empty Dir.children(destination)
    assert_equal @dir, session.directory
  end

  def test_the_key_is_accepted_from_the_header_or_the_query
    assert_equal 200, get("/api/session").status
    assert_equal 200, get("/api/session?t=#{TOKEN}", token: nil).status
  end

  def test_a_wrong_key_of_the_same_length_is_refused
    wrong = "#{'k' * 31}j"
    assert_equal TOKEN.bytesize, wrong.bytesize

    assert_equal 403, get("/api/session", token: wrong).status
    assert_equal 403, get("/api/session?t=#{wrong}", token: nil).status
    assert_equal 403, get("/?t=#{wrong}", token: nil).status
  end

  def test_a_wrong_key_of_a_different_length_is_refused
    ["", "k", "k" * 31, "k" * 33, "#{TOKEN}#{TOKEN}", "#{TOKEN} "].each do |wrong|
      assert_equal 403, get("/api/session", token: wrong).status, wrong.inspect
      assert_equal 403, get("/api/session?t=#{URI.encode_www_form_component(wrong)}", token: nil).status,
                   wrong.inspect
    end
  end

  def test_an_empty_query_key_is_refused
    assert_equal 403, get("/api/session?t=", token: nil).status
    assert_equal 403, get("/api/session?t", token: nil).status
  end
end

class TestGuiAppHostAndOrigin < Minitest::Test
  include GuiAppTest

  # DNS rebinding: a hostile page resolves its own name to 127.0.0.1, and the
  # browser then sends that name in Host. Even the assets are refused.
  def test_requests_naming_another_host_are_refused
    ["evil.example:1234", "evil.example", "127.0.0.1:9999", "127.0.0.1", "localhost", ""].each do |host|
      headers = { "host" => host }
      response = get("/api/session", headers: headers)
      assert_equal 403, response.status, host.inspect
      assert_includes response.body, "Unexpected Host header"
      assert_equal 403, get("/assets/app.js", token: nil, headers: headers).status, host.inspect
      assert_equal 403, post("/api/quit", {}, headers: headers).status, host.inspect
    end
  end

  def test_both_loopback_names_are_accepted_in_any_case
    ["127.0.0.1:1234", "localhost:1234", "LOCALHOST:1234", "LocalHost:1234"].each do |host|
      assert_equal 200, get("/api/session", headers: { "host" => host }).status, host
    end
  end

  # A browser always sends Host, so a request without one is not a rebinding
  # attempt — but it still gets nothing without the key.
  def test_a_request_without_a_host_header_still_needs_the_key
    no_host = { "host" => nil }

    assert_equal 403, get("/api/session", token: nil, headers: no_host).status
    assert_equal 403, get("/", token: nil, headers: no_host).status
    assert_equal 200, get("/api/session", headers: no_host).status
    assert_equal 200, get("/assets/app.css", token: nil, headers: no_host).status
  end

  def test_writes_from_a_foreign_origin_are_refused
    file = write("keep.txt")
    ["http://evil.example", "null", "http://127.0.0.1:9999", "https://127.0.0.1:1234",
     "http://127.0.0.1:1234/", ""].each do |origin|
      response = post("/api/delete", { "id" => id("keep.txt"), "confirm" => "yes" },
                      headers: { "origin" => origin })
      assert_equal 403, response.status, origin.inspect
      assert_includes response.body, "Cross-origin"
    end
    assert_path_exists file
  end

  def test_writes_not_labelled_same_origin_are_refused
    file = write("keep.txt")
    ["cross-site", "same-site", "none", ""].each do |site|
      response = post("/api/delete", { "id" => id("keep.txt"), "confirm" => "yes" },
                      headers: { "sec-fetch-site" => site })
      assert_equal 403, response.status, site.inspect
    end
    assert_path_exists file
  end

  # The cross-site label wins even when the Origin header looks right.
  def test_a_cross_site_label_is_refused_with_our_own_origin
    file = write("keep.txt")
    response = post("/api/delete", { "id" => id("keep.txt"), "confirm" => "yes" },
                    headers: { "origin" => ORIGIN, "sec-fetch-site" => "cross-site" })

    assert_equal 403, response.status
    assert_path_exists file
  end

  # A client that is not a browser sends neither header; the key is then the
  # only credential, as for any read.
  def test_writes_without_browser_labels_are_accepted_with_the_key
    file = write("gone.txt")
    response = post("/api/delete", { "id" => id("gone.txt"), "confirm" => "yes" },
                    headers: { "origin" => nil, "sec-fetch-site" => nil })

    assert_equal "ok", json(response)["status"]
    refute_path_exists file
  end

  # The other origins include another port of this machine, which a browser
  # calls same-site.
  def test_reads_labelled_as_coming_from_another_origin_are_refused
    write("keep.txt")
    file = id("keep.txt")
    targets = ["/api/session", "/api/files", "/api/file?id=#{file}", "/api/text?id=#{file}",
               "/api/raw?id=#{file}", "/api/hash?id=#{file}", "/api/duplicates?generation=1"]
    labels = [{ "sec-fetch-site" => "cross-site" }, { "sec-fetch-site" => "same-site" },
              { "sec-fetch-site" => "" }, { "origin" => "http://evil.example" }, { "origin" => "null" },
              { "origin" => ORIGIN, "sec-fetch-site" => "cross-site" }]

    targets.product(labels).each do |target, headers|
      response = get(target, headers: headers)
      assert_equal 403, response.status, [target, headers].inspect
      assert_includes response.body, "Cross-origin"
    end
  end

  # "none" is the person's own doing: a typed address, or a picture opened in
  # a tab of its own.
  def test_reads_by_the_page_or_the_person_are_answered
    [{}, { "sec-fetch-site" => "same-origin" }, { "sec-fetch-site" => "none" },
     { "origin" => ORIGIN, "sec-fetch-site" => "same-origin" }].each do |headers|
      assert_equal 200, get("/api/session", headers: headers).status, headers.inspect
    end
  end

  # The browser arrives from the launch page, a local file, which it labels
  # cross-site. The page holds no data; it asks for that itself.
  def test_the_page_itself_opens_from_the_launch_page
    response = get("/?t=#{TOKEN}", token: nil, headers: { "sec-fetch-site" => "cross-site" })
    assert_equal 200, response.status
    assert_equal 403, get("/", token: "wrong", headers: { "sec-fetch-site" => "cross-site" }).status
  end
end

class TestGuiAppListing < Minitest::Test
  include GuiAppTest

  def test_lists_regular_files_and_symlinks_but_not_directories
    write("b.txt")
    write("A.txt")
    mkdir("sub")
    File.symlink(path("b.txt"), path("link"))

    data = json(get("/api/files"))
    assert_equal ["A.txt", "b.txt", "link"], data["files"].map { |file| file["name"] }
    assert_equal @dir, data["directory"]
    assert_equal false, data["truncated"]
    assert_equal Gui::Session::MAX_ENTRIES, data["limit"]

    link = data["files"].find { |file| file["name"] == "link" }
    assert_equal true, link["symlink"]
    assert_equal "link", link["category"]
    assert_equal false, link["openable"]
  end

  def test_ids_round_trip_to_the_same_file
    write("one.txt", "first\n")
    write("two words.txt", "second\n")
    write(".hidden", "third\n")

    files = json(get("/api/files"))["files"]
    assert_equal 3, files.size
    files.each do |summary|
      assert_match Gui::Session::ID_FORMAT, summary["id"]
      assert_equal summary["name"], Gui.decode_id(summary["id"].split(".", 2).last)

      detail = json(get("/api/file?id=#{summary['id']}"))
      assert_equal summary["name"], detail["name"]
      assert_equal summary["id"], detail["id"]
    end
  end

  # File names are untrusted bytes: escape sequences, bidi overrides and
  # invalid UTF-8 must reach the page defanged, while the id still names the
  # file exactly.
  def test_names_are_sanitized_and_their_ids_still_reach_the_file
    listed = assert_listed_safely("odd#{GARBLING}.txt", "rlo\u202Egnp.exe")

    assert_includes listed, "odd#{GARBLING_SHOWN}.txt"
    assert_includes listed, "rlo\\u{202E}gnp.exe"
  end

  def test_a_name_that_is_not_valid_text_is_listed_and_its_id_still_reaches_the_file
    not_on :windows, :mac, because: "names are always valid text there"
    assert_includes assert_listed_safely("bell\a.txt", "caf\xE9.txt".b), "caf?.txt"
  end

  # Returns the names as they are shown, once every one of them has been found
  # harmless and its id to lead to that very file.
  def assert_listed_safely(*names)
    names.each { |name| File.binwrite(File.join(@dir.b, name.b), "content of #{name.b.inspect}") }

    response = get("/api/files")
    assert response.body.dup.force_encoding(Encoding::UTF_8).valid_encoding?
    files = json(response)["files"]
    assert_equal names.size, files.size

    files.each do |summary|
      refute_match(/[\p{Cc}\p{Cf}]/, summary["name"])
      raw = Gui.decode_id(summary["id"].split(".", 2).last)
      assert_includes names.map(&:b), raw.b

      hash = json(get("/api/hash?id=#{summary['id']}"))
      assert_equal "ok", hash["status"]
      assert_equal Digest::SHA256.file(File.join(@dir.b, raw.b)).hexdigest, hash["sha256"]
    end
    files.map { |summary| summary["name"] }
  end

  def test_summaries_flag_content_that_disagrees_with_the_extension
    write("photo.pdf", PNG)
    summary = json(get("/api/files"))["files"].first

    assert_equal "png", summary["format"]
    assert_equal true, summary["mismatch"]
    assert_equal "image", summary["media"]
  end

  # After an action the page replaces that one entry of its list with what it
  # is told about the file, instead of asking for the whole folder again.
  def test_a_files_details_include_all_that_its_list_entry_has
    write("notes.txt", "hello\n")
    write(".hidden", "")
    write("disguised.pdf", PNG)
    File.symlink(path("notes.txt"), path("link"))
    entries = json(get("/api/files"))["files"]

    assert_equal 4, entries.size
    entries.each do |entry|
      assert_equal entry, json(get("/api/file?id=#{entry["id"]}")).slice(*entry.keys), entry["name"]
    end
  end

  def test_the_id_a_rename_answers_with_is_the_one_the_list_uses
    write("before.txt")
    answer = json(post("/api/rename", { "id" => id("before.txt"), "name" => "after.png" }))
    entry = json(get("/api/files"))["files"].first

    assert_equal entry["id"], answer["id"]
    assert_equal entry, json(get("/api/file?id=#{answer["id"]}")).slice(*entry.keys)
  end

  def test_text_preview_is_served_for_text_only
    write("notes.txt", "line one\nline \e[31mtwo\n")
    write("pic.png", PNG)

    text = json(get("/api/text?id=#{id('notes.txt')}"))
    assert_equal "ok", text["status"]
    assert_equal ["line one", "line \\x1B[31mtwo"], text["lines"]
    assert_equal "error", json(get("/api/text?id=#{id('pic.png')}"))["status"]
  end
end

class TestGuiAppFileIds < Minitest::Test
  include GuiAppTest

  def setup
    super
    @secret = write("secret.txt", "outside the reviewed folder\n")
    @root = mkdir("root")
    write("root/a/b", "nested\n")
    write("root/visible.txt")
    mkdir("root/sub")
    build_app(directory: @root)
  end

  READ_ROUTES = %w[/api/file /api/text /api/raw /api/hash].freeze

  # An id is decoded to a name and joined onto the reviewed folder; a decoded
  # name that is not a single path component must never reach the disk.
  def test_ids_that_decode_to_traversal_are_not_found
    ["../secret.txt", "a/b", ".", "..", "nul\0byte", "visible.txt\0", @secret, "/etc/passwd",
     "./visible.txt", "x" * 256].each do |name|
      READ_ROUTES.each do |route|
        response = get("#{route}?id=#{id(name)}")
        assert_equal 404, response.status, "#{route} #{name.inspect}"
      end
    end
  end

  def test_traversal_ids_cannot_reach_a_write
    stub_opener do |calls|
      %w[/api/trash /api/delete /api/rename /api/open /api/copy /api/move].each do |route|
        response = post(route, { "id" => id("../secret.txt"), "confirm" => "yes", "name" => "stolen.txt",
                                 "destination" => @root })
        assert_equal 404, response.status, route
      end
      assert_empty calls
    end
    assert_equal "outside the reviewed folder\n", File.read(@secret)
    refute_path_exists path("root", "secret.txt")
  end

  def test_ids_that_are_not_ids_are_not_found
    ["../secret.txt", "%2e%2e", "", "a%20b", "a.b", "Zm9v=", "A" * 701].each do |raw|
      assert_equal 404, get("/api/file?id=#{raw}").status, raw
    end
    assert_equal 404, get("/api/file").status
    assert_equal 404, post("/api/delete", { "id" => 42, "confirm" => "yes" }).status
  end

  def test_a_subdirectory_is_not_a_file
    assert_equal 404, get("/api/file?id=#{id('sub')}").status
    assert_equal 404, post("/api/delete", { "id" => id("sub"), "confirm" => "yes" }).status
    assert File.directory?(path("root", "sub"))
  end

  def test_an_ordinary_id_still_resolves
    assert_equal 200, get("/api/file?id=#{id('visible.txt')}").status
  end
end

class TestGuiAppWrites < Minitest::Test
  include GuiAppTest

  # The page asks for the typed word, but the server must not trust that it
  # did: anything other than the exact string "yes" deletes nothing.
  def test_delete_requires_the_word_yes
    file = write("keep.txt")
    [nil, "y", "Yes", "YES", " yes", "yes ", true, 1, ["yes"]].each do |answer|
      body = { "id" => id("keep.txt") }
      body["confirm"] = answer unless answer.nil?
      result = json(post("/api/delete", body))

      assert_equal "error", result["status"], answer.inspect
      assert_includes result["message"], "'yes'"
      assert_path_exists file
    end

    result = json(post("/api/delete", { "id" => id("keep.txt"), "confirm" => "yes" }))
    assert_equal "ok", result["status"]
    assert_nil result["id"]
    refute_path_exists file
  end

  def test_delete_removes_a_symlink_and_not_its_target
    target = write("target.txt", "still here\n")
    File.symlink(target, path("link"))

    assert_equal "ok", json(post("/api/delete", { "id" => id("link"), "confirm" => "yes" }))["status"]
    refute File.symlink?(path("link"))
    assert_equal "still here\n", File.read(target)
  end

  def test_rename_answers_with_the_id_of_the_new_name
    write("before.txt", "payload\n")
    result = json(post("/api/rename", { "id" => id("before.txt"), "name" => "after.txt" }))

    assert_equal "ok", result["status"]
    assert_equal id("after.txt"), result["id"]
    assert_equal "after.txt", json(get("/api/file?id=#{result['id']}"))["name"]
    refute_path_exists path("before.txt")
  end

  def test_rename_refuses_names_that_leave_the_folder
    file = write("before.txt")
    ["../escaped.txt", "sub/nested.txt", "..", ".", "bell\a.txt"].each do |name|
      result = json(post("/api/rename", { "id" => id("before.txt"), "name" => name }))
      assert_equal "error", result["status"], name.inspect
      assert_equal id("before.txt"), result["id"]
    end
    assert_equal "error", json(post("/api/rename", { "id" => id("before.txt"), "name" => "" }))["status"]
    assert_equal "error", json(post("/api/rename", { "id" => id("before.txt"), "name" => 7 }))["status"]

    assert_path_exists file
    assert_equal ["before.txt"], Dir.children(@dir)
    refute_path_exists File.join(File.dirname(@dir), "escaped.txt")
  end

  def test_rename_refuses_to_replace_an_existing_file
    write("before.txt")
    write("taken.txt", "do not lose me\n")
    result = json(post("/api/rename", { "id" => id("before.txt"), "name" => "taken.txt" }))

    assert_equal "conflict", result["status"]
    assert_equal "do not lose me\n", File.read(path("taken.txt"))
  end

  def test_copy_overwrites_only_when_asked_with_a_real_true
    write("report.txt", "new\n")
    destination = mkdir("dest")
    existing = File.join(destination, "report.txt")
    File.binwrite(existing, "old\n")
    body = { "id" => id("report.txt"), "destination" => destination }

    [nil, "true", 1, "yes"].each do |overwrite|
      result = json(post("/api/copy", overwrite.nil? ? body : body.merge("overwrite" => overwrite)))
      assert_equal "conflict", result["status"], overwrite.inspect
      assert_equal "old\n", File.read(existing)
    end

    # Replacing a file takes the word "yes", as in the terminal.
    [nil, "y", "YES"].each do |confirm|
      result = json(post("/api/copy", body.merge("overwrite" => true, "confirm" => confirm).compact))
      assert_equal "error", result["status"], confirm.inspect
      assert_includes result["message"], "yes"
      assert_equal "old\n", File.read(existing)
    end

    result = json(post("/api/copy", body.merge("overwrite" => true, "confirm" => "yes")))
    assert_equal "ok", result["status"]
    assert_equal id("report.txt"), result["id"]
    assert_equal "new\n", File.read(existing)
    assert_path_exists path("report.txt")
  end

  def test_copy_refuses_to_write_through_a_symlink_at_the_destination
    write("report.txt", "payload\n")
    outside = write("outside/precious.txt", "must survive\n")
    destination = mkdir("dest")
    File.symlink(outside, File.join(destination, "report.txt"))

    result = json(post("/api/copy", { "id" => id("report.txt"), "destination" => destination,
                                      "overwrite" => true, "confirm" => "yes" }))
    assert_equal "error", result["status"]
    assert_includes result["message"], "symbolic link"
    assert_equal "must survive\n", File.read(outside)
  end

  def test_move_answers_without_an_id
    write("report.txt", "payload\n")
    destination = mkdir("dest")
    result = json(post("/api/move", { "id" => id("report.txt"), "destination" => destination }))

    assert_equal "ok", result["status"]
    assert_nil result["id"]
    refute_path_exists path("report.txt")
    assert_equal "payload\n", File.read(File.join(destination, "report.txt"))
  end

  def test_missing_folders_are_created_only_when_each_was_agreed_to
    write("report.txt", "payload\n")
    destination = path("new/2026")
    body = { "id" => id("report.txt"), "destination" => destination }

    [nil, false, true, "true", 1, "yes", destination, [], [destination], [path("new")], { path("new") => true }].each do |create|
      result = json(post("/api/move", create.nil? ? body : body.merge("createFolders" => create)))
      assert_equal "missing", result["status"], create.inspect
      assert_equal "Does not exist: #{destination}", result["message"]
      assert_equal [path("new"), destination], result["folders"]
      refute_path_exists path("new")
    end

    result = json(post("/api/move", body.merge("createFolders" => [path("new"), destination])))
    assert_equal "ok", result["status"], result["message"]
    assert_equal "payload\n", File.read(File.join(destination, "report.txt"))
  end

  def test_the_names_of_missing_folders_are_sanitized
    write("report.txt")
    result = json(post("/api/copy", { "id" => id("report.txt"), "destination" => path("a#{TURNING}b") }))

    assert_equal ["#{@dir}/a#{TURNING_SHOWN}b"], result["folders"]

    agreed = json(post("/api/copy", { "id" => id("report.txt"), "destination" => path("a#{TURNING}b"),
                                      "createFolders" => result["folders"] }))
    assert_equal "ok", agreed["status"], agreed["message"]
    assert_path_exists path("a#{TURNING}b/report.txt")
  end

  def test_a_short_destination_is_inside_the_folder_being_reviewed
    write("report.txt", "payload\n")
    result = json(post("/api/copy", { "id" => id("report.txt"), "destination" => "Taxes",
                                      "createFolders" => [path("Taxes")] }))

    assert_equal "ok", result["status"], result["message"]
    assert_equal "payload\n", File.read(path("Taxes/report.txt"))
  end

  def test_a_transfer_needs_a_destination
    write("report.txt")
    %w[/api/copy /api/move].each do |route|
      result = json(post(route, { "id" => id("report.txt") }))
      assert_equal "error", result["status"]
      assert_includes result["message"], "destination"
    end
    assert_path_exists path("report.txt")
  end

  def test_writes_cannot_be_reached_with_a_get
    file = write("keep.txt")
    %w[/api/trash /api/delete /api/rename /api/move /api/open].each do |route|
      assert_equal 404, get("#{route}?id=#{id('keep.txt')}&confirm=yes&name=x.txt").status, route
    end
    assert_path_exists file
  end

  def test_an_unknown_post_route_is_not_found
    assert_equal 404, post("/api/files").status
    assert_equal 404, post("/api/rename/", { "id" => id("x") }).status
  end
end

class TestGuiAppReadOnly < Minitest::Test
  include GuiAppTest

  def setup
    super
    build_app(read_only: true)
    @notes = write("notes.txt", "keep me\n")
    @destination = mkdir("dest")
  end

  def test_refuses_every_mutating_route_and_leaves_the_files_alone
    file = id("notes.txt")
    bodies = {
      "/api/rename" => { "id" => file, "name" => "renamed.txt" },
      "/api/copy" => { "id" => file, "destination" => @destination, "overwrite" => true },
      "/api/move" => { "id" => file, "destination" => @destination, "overwrite" => true },
      "/api/trash" => { "id" => file },
      "/api/delete" => { "id" => file, "confirm" => "yes" },
      "/api/open" => { "id" => file, "confirm" => "yes" }
    }
    assert_equal Gui::App::MUTATING_ROUTES.sort, bodies.keys.sort

    stub_opener do |calls|
      bodies.each do |route, body|
        response = post(route, body)
        assert_equal 403, response.status, route
        assert_equal "error", json(response)["status"]
        assert_includes json(response)["message"], "Read-only"
      end
      assert_empty calls
    end

    assert_equal "keep me\n", File.read(@notes)
    assert_equal %w[dest notes.txt], Dir.children(@dir).sort
    assert_empty Dir.children(@destination)
  end

  # The refusal does not depend on the id naming a real file.
  def test_creates_no_folder
    %w[/api/copy /api/move].each do |route|
      body = { "id" => id("notes.txt"), "destination" => path("new"), "createFolders" => [path("new")] }
      assert_equal 403, post(route, body).status, route
    end
    refute_path_exists path("new")
  end

  def test_refuses_mutating_routes_before_looking_up_the_file
    Gui::App::MUTATING_ROUTES.each do |route|
      assert_equal 403, post(route, { "id" => id("no-such-file") }).status, route
    end
  end

  def test_still_serves_reads_including_checksums
    hash = json(get("/api/hash?id=#{id('notes.txt')}"))
    assert_equal "ok", hash["status"]
    assert_equal Digest::SHA256.hexdigest("keep me\n"), hash["sha256"]

    assert_equal ["dest"], json(get("/api/session"))["subdirectories"].map { |entry| entry["name"] }
    assert_equal ["notes.txt"], listed_names
    assert_equal 200, get("/api/file?id=#{id('notes.txt')}").status
    assert_equal "ok", json(get("/api/text?id=#{id('notes.txt')}"))["status"]
  end

  # Nothing can be changed in read-only mode, so a system folder can be
  # browsed without the confirmation a writable session asks for.
  def test_a_system_folder_needs_no_confirmation
    result = json(post("/api/folder", { "path" => SYSTEM_FOLDER }))

    assert_equal "ok", result["status"]
    assert_equal SYSTEM_FOLDER, session.directory
  end

  def test_read_only_wins_over_dry_run
    build_app(read_only: true, dry_run: true)
    data = json(get("/api/session"))

    assert_equal true, data["readOnly"]
    assert_equal false, data["dryRun"]
    assert_equal 403, post("/api/delete", { "id" => id("notes.txt"), "confirm" => "yes" }).status
    assert_path_exists @notes
  end
end

class TestGuiAppDryRun < Minitest::Test
  include GuiAppTest

  def setup
    super
    build_app(dry_run: true)
    @source = write("report.txt", "payload\n")
    @destination = mkdir("dest")
  end

  def test_rename_is_reported_and_not_done
    result = json(post("/api/rename", { "id" => id("report.txt"), "name" => "after.txt" }))

    assert_equal "ok", result["status"]
    assert_includes result["message"], "[dry run] would rename"
    assert_equal id("report.txt"), result["id"]
    assert_path_exists @source
    refute_path_exists path("after.txt")
  end

  def test_copy_and_move_are_reported_and_not_done
    %w[copy move].each do |operation|
      result = json(post("/api/#{operation}", { "id" => id("report.txt"), "destination" => @destination }))

      assert_equal "ok", result["status"], operation
      assert_includes result["message"], "[dry run] would #{operation}"
      assert_equal id("report.txt"), result["id"]
    end
    assert_equal "payload\n", File.read(@source)
    assert_empty Dir.children(@destination)
  end

  def test_a_new_folder_is_reported_and_not_created
    result = json(post("/api/move", { "id" => id("report.txt"), "destination" => path("new"),
                                      "createFolders" => [path("new")] }))

    assert_equal "ok", result["status"]
    assert_includes result["message"], "[dry run] would create #{path('new')} and move"
    refute_path_exists path("new")
    assert_path_exists @source
  end

  def test_delete_is_reported_and_not_done
    result = json(post("/api/delete", { "id" => id("report.txt"), "confirm" => "yes" }))

    assert_equal "ok", result["status"]
    assert_includes result["message"], "[dry run] would delete"
    assert_path_exists @source
  end

  def test_open_is_reported_and_no_application_is_started
    stub_opener do |calls|
      result = json(post("/api/open", { "id" => id("report.txt") }))
      assert_equal "ok", result["status"]
      assert_includes result["message"], "[dry run]"
      assert_empty calls
    end
  end

  def test_requests_are_still_validated
    assert_equal "error", json(post("/api/rename", { "id" => id("report.txt"), "name" => "../x" }))["status"]
    assert_equal "error", json(post("/api/delete", { "id" => id("report.txt") }))["status"]
    assert_equal "missing", json(post("/api/copy", { "id" => id("report.txt"), "destination" => path("missing") }))["status"]
    refute_path_exists path("missing")
    assert_path_exists @source
  end

  def test_the_session_reports_dry_run
    data = json(get("/api/session"))
    assert_equal true, data["dryRun"]
    assert_equal false, data["readOnly"]
  end
end

class TestGuiAppOpen < Minitest::Test
  include GuiAppTest

  def open_file(name, body = {})
    json(post("/api/open", { "id" => id(name) }.merge(body)))
  end

  def test_hands_a_plain_document_to_the_system_opener
    file = write("notes.txt")
    stub_opener do |calls|
      assert_equal "ok", open_file("notes.txt")["status"]
      assert_equal [file], calls
    end
  end

  # A launcher may stay in the foreground for as long as the application runs;
  # waiting for it would keep a worker from answering anything else.
  def test_does_not_wait_for_the_application_to_close
    write("notes.txt")
    stub_opener do |_calls, options_given|
      open_file("notes.txt")
      assert_equal [{ wait: false }], options_given
    end
  end

  def test_reports_when_no_opener_is_available
    write("notes.txt")
    stub_opener(false) do |calls|
      result = open_file("notes.txt")
      assert_equal "error", result["status"]
      assert_includes result["message"], "Could not open"
      assert_equal 1, calls.size
    end
  end

  # A .desktop entry is inert text that tells the desktop to run a command
  # line; the extension decides, whatever the content looks like, and no
  # confirmation unlocks it.
  def test_launcher_files_are_never_opened
    write("app.desktop", "[Desktop Entry]\nType=Application\nExec=sh -c 'echo pwned'\n")
    write("Shortcut.DESKTOP", "[Desktop Entry]\nExec=true\n")
    write("link.lnk", "plain text\n")

    stub_opener do |calls|
      %w[app.desktop Shortcut.DESKTOP link.lnk].each do |name|
        result = open_file(name, "confirm" => "yes")
        assert_equal "error", result["status"], name
        assert_includes result["message"], "launcher"
      end
      assert_empty calls
    end
  end

  def test_executables_and_symlinks_are_never_opened
    write("tool", "\x7FELF\x02\x01\x01\x00padding".b)
    File.symlink(write("target.txt"), path("link.txt"))

    assert_never_opened("tool", "link.txt")
  end

  def test_files_with_the_executable_bit_are_never_opened
    not_on :windows, because: "Windows has no permission bits"
    File.chmod(0o755, write("run.txt", "hello\n"))

    assert_never_opened("run.txt")
  end

  def assert_never_opened(*names)
    stub_opener do |calls|
      names.each do |name|
        assert_equal "error", open_file(name, "confirm" => "yes")["status"], name
      end
      assert_empty calls
    end
  end

  # The opener picks the application from the extension, so PNG bytes named
  # .pdf would go to the PDF reader. Nothing is launched until the request
  # confirms it in as many words.
  def test_a_disguised_file_needs_confirmation_before_opening
    file = write("invoice.pdf", PNG)

    stub_opener do |calls|
      [{}, { "confirm" => "y" }, { "confirm" => true }, { "confirm" => "YES" }].each do |body|
        result = open_file("invoice.pdf", body)
        assert_equal "confirm", result["status"], body.inspect
        assert_includes result["message"], "extension"
      end
      assert_empty calls

      assert_equal "ok", open_file("invoice.pdf", "confirm" => "yes")["status"]
      assert_equal [file], calls
    end
  end
end

# Ids carry the folder they were issued for.
class TestGuiAppStaleIds < Minitest::Test
  include GuiAppTest

  # Regression: another tab switched the program to a different folder, and
  # this page's delete then removed a same-named file there.
  def test_a_page_showing_an_earlier_folder_cannot_act_on_the_new_one
    write("a.txt", "in the first folder\n")
    other = mkdir("other")
    File.binwrite(File.join(other, "a.txt"), "in the second folder\n")
    old_id = id("a.txt")

    assert_equal "ok", json(post("/api/folder", { "path" => other }))["status"]
    response = post("/api/delete", { "id" => old_id, "confirm" => "yes" })

    assert_equal 409, response.status
    assert json(response)["stale"]
    assert_equal "in the second folder\n", File.read(File.join(other, "a.txt"))
    assert_path_exists path("a.txt")
  end

  def test_reads_with_a_stale_id_are_refused_too
    write("a.txt")
    old_id = id("a.txt")
    assert_equal "ok", json(post("/api/folder", { "path" => mkdir("other") }))["status"]

    %w[/api/file /api/text /api/raw /api/hash].each do |route|
      assert_equal 409, get("#{route}?id=#{old_id}").status, route
    end
  end

  def test_the_listing_hands_out_ids_for_the_current_folder
    write("a.txt")
    first = json(get("/api/files"))
    post("/api/folder", { "path" => @dir })
    second = json(get("/api/files"))

    refute_equal first["generation"], second["generation"]
    refute_equal first["files"].first["id"], second["files"].first["id"]
    assert_equal "a.txt", json(get("/api/file?id=#{second['files'].first['id']}"))["name"]
  end
end

class TestGuiAppChecksums < Minitest::Test
  include GuiAppTest

  def test_a_checksum_is_computed_once_and_remembered
    file = write("data.bin", "x" * 10_000)
    reads = 0
    sha = SafeFile.method(:sha256)
    result = SafeFile.stub(:sha256, ->(*args, **opts) { reads += 1; sha.call(*args, **opts) }) do
      2.times.map { json(get("/api/hash?id=#{id('data.bin')}")) }
    end

    assert_equal [Digest::SHA256.file(file).hexdigest] * 2, result.map { |r| r["sha256"] }
    assert_equal 1, reads
  end

  def test_asking_again_while_it_runs_does_not_start_a_second_read
    write("data.bin", "x")
    started = Queue.new
    release = Queue.new
    slow = lambda do |*, **|
      started << true
      release.pop
      "f" * 64
    end
    SafeFile.stub(:sha256, slow) do
      first = Thread.new { json(get("/api/hash?id=#{id('data.bin')}")) }
      started.pop
      second = json(get("/api/hash?id=#{id('data.bin')}"))
      release << true

      assert_equal "error", second["status"]
      assert_equal true, second["busy"]
      assert_includes second["message"], "already being computed"
      assert_equal "ok", first.value["status"]
    end
  end

  def test_a_changed_file_is_checksummed_again
    file = write("data.bin", "one")
    first = json(get("/api/hash?id=#{id('data.bin')}"))["sha256"]
    File.binwrite(file, "two!")
    second = json(get("/api/hash?id=#{id('data.bin')}"))["sha256"]

    assert_equal Digest::SHA256.hexdigest("two!"), second
    refute_equal first, second
  end

  def test_stopping_abandons_a_checksum_in_progress
    write("data.bin", "x" * ((1 << 20) * 3))
    session.stop!
    result = json(get("/api/hash?id=#{id('data.bin')}"))

    assert_equal "error", result["status"]
    assert_includes result["message"], "Stopped"
  end
end

class TestGuiAppFolder < Minitest::Test
  include GuiAppTest

  def change(path, body = {})
    json(post("/api/folder", { "path" => path }.merge(body)))
  end

  def test_changes_to_an_ordinary_folder
    sub = mkdir("sub")
    File.binwrite(File.join(sub, "inside.txt"), "x")

    result = change(sub)
    assert_equal "ok", result["status"]
    assert_equal sub, session.directory
    assert_equal ["inside.txt"], listed_names
  end

  def test_a_system_or_home_folder_needs_confirmation
    ["/etc", "/etc/", "/usr/../etc", "/usr/share", "/", "~"].each do |guarded|
      result = change(guarded)
      assert_equal "confirm", result["status"], guarded
      assert_equal @dir, session.directory, guarded

      assert_equal "confirm", change(guarded, "confirm" => "y")["status"], guarded
      assert_equal @dir, session.directory
    end
  end

  # Regression: "//etc" is /etc, but the check compared the text, and a
  # link to /etc was only compared by its own name.
  def test_a_system_folder_spelled_with_a_doubled_slash_still_needs_confirmation
    ["//etc", "///etc", "//"].each do |guarded|
      result = change(guarded)
      assert_equal "confirm", result["status"], guarded
      assert_equal @dir, session.directory, guarded
    end
  end

  def test_a_symlink_to_a_system_folder_still_needs_confirmation
    File.symlink(SYSTEM_FOLDER, path("settings"))
    result = change(path("settings"))

    assert_equal "confirm", result["status"]
    assert_equal @dir, session.directory
  end

  def test_a_system_folder_is_entered_once_confirmed
    result = change(SYSTEM_FOLDER, "confirm" => "yes")

    assert_equal "ok", result["status"]
    assert_equal SYSTEM_FOLDER, session.directory
  end

  def test_unusable_folders_are_reported_and_nothing_changes
    file = write("plain.txt")
    { path("missing") => "Does not exist", file => "Not a directory", "" => "A folder is required" }.each do |target, message|
      result = change(target)
      assert_equal "error", result["status"], target
      assert_includes result["message"], message
    end
    assert_equal "error", change("bad\0path")["status"]
    assert_equal "error", json(post("/api/folder", { "path" => ["/tmp"] }))["status"]
    assert_equal @dir, session.directory
  end
end

class TestGuiAppRaw < Minitest::Test
  include GuiAppTest

  def raw(name, range: nil)
    get("/api/raw?id=#{id(name)}", headers: { "range" => range })
  end

  def test_serves_a_png_sandboxed_and_unsniffable
    file = write("pic.png", PNG)
    response = raw("pic.png")

    assert_equal 200, response.status
    assert response.stream?
    assert_equal file, response.file_path
    assert_equal 0, response.file_offset
    assert_equal PNG.bytesize, response.file_length
    assert_equal "image/png", response.headers["Content-Type"]
    assert_equal "default-src 'none'; sandbox", response.headers["Content-Security-Policy"]
    assert_equal "bytes", response.headers["Accept-Ranges"]
    assert_nil response.headers["Content-Range"]

    # nosniff is added to every response on its way out; check it is there.
    head = Gui::Server.new.send(:head, response)
    assert_includes head, "X-Content-Type-Options: nosniff\r\n"
    assert_includes head, "Content-Security-Policy: default-src 'none'; sandbox\r\n"
    assert_includes head, "Content-Length: #{PNG.bytesize}\r\n"
  end

  def test_serves_a_requested_byte_range
    write("pic.png", PNG)
    response = raw("pic.png", range: "bytes=8-15")

    assert_equal 206, response.status
    assert_equal 8, response.file_offset
    assert_equal 8, response.file_length
    assert_equal "bytes 8-15/#{PNG.bytesize}", response.headers["Content-Range"]
  end

  def test_a_range_past_the_end_is_unsatisfiable
    write("pic.png", PNG)
    response = raw("pic.png", range: "bytes=#{PNG.bytesize}-")

    assert_equal 416, response.status
    refute response.stream?
    assert_equal "bytes */#{PNG.bytesize}", response.headers["Content-Range"]
  end

  def test_a_long_range_is_capped
    file = write("big.png", PNG)
    total = Gui::App::MAX_RANGE_BYTES + 4096
    File.truncate(file, total) # sparse: nothing is actually written
    response = raw("big.png", range: "bytes=0-")

    assert_equal 206, response.status
    assert_equal Gui::App::MAX_RANGE_BYTES, response.file_length
    assert_equal "bytes 0-#{Gui::App::MAX_RANGE_BYTES - 1}/#{total}", response.headers["Content-Range"]
  end

  # SVG and PDF are documents that can carry script; text and HTML are not
  # media. None of them is ever served to the page as a file — whatever the
  # extension says, since the type comes from the content.
  def test_scriptable_and_non_media_formats_are_refused
    write("drawing.svg", %(<svg xmlns="http://www.w3.org/2000/svg"><script>alert(1)</script></svg>))
    write("drawing.png", %(<svg xmlns="http://www.w3.org/2000/svg"><script>alert(1)</script></svg>))
    write("paper.pdf", "%PDF-1.7\n1 0 obj << /JS (app.alert(1)) >> endobj\n")
    write("notes.txt", "hello\n")
    write("page.html", "<html><script>alert(1)</script></html>")

    %w[drawing.svg drawing.png paper.pdf notes.txt page.html].each do |name|
      response = raw(name)
      assert_equal 415, response.status, name
      refute response.stream?, name
    end
  end

  def test_a_symlink_is_refused_even_to_a_png
    write("pic.png", PNG)
    outside = write("outside/elsewhere.png", PNG)
    File.symlink(path("pic.png"), path("link.png"))
    File.symlink(outside, path("away.png"))

    assert_equal 415, raw("link.png").status
    assert_equal 415, raw("away.png").status
  end

  def test_checksums_refuse_a_symlink
    File.symlink(write("target.txt"), path("link.txt"))
    assert_equal "error", json(get("/api/hash?id=#{id('link.txt')}"))["status"]
  end
end

class TestGuiAppByteRange < Minitest::Test
  include GuiAppTest

  MAX = Gui::App::MAX_RANGE_BYTES

  def range(header, total = 1000)
    app.send(:byte_range, header, total)
  end

  def test_no_header_or_junk_serves_the_whole_file
    [nil, "", "bytes=", "bytes=abc", "items=0-9", "Bytes 0-9", "bytes=0-9,20-29", "bytes=0-9x",
     "bytes=--5", "bytes=1-2-3", "bytes=1234567890123456-", "bytes=0-1234567890123456"].each do |header|
      assert_equal [0, 1000, true], range(header), header.inspect
    end
  end

  def test_explicit_ranges
    assert_equal [0, 100, true], range("bytes=0-99")
    assert_equal [0, 1, true], range("bytes=0-0")
    assert_equal [999, 1, true], range("bytes=999-999")
    assert_equal [10, 10, true], range("  bytes=10-19  ")
    assert_equal [0, 1000, true], range("bytes=0-999")
  end

  def test_a_last_position_past_the_end_is_clamped
    assert_equal [990, 10, true], range("bytes=990-5000")
    assert_equal [0, 1000, true], range("bytes=0-999999999999999")
  end

  def test_open_ended_ranges_run_to_the_end
    assert_equal [500, 500, true], range("bytes=500-")
    assert_equal [999, 1, true], range("bytes=999-")
    assert_equal [0, 1000, true], range("bytes=0-")
  end

  def test_suffix_ranges_count_from_the_end
    assert_equal [900, 100, true], range("bytes=-100")
    assert_equal [999, 1, true], range("bytes=-1")
    assert_equal [0, 1000, true], range("bytes=-1000")
    assert_equal [0, 1000, true], range("bytes=-5000")
  end

  def test_ranges_beyond_the_end_are_unsatisfiable
    ["bytes=1000-", "bytes=1000-1000", "bytes=5000-6000", "bytes=999999999999999-", "bytes=-0"].each do |header|
      refute range(header)[2], header
    end
  end

  def test_an_inverted_range_never_yields_a_negative_length
    offset, length, satisfiable = range("bytes=500-100")
    assert(!satisfiable || (offset.zero? && length == 1000))
  end

  def test_an_empty_file_is_served_whole_whatever_is_asked
    ["bytes=0-", "bytes=-1", "bytes=5-10", nil].each do |header|
      assert_equal [0, 0, true], range(header, 0), header.inspect
    end
  end

  def test_a_single_response_is_capped
    total = MAX * 4
    assert_equal [0, MAX, true], range("bytes=0-", total)
    assert_equal [0, MAX, true], range("bytes=0-#{MAX * 2}", total)
    assert_equal [MAX * 2, MAX, true], range("bytes=-#{MAX * 2}", total)
    assert_equal [MAX, 10, true], range("bytes=#{MAX}-#{MAX + 9}", total)
    # Without a Range header the whole file is streamed, as a 200.
    assert_equal [0, total, true], range(nil, total)
  end
end

class TestGuiAppSession < Minitest::Test
  include GuiAppTest

  def test_session_payload_describes_the_folder_and_its_flags
    mkdir("sub")
    mkdir("evil#{GARBLING}")
    write("file.txt")
    data = json(get("/api/session"))

    assert_equal @dir, data["directory"]
    assert_equal File.dirname(@dir), data["parent"]
    assert_equal false, data["readOnly"]
    assert_equal false, data["dryRun"]
    assert_equal "general", data["mode"]
    assert_equal VERSION, data["version"]
    assert_equal "/", data["separator"]
    assert_equal true, data["exactPath"]
    # The other one, as it would be shown, is the name of another folder.
    assert_equal [{ "name" => "sub", "path" => path("sub") }], data["subdirectories"]
  end

  # The page can only send back what it was shown. Invalid bytes are shown as
  # "?", so such a folder would come back as the name of a look-alike — which
  # the program would then offer to create.
  def test_folders_whose_path_cannot_be_shown_as_it_is_are_not_offered
    not_on :windows, :mac, because: "names are always valid text there"
    odd = path("caf\xE9".b)
    FileUtils.mkdir_p(File.join(odd, "sub", "deeper"))
    assert_equal [], json(get("/api/session"))["subdirectories"]

    build_app(directory: File.join(odd, "sub"))
    data = json(get("/api/session"))
    assert_equal false, data["exactPath"]
    assert_nil data["parent"]
    assert_equal [], data["subdirectories"]
  end

  def test_session_payload_reports_read_only
    build_app(read_only: true)
    data = json(get("/api/session"))
    assert_equal true, data["readOnly"]
    assert_equal false, data["dryRun"]
  end

  def test_the_root_folder_has_no_parent
    build_app(directory: "/")
    assert_nil json(get("/api/session"))["parent"]
  end

  def test_quit_answers_first_and_stops_a_moment_later
    stopped = Queue.new
    build_app(on_quit: -> { stopped << Thread.current })

    result = json(post("/api/quit"))
    assert_equal "ok", result["status"]
    assert session.stopped?, "long-running work is told to give up at once"

    thread = stopped.pop(timeout: 5)
    refute_nil thread, "on_quit was never called"
    thread.join(5)
  end

  # Whatever goes wrong inside a handler, the page gets a generic answer and
  # the detail stays in the terminal.
  def test_an_internal_error_is_reported_without_its_detail
    session.define_singleton_method(:listing) { raise "secret detail" }
    response = nil
    _, err = capture_io { response = get("/api/files") }

    assert_equal 500, response.status
    assert_equal "error", json(response)["status"]
    refute_includes response.body, "secret detail"
    assert_includes err, "secret detail"
  end

  # The detail can quote a file name, and it is printed to a terminal.
  def test_the_detail_of_an_internal_error_is_escaped_for_the_terminal
    session.define_singleton_method(:listing) { raise "no such file: a\e]0;PWNED\a.txt" }
    _, err = capture_io { get("/api/files") }

    refute_includes err, "\e"
    assert_includes err, "a\\x1B]0;PWNED\\x07.txt"
  end
end

class TestGuiAppRecentFolders < Minitest::Test
  include GuiAppTest

  def recent
    json(get("/api/session"))["recentFolders"]
  end

  def copy_to(destination, extra = {})
    json(post("/api/copy", { "id" => id("report.txt"), "destination" => destination }.merge(extra)))
  end

  def setup
    super
    write("report.txt", "payload\n")
    @first = mkdir("first")
    @second = mkdir("second")
  end

  def test_none_are_offered_before_one_was_used
    assert_equal [], recent
  end

  def test_folders_used_are_in_the_answer_and_in_the_session_latest_first
    copy_to(@first)
    result = copy_to(@second)

    assert_equal [@second, @first], result["recentFolders"]
    assert_equal [@second, @first], recent
  end

  def test_a_folder_nothing_went_to_is_not_offered
    write("first/report.txt", "taken\n")
    assert_equal "conflict", copy_to(@first)["status"]
    assert_equal "missing", copy_to(path("new"))["status"]
    assert_equal "ok", copy_to(@dir)["status"]

    assert_equal [], recent
  end

  def test_they_outlast_a_change_of_folder_except_for_the_one_opened
    copy_to(@first)
    copy_to(@second)
    post("/api/folder", { "path" => @first })

    assert_equal [@second], recent
  end

  # The page sends a path back as it was shown, so one that had to be escaped
  # would come back as the name of another folder.
  def test_a_folder_whose_name_cannot_be_shown_as_it_is_is_not_offered
    odd = mkdir("evil#{GARBLING}")
    post("/api/copy", { "id" => id("report.txt"), "destination" => odd })
    assert_path_exists File.join(odd, "report.txt")

    assert_equal [], recent
  end
end

# The page moves or copies several files with one request for each, and counts
# what became of them from the answers.
class TestGuiAppSeveralFiles < Minitest::Test
  include GuiAppTest

  def transfer(operation, name, destination, extra = {})
    json(post("/api/#{operation}", { "id" => id(name), "destination" => destination }.merge(extra)))
  end

  def test_an_answer_says_whether_the_file_went_anywhere
    write("a.txt")
    write("b.txt")
    destination = mkdir("dest")

    assert_equal true, transfer("copy", "a.txt", destination)["transferred"]
    assert_equal true, transfer("move", "b.txt", destination)["transferred"]
  end

  def test_nothing_to_do_and_every_refusal_say_that_it_did_not
    write("a.txt")
    write("dest/a.txt", "taken\n")

    { @dir => "ok", path("dest") => "conflict", path("new") => "missing", path("a.txt") => "error" }.each do |to, status|
      result = transfer("move", "a.txt", to)
      assert_equal status, result["status"], to
      assert_equal false, result["transferred"], to
    end
    assert_path_exists path("a.txt")
  end

  def test_a_dry_run_says_what_would_have_gone
    build_app(dry_run: true)
    write("a.txt")
    result = transfer("move", "a.txt", mkdir("dest"))

    assert_equal true, result["transferred"]
    assert_path_exists path("a.txt")
  end

  # File.identical? follows links, so a link to the very file being moved
  # counted as the file being there already.
  def test_a_link_to_the_file_at_the_destination_is_refused
    write("a.txt")
    File.symlink(path("a.txt"), File.join(mkdir("dest"), "a.txt"))

    %w[copy move].each do |operation|
      result = transfer(operation, "a.txt", path("dest"))
      assert_equal "error", result["status"], operation
      assert_includes result["message"], "symbolic link"
    end
    assert_path_exists path("a.txt")
  end

  # The page sends the agreement to new folders until the first file is there.
  # Should the folder then go missing, that is a new question.
  def test_a_batch_into_a_new_folder_agrees_once_and_leaves_what_cannot_go
    %w[a.txt b.txt gone.txt taken.txt].each { |name| write(name, "#{name}\n") }
    ids = %w[a.txt b.txt gone.txt taken.txt].to_h { |name| [name, id(name)] }
    folder = path("new/2026")
    agreed = json(post("/api/move", { "id" => ids["a.txt"], "destination" => folder }))["folders"]
    File.unlink(path("gone.txt"))

    statuses = ids.map do |name, file|
      write("new/2026/taken.txt", "already here\n") if name == "taken.txt"
      result = json(post("/api/move", { "id" => file, "destination" => folder, "createFolders" => agreed }))
      agreed = [] if result["transferred"]
      result["status"]
    end

    assert_equal %w[ok ok error conflict], statuses
    assert_equal %w[a.txt b.txt taken.txt], Dir.children(folder).sort
    assert_equal "already here\n", File.read(File.join(folder, "taken.txt"))
    assert_equal "taken.txt\n", File.read(path("taken.txt"))
  end

  def test_a_dry_run_of_a_batch_into_a_new_folder_needs_no_second_agreement
    build_app(dry_run: true)
    %w[a.txt b.txt].each do |name|
      write(name)
      result = transfer("move", name, path("new"), "createFolders" => [path("new")])
      assert_equal "ok", result["status"], result["message"]
    end
    refute_path_exists path("new")
  end
end

# The page asks which files are worth reading, has their checksums computed one
# by one, and asks again for the groups that makes.
class TestGuiAppDuplicates < Minitest::Test
  include GuiAppTest

  def duplicates(generation = session.generation)
    json(get("/api/duplicates?generation=#{generation}"))
  end

  def names(list)
    by_id = json(get("/api/files"))["files"].to_h { |file| [file["id"], file["name"]] }
    list.map { |id| by_id.fetch(id) }
  end

  def check(*files)
    files.each { |name| assert_equal "ok", json(get("/api/hash?id=#{id(name)}"))["status"] }
  end

  def test_it_first_names_the_files_to_read
    write("a.txt", "same\n")
    write("b.txt", "same\n")
    write("other.txt", "of another size\n")
    result = duplicates

    assert_equal "ok", result["status"]
    assert_equal [["a.txt", 5], ["b.txt", 5]], result["pending"].map { |file| file.values_at("name", "size") }
    assert_equal %w[a.txt b.txt], names(result["pending"].map { |file| file["id"] })
    assert_empty result["groups"]
  end

  def test_and_then_the_groups
    write("a.txt", "same\n")
    write("b (1).txt", "same\n")
    write("c.txt", "diff\n")
    File.utime(0, 0, path("b (1).txt"))
    check("a.txt", "b (1).txt", "c.txt")
    result = duplicates

    assert_empty result["pending"]
    assert_equal([["b (1).txt", "a.txt"]], result["groups"].map { |group| names(group) })
  end

  def test_a_file_that_changed_since_has_to_be_read_again
    write("a.txt", "same\n")
    write("b.txt", "same\n")
    check("a.txt", "b.txt")
    File.binwrite(path("b.txt"), "else\n")
    # The clock of Windows is too coarse to tell this from the writing before.
    File.utime(Time.now, Time.now + 1, path("b.txt"))
    result = duplicates

    assert_empty result["groups"]
    assert_equal(%w[b.txt], result["pending"].map { |file| file["name"] })
  end

  def test_the_wrong_folder_is_stale
    write("a.txt")
    before = session.generation
    post("/api/folder", { "path" => mkdir("other") })
    response = get("/api/duplicates?generation=#{before}")

    assert_equal 409, response.status
    assert_equal true, json(response)["stale"]
  end

  def test_no_generation_is_stale_too
    assert_equal 409, get("/api/duplicates").status
  end

  def test_it_works_in_read_only_mode
    build_app(read_only: true)
    write("a.txt")
    write("b.txt")

    assert_equal 2, duplicates["pending"].size
  end

  def test_it_says_when_not_all_of_the_folder_was_looked_at
    3.times { |number| write("#{number}.txt") }

    assert_equal false, duplicates["truncated"]
    with_constant(Gui::Session, :MAX_ENTRIES, 2) { assert_equal true, duplicates["truncated"] }
  end

  def test_an_odd_name_reaches_the_page_as_safe_text
    2.times { |number| write("a#{GARBLING}#{number}.txt") }

    assert_equal(["a#{GARBLING_SHOWN}0.txt", "a#{GARBLING_SHOWN}1.txt"], duplicates["pending"].map { |file| file["name"] })
  end

  # Or a folder with more of them than are remembered would never be done.
  def test_a_full_memory_only_forgets_the_oldest_checksum
    %w[a.txt b.txt c.txt].each { |name| write(name, "same\n") }
    with_constant(Gui::Session, :MAX_CHECKSUMS, 2) { check("a.txt", "b.txt", "c.txt") }

    assert_equal([%w[b.txt c.txt]], duplicates["groups"].map { |group| names(group) })
  end

  def test_every_file_of_a_full_listing_can_be_remembered
    assert_operator Gui::Session::MAX_CHECKSUMS, :>=, Gui::Session::MAX_ENTRIES
  end

  # Reading a large file again for its new name alone could take minutes.
  def test_a_renamed_file_need_not_be_read_again
    %w[a.txt b.txt].each { |name| write(name, "same\n") }
    check("a.txt", "b.txt")
    post("/api/rename", { "id" => id("b.txt"), "name" => "new.txt" })
    result = duplicates

    assert_empty result["pending"]
    assert_equal([%w[a.txt new.txt]], result["groups"].map { |group| names(group) })
  end

  def test_a_file_that_was_never_read_is_not_known_by_its_new_name_either
    %w[a.txt b.txt].each { |name| write(name, "same\n") }
    check("a.txt")
    post("/api/rename", { "id" => id("b.txt"), "name" => "new.txt" })

    assert_equal(%w[new.txt], duplicates["pending"].map { |file| file["name"] })
  end

  def test_a_renamed_file_that_changed_meanwhile_has_to_be_read_again
    %w[a.txt b.txt].each { |name| write(name, "same\n") }
    check("a.txt", "b.txt")
    before = session.find(id("b.txt"))
    File.rename(path("b.txt"), path("new.txt"))
    File.binwrite(path("new.txt"), "else\n")
    File.utime(0, 0, path("new.txt"))
    session.renamed(before, path("new.txt"))

    assert_equal(%w[new.txt], duplicates["pending"].map { |file| file["name"] })
  end

  # Not every change shows in the size and the dates of a file.
  def test_a_search_from_scratch_trusts_nothing_it_remembers
    %w[a.txt b.txt].each { |name| write(name, "same\n") }
    check("a.txt", "b.txt")
    fresh = json(get("/api/duplicates?generation=#{session.generation}&fresh=1"))

    assert_equal(%w[a.txt b.txt], fresh["pending"].map { |file| file["name"] })
    assert_empty fresh["groups"]
    assert_equal 2, duplicates["pending"].size
  end

  # Moves a.txt to the folder "out", saying that +copies+ stay behind.
  def move_leaving(copies, destination: "out")
    json(post("/api/move", { "id" => id("a.txt"), "destination" => path(destination), "copies" => copies }))
  end

  def two_copies
    %w[a.txt b.txt].each { |name| write(name, "same\n") }
    FileUtils.mkdir_p(path("out"))
    check("a.txt", "b.txt")
  end

  def test_a_copy_can_be_moved_while_another_one_stays
    two_copies

    assert_equal "ok", move_leaving([id("b.txt")])["status"]
    assert_path_exists path("out/a.txt")
  end

  def test_a_copy_is_not_moved_once_the_one_to_stay_is_gone
    two_copies
    stays = id("b.txt")
    File.delete(path("b.txt"))

    assert_equal "alone", move_leaving([stays])["status"]
    assert_path_exists path("a.txt")
  end

  def test_a_copy_is_not_moved_once_the_one_to_stay_has_changed
    two_copies
    File.binwrite(path("b.txt"), "else\n")
    # The clock of Windows is too coarse to tell this from the writing before.
    File.utime(Time.now, Time.now + 1, path("b.txt"))

    assert_equal "alone", move_leaving([id("b.txt")])["status"]
    assert_path_exists path("a.txt")
  end

  def test_one_of_several_copies_that_stay_is_enough
    two_copies

    assert_equal "ok", move_leaving(["junk", 7, id("gone.txt"), id("b.txt")])["status"]
  end

  # It would keep the name, but it is the file itself and no copy of it.
  def test_another_name_of_the_same_file_does_not_count_as_a_copy
    write("a.txt", "same\n")
    File.link(path("a.txt"), path("b.txt"))
    FileUtils.mkdir_p(path("out"))
    check("a.txt", "b.txt")

    assert_equal "alone", move_leaving([id("b.txt")])["status"]
  end

  def test_a_file_is_no_copy_of_itself
    two_copies

    assert_equal "alone", move_leaving([id("a.txt")])["status"]
  end

  def test_a_file_that_was_not_read_is_not_known_to_be_a_copy
    two_copies
    json(get("/api/duplicates?generation=#{session.generation}&fresh=1"))

    assert_equal "alone", move_leaving([id("b.txt")])["status"]
  end

  def test_saying_that_no_copy_stays_moves_nothing
    two_copies

    assert_equal "alone", move_leaving([])["status"]
    assert_equal "alone", move_leaving("b.txt")["status"]
    assert_path_exists path("a.txt")
  end

  def test_nobody_is_asked_for_a_folder_when_nothing_would_be_moved_there
    two_copies

    assert_equal "alone", move_leaving([], destination: "new")["status"]
    refute_path_exists path("new")
  end

  # Whatever the program remembers of them, the bytes decide.
  def test_files_taken_for_copies_by_mistake_both_stay
    write("a.txt", "same\n")
    write("b.txt", "else\n")
    FileUtils.mkdir_p(path("out"))
    SafeFile.stub(:sha256, "5a" * 32) { check("a.txt", "b.txt") }
    assert_equal([%w[a.txt b.txt]], duplicates["groups"].map { |group| names(group) })

    assert_equal "alone", move_leaving([id("b.txt")])["status"]
    assert_path_exists path("a.txt")
    assert_empty duplicates["groups"], "they are not called copies again"
    assert_equal(%w[a.txt b.txt], duplicates["pending"].map { |file| file["name"] })
  end

  # Comparing large files takes a while.
  def while_they_are_compared(&meanwhile)
    compare = SafeFile.method(:same_content?)
    late = ->(*files, **options) { compare.call(*files, **options).tap(&meanwhile) }
    SafeFile.stub(:same_content?, late) { move_leaving([id("b.txt")])["status"] }
  end

  def test_a_copy_that_is_written_to_while_it_is_compared_does_not_count
    %w[a.txt b.txt].each do |name|
      two_copies
      assert_equal "alone", while_they_are_compared { write(name, "changed\n") }, name
    end
    assert_path_exists path("a.txt")
  end

  def test_a_copy_that_leaves_while_it_is_compared_does_not_stay
    two_copies
    assert_equal "alone", while_they_are_compared { File.delete(path("b.txt")) }

    two_copies
    other = session.find(id("b.txt"))
    left = Queue.new
    leaving = nil
    leaves = lambda do |_|
      started = Queue.new
      leaving = Thread.new { session.taking_away(other) { started.push(1) && left.pop } }
      started.pop
    end
    assert_equal "alone", while_they_are_compared(&leaves)
  ensure
    left&.push(1)
    leaving&.join
  end

  def test_a_comparison_ends_when_the_program_stops
    two_copies
    session.stop!

    assert_equal "alone", move_leaving([id("b.txt")])["status"]
    assert_path_exists path("a.txt")
  end

  def test_a_copy_that_cannot_be_read_does_not_count
    two_copies
    SafeFile.stub(:same_content?, ->(*, **) { raise IOError, "disk" }) do
      assert_equal "alone", move_leaving([id("b.txt")])["status"]
    end
  end

  # A large file on its way to another disk is still in the folder for a while.
  def test_a_copy_that_is_leaving_itself_does_not_stay
    two_copies
    session.taking_away(session.find(id("b.txt"))) do
      assert_equal "alone", move_leaving([id("b.txt")])["status"]
    end

    assert_equal "ok", move_leaving([id("b.txt")])["status"]
  end

  # A folder can be reached by several paths, through a link for example.
  def test_a_copy_that_is_leaving_does_not_stay_under_another_path_either
    two_copies
    other = mkdir("elsewhere")
    File.symlink(@dir, File.join(other, "link"))
    session.taking_away(session.find(id("b.txt"))) do
      session.change_directory(File.join(other, "link"))
      check("a.txt", "b.txt")

      assert_equal "alone", move_leaving([id("b.txt")])["status"]
    end
  end

  # Another program can save it anew in the meantime.
  def test_a_copy_that_is_leaving_does_not_stay_once_it_is_replaced_either
    two_copies
    session.taking_away(session.find(id("b.txt"))) do
      File.rename(write("new.txt", File.read(path("b.txt"))), path("b.txt"))
      check("a.txt", "b.txt")

      assert_equal "alone", move_leaving([id("b.txt")])["status"]
    end
    assert_equal "ok", move_leaving([id("b.txt")])["status"]
  end

  # As the one that a file has while Windows moves it to the Recycle Bin.
  def test_a_second_name_of_a_file_that_is_leaving_does_not_stay_either
    two_copies
    File.link(path("b.txt"), path("b.keep"))
    check("a.txt", "b.txt", "b.keep")
    session.taking_away(session.find(id("b.txt"))) do
      assert_equal "alone", move_leaving([id("b.keep")])["status"]
    end
  end

  # As from two tabs. Both may be refused, but never may both be moved.
  def test_two_copies_moved_at_once_do_not_rely_on_each_other
    two_copies
    left = Array.new(40) do
      [%w[a.txt b.txt], %w[b.txt a.txt]].map do |name, stays|
        body = { "id" => id(name), "destination" => path("out"), "copies" => [id(stays)] }
        Thread.new { post("/api/move", body) }
      end.each(&:join)
      names = %w[a.txt b.txt].select { |name| File.exist?(path(name)) }
      (%w[a.txt b.txt] - names).each { |name| File.rename(path("out/#{name}"), path(name)) }
      check("a.txt", "b.txt")
      names.size
    end

    refute_includes left, 0
  end

  # What is in the folder now outlives what was checked in an earlier one.
  def test_what_the_groups_rest_on_is_not_the_first_to_be_forgotten
    %w[a.txt b.txt].each { |name| write(name, "same\n") }
    write("old/z.txt")
    check("a.txt", "b.txt")
    with_constant(Gui::Session, :MAX_CHECKSUMS, 3) do
      session.change_directory(path("old"))
      check("z.txt")
      session.change_directory(@dir)
      duplicates
      write("c.txt", "same\n")
      check("c.txt")
    end

    assert_equal([%w[a.txt b.txt c.txt]], duplicates["groups"].map { |group| names(group) })
  end
end

class TestGuiAppTrash < Minitest::Test
  include GuiAppTest
  include TrashTest

  def trash(name)
    json(post("/api/trash", { "id" => id(name) }))
  end

  def test_the_file_goes_to_the_trash
    write("notes.txt", "keep me\n")
    result = trash("notes.txt")

    assert_equal "ok", result["status"], result["message"]
    assert_nil result["id"]
    assert_equal ["keep me\n"], trashed
    refute_path_exists path("notes.txt")
  end

  # Of several files, only what went out of the ordinary is told at the end.
  def test_the_page_can_tell_that_something_was_left_behind
    leaves = Module.new do
      def self.put(path)
        File.unlink(path)
        raise FileOrganizer::Trash::Incomplete, "a second name for it stayed"
      end
    end
    write("a.txt")
    write("b.txt")

    assert_equal [true, "ok"], Trash.stub(:system, leaves) { trash("a.txt") }.values_at("note", "status")
    assert_equal [false, "ok"], trash("b.txt").values_at("note", "status")
  end

  def trash_leaving(copies)
    json(post("/api/trash", { "id" => id("a.txt"), "copies" => copies }))
  end

  def test_an_extra_copy_only_goes_while_the_other_one_is_there
    %w[a.txt b.txt].each do |name|
      write(name, "same\n")
      get("/api/hash?id=#{id(name)}")
    end
    assert_equal "alone", trash_leaving([])["status"]
    assert_equal "alone", trash_leaving([id("gone.txt")])["status"]
    assert_path_exists path("a.txt")

    assert_equal "ok", trash_leaving([id("b.txt")])["status"]
    assert_equal ["b.txt"], Dir.children(@dir)
  end

  # Another tab can be moving a file to the Trash at that moment. Holds up the
  # one asked for here until the block is through.
  def while_it_waits_for_its_turn
    %w[a.txt b.txt].each do |name|
      write(name, "same\n")
      get("/api/hash?id=#{id(name)}")
    end
    stays = id("b.txt")
    compared = Queue.new
    compare = SafeFile.method(:same_content?)
    result = nil
    SafeFile.stub(:same_content?, ->(*files, **options) { compare.call(*files, **options).tap { compared << 1 } }) do
      moving = nil
      FileOrganizer::Trash.in_turn do
        moving = Thread.new { result = trash_leaving([stays]) }
        compared.pop
        sleep 0.1
        yield
      end
      moving.join
    end
    result["status"]
  end

  def test_an_extra_copy_stays_if_the_other_one_changes_while_it_waits_for_its_turn
    changes = [-> { File.unlink(path("b.txt")) }, -> { write("b.txt", "changed\n") }, -> { write("a.txt", "changed\n") }]
    changes.each do |change|
      assert_equal "alone", while_it_waits_for_its_turn(&change)
      assert_path_exists path("a.txt")
    end

    assert_equal "ok", while_it_waits_for_its_turn { nil }
    assert_equal ["b.txt"], Dir.children(@dir)
  end

  def test_two_copies_sent_to_the_trash_at_once_do_not_rely_on_each_other
    20.times do
      %w[a.txt b.txt].each do |name|
        write(name, "same\n")
        get("/api/hash?id=#{id(name)}")
      end
      [%w[a.txt b.txt], %w[b.txt a.txt]].map do |name, stays|
        body = { "id" => id(name), "copies" => [id(stays)] }
        Thread.new { post("/api/trash", body) }
      end.each(&:join)

      refute_empty Dir.children(@dir)
    end
  end

  # The page then offers to delete it for good, which is another request with
  # a confirmation of its own.
  def test_without_a_trash_the_file_stays_and_the_page_is_told
    file = write("notes.txt")
    result = without_a_trash { trash("notes.txt") }

    assert_equal "no_trash", result["status"]
    assert_equal id("notes.txt"), result["id"]
    assert_includes result["message"], "has no Trash"
    assert_path_exists file
  end

  def test_no_confirmation_turns_it_into_a_delete
    file = write("notes.txt")
    without_a_trash do
      assert_equal "no_trash", json(post("/api/trash", { "id" => id("notes.txt"), "confirm" => "yes" }))["status"]
    end
    assert_path_exists file
  end

  def test_dry_run_reports_and_moves_nothing
    build_app(dry_run: true)
    file = write("notes.txt")

    assert_includes trash("notes.txt")["message"], "[dry run] would move"
    assert_path_exists file
    assert_empty trashed
  end

  def test_writes_from_elsewhere_are_refused
    file = write("notes.txt")
    response = post("/api/trash", { "id" => id("notes.txt") }, headers: { "origin" => "http://evil.example" })

    assert_equal 403, response.status
    assert_path_exists file
  end

  def test_the_page_learns_what_the_trash_is_called_here
    assert_equal Trash.name, json(get("/api/session"))["trashName"]
  end
end
