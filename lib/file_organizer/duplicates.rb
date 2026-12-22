# frozen_string_literal: true

module FileOrganizer
  # Finds the files of a folder that have the same content, and says which of
  # them to keep. Reads nothing itself: which files are worth reading comes
  # from +candidates+, and what they turned out to hold goes into +groups+.
  #
  # Left out are links, which hold no content of their own, empty files, and
  # further names of a file that is there already (hard links): removing any of
  # those would free nothing.
  module Duplicates
    module_function

    # Those of +files+ (FileInfo) that share their size with another one. No
    # other file can have a double, so no other needs to be read.
    def candidates(files)
      by_size(files).select { |same| same.size > 1 }.flatten
    end

    # The files with the same content, as a list of groups. The block gives a
    # file's checksum, or nil when it is not known; such a file is in no group.
    # The one to keep comes first in its group, and the group whose other
    # files take up the most space comes first of all.
    def groups(files)
      found = by_size(files).flat_map do |same|
        same.group_by { |file| yield(file) if same.size > 1 }.except(nil).values
      end
      found = found.select { |group| group.size > 1 }.map { |group| group.sort_by { |file| preference(file) } }
      found.sort_by { |group| [-wasted(group), *preference(group.first)] }
    end

    def by_size(files)
      full = files.select { |file| file.regular? && file.size.positive? }
      once = full.group_by { |file| file.inode || file.path }.values
      once.map { |names| names.min_by { |file| preference(file) } }.group_by(&:size).values
    end

    # Sorts the file to keep first: the oldest, and of the same age the one
    # with the shortest name, since "photo.jpg" is what "photo (1).jpg" and
    # "photo copy.jpg" were made from. In whole seconds, because a copy may
    # keep the date but lose the fraction, and would then seem the older one.
    def preference(file)
      [file.mtime.to_i, file.name.length, file.name.b]
    end

    def wasted(group)
      group.first.size * (group.size - 1)
    end
  end
end
