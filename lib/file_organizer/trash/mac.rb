# frozen_string_literal: true

module FileOrganizer
  module Trash
    # macOS: asks the system itself (NSFileManager) through osascript, which
    # comes with every Mac. That does not control the Finder, and so needs no
    # permission to.
    module Mac
      PROGRAM = "/usr/bin/osascript"

      # Cocoa's code for "not supported": the disk has no Trash.
      NO_TRASH = 3328

      # Told that the path is no folder, the system does not look at what is
      # there, and so does not follow a link.
      SCRIPT = <<~'JAVASCRIPT'
        ObjC.import("Foundation");
        function run() {
          const input = $.NSFileHandle.fileHandleWithStandardInput.readDataToEndOfFile;
          const path = $.NSString.alloc.initWithDataEncoding(input, $.NSUTF8StringEncoding);
          const url = $.NSURL.fileURLWithPathIsDirectory(path, false);
          const location = $();
          const error = $();
          if ($.NSFileManager.defaultManager.trashItemAtURLResultingItemURLError(url, location, error)) {
            return JSON.stringify({ location: ObjC.unwrap(location.path) });
          }
          return JSON.stringify({
            domain: ObjC.unwrap(error.domain),
            code: Number(error.code),
            message: ObjC.unwrap(error.localizedDescription),
          });
        }
      JAVASCRIPT

      module_function

      def put(path)
        path = File.expand_path(path)
        raise Unavailable, "it is in the Trash already" if path.match?(%r{/\.Trash(es/\d+)?/})

        answer = SystemProgram.new(PROGRAM, "-l", "JavaScript", "-e", SCRIPT).ask(path)
        return answer["location"] if answer["location"]
        raise Unavailable, "the disk it is on has no Trash" if no_trash?(answer)

        raise Failed, answer["message"] || "the system gave no reason"
      end

      def no_trash?(answer)
        answer["domain"] == "NSCocoaErrorDomain" && answer["code"] == NO_TRASH
      end
    end
  end
end
