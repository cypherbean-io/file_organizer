# frozen_string_literal: true

require_relative "helper"

class TestPhotoMetadata < Minitest::Test
  include OrganizerTest

  def png(width, height, depth: 8, color: 2)
    header = [width, height, depth, color, 0, 0, 0].pack("NNC5")
    "\x89PNG\r\n\x1A\n".b + [header.bytesize].pack("N") + "IHDR" + header +
      [0].pack("N") # CRC, not checked
  end

  def test_reads_png_dimensions_and_colour
    fields = Metadata::Photo.extract(write("a.png", png(1600, 1200)), :png)

    assert_equal "1600 × 1200 px", fields["Dimensions"]
    assert_equal "1.9 MP", fields["Megapixels"]
    assert_equal "8-bit RGB", fields["Color"]
  end

  def test_reads_gif_dimensions
    gif = "GIF89a".b + [4, 3].pack("vv") + "\x00\x00\x00\x3B".b
    assert_equal "4 × 3 px", Metadata::Photo.extract(write("a.gif", gif), :gif)["Dimensions"]
  end

  def test_reads_jpeg_dimensions_from_the_frame_header
    sof = "\xFF\xC0".b + [11].pack("n") + [8, 480, 640].pack("Cnn")
    jpeg = "\xFF\xD8".b + sof + "\xFF\xD9".b
    assert_equal "640 × 480 px", Metadata::Photo.extract(write("a.jpg", jpeg), :jpeg)["Dimensions"]
  end

  def test_truncated_files_yield_no_metadata_rather_than_raising
    assert_empty Metadata::Photo.extract(write("a.png", "\x89PNG".b), :png)
    assert_empty Metadata::Photo.extract(write("a.gif", "GIF8".b), :gif)
    assert_empty Metadata::Photo.extract(write("a.jpg", "\xFF\xD8".b), :jpeg)
  end

  # Regression: the marker scan used one read(2) per byte with no cap, so a
  # single large file with no further markers took tens of seconds.
  def test_a_jpeg_with_no_further_markers_is_not_scanned_to_the_end
    body = "\xFF\xD8\xFF\xE0".b + [16].pack("n") + ("A".b * 14) + ("A".b * (8 * 1024 * 1024))
    file = write("huge.jpg", body)

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    Metadata::Photo.extract(file, :jpeg)
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    assert_operator elapsed, :<, 2.0, "marker scan is not bounded"
  end

  def test_a_jpeg_that_is_all_fill_bytes_is_not_scanned_to_the_end
    file = write("fill.jpg", "\xFF\xD8".b + ("\xFF".b * (8 * 1024 * 1024)))

    started = Process.clock_gettime(Process::CLOCK_MONOTONIC)
    Metadata::Photo.extract(file, :jpeg)
    elapsed = Process.clock_gettime(Process::CLOCK_MONOTONIC) - started

    assert_operator elapsed, :<, 2.0, "fill-byte run is not bounded"
  end

  # The frame header, which is what gives a JPEG its dimensions.
  def frame_header(width, height)
    "\xFF\xC0".b + [11].pack("n") + [8, height, width].pack("Cnn") + ("\x00".b * 4)
  end

  def test_a_jpeg_frame_header_after_many_segments_is_found
    segments = ("\xFF\xE2".b + [6].pack("n") + "icc!") * 200
    file = write("a.jpg", "\xFF\xD8".b + segments + frame_header(640, 480))

    assert_equal "640 × 480 px", Metadata::Photo.extract(file, :jpeg)["Dimensions"]
  end

  # Regression: markers without a payload are two bytes each, and finding each
  # one cost a 16 KiB read, so a 1 MB file caused 8 GB of them.
  def test_a_jpeg_is_given_up_on_after_a_bounded_number_of_markers
    file = write("a.jpg", "\xFF\xD8".b + ("\xFF\xD0".b * 1_500) + frame_header(640, 480))

    assert_empty Metadata::Photo.extract(file, :jpeg)
  end

  # Each stretch of junk is within the limit; together they are past it.
  def test_the_hunt_for_jpeg_markers_is_bounded_per_file_not_per_marker
    junk = ("A".b * 400 * 1024) + "\xFF\xD0".b
    file = write("a.jpg", "\xFF\xD8".b + (junk * 3) + frame_header(640, 480))

    assert_empty Metadata::Photo.extract(file, :jpeg)
  end

  def test_svg_values_are_sanitized_before_display
    svg = %(<svg width="10\e[31m" height="20" viewBox="0 0 10 20"></svg>)
    fields = Metadata::Photo.extract(write("a.svg", svg), :svg)

    refute_includes fields["Declared size"], "\e"
    assert_equal "0 0 10 20", fields["View box"]
  end
end

class TestAudioMetadata < Minitest::Test
  include OrganizerTest

  def test_reads_wave_stream_details
    fmt = [1, 1, 8000, 16_000, 2, 16].pack("vvVVvv")
    data = "\x00".b * 16_000
    wav = "RIFF".b + [36 + data.bytesize].pack("V") + "WAVE" +
          "fmt " + [fmt.bytesize].pack("V") + fmt +
          "data" + [data.bytesize].pack("V") + data
    fields = Metadata::Audio.extract(write("a.wav", wav), :wav)

    assert_equal "PCM (uncompressed)", fields["Codec"]
    assert_equal 1, fields["Channels"]
    assert_equal "8000 Hz", fields["Sample rate"]
    assert_equal "16-bit", fields["Bit depth"]
    assert_equal "0:01", fields["Duration"]
  end

  # METADATA_BLOCK_HEADER: last-block flag and type in one byte, then the
  # payload size as a 24-bit big-endian integer.
  def flac_block(type, payload, last: false)
    size = payload.bytesize
    [last ? type | 0x80 : type, size >> 16, size & 0xFFFF].pack("Ccn") + payload
  end

  def test_reads_flac_streaminfo_and_vorbis_comments
    packed = (44_100 << 44) | ((2 - 1) << 41) | ((16 - 1) << 36) | 132_300
    streaminfo = ("\x00".b * 10) + [packed].pack("Q>") + ("\x00".b * 16)

    comment = "TITLE=Test Track"
    vorbis = [0].pack("V") + [1].pack("V") + [comment.bytesize].pack("V") + comment

    flac = "fLaC".b + flac_block(0, streaminfo) + flac_block(4, vorbis, last: true)

    fields = Metadata::Audio.extract(write("a.flac", flac), :flac)

    assert_equal "FLAC (lossless)", fields["Codec"]
    assert_equal "44100 Hz", fields["Sample rate"]
    assert_equal 2, fields["Channels"]
    assert_equal "0:03", fields["Duration"]
    assert_equal "Test Track", fields["Title"]
  end

  # The format allows one comment block; reading every one a file claims to
  # have meant up to 1 MiB of work for each.
  def test_only_the_first_flac_comment_block_is_read
    comments = %w[TITLE=First ARTIST=Second].map do |comment|
      [0].pack("V") + [1].pack("V") + [comment.bytesize].pack("V") + comment
    end
    flac = "fLaC".b + flac_block(4, comments[0]) + flac_block(4, comments[1], last: true)

    assert_equal({ "Title" => "First" }, Metadata::Audio.extract(write("a.flac", flac), :flac))
  end

  WAVE_FORMAT = "fmt ".b + [16].pack("V") + [1, 1, 8000, 16_000, 2, 16].pack("vvVVvv")
  AIFF_COMMON = "COMM".b + [18].pack("N") + [1, 8000, 16].pack("s>Ns>") + "\x40\x0B\xFA".b + ("\x00".b * 7)

  def test_wave_and_aiff_details_after_other_chunks_are_found
    odd = "xxxx\x03\x00\x00\x00abc\x00".b # an odd size is padded to an even one
    wav = "RIFF\x00\x00\x00\x00WAVE".b + (odd * 50) + WAVE_FORMAT
    aiff = "FORM\x00\x00\x00\x00AIFF".b + ("xxxx\x00\x00\x00\x03abc\x00".b * 50) + AIFF_COMMON

    assert_equal "8000 Hz", Metadata::Audio.extract(write("a.wav", wav), :wav)["Sample rate"]
    assert_equal "8000 Hz", Metadata::Audio.extract(write("a.aiff", aiff), :aiff)["Sample rate"]
  end

  # Regression: an empty chunk is eight bytes (a FLAC block, four), and the
  # loops had no limit but the size of the file, which a sparse file can
  # claim to be anything.
  def test_audio_files_are_given_up_on_after_a_bounded_number_of_chunks
    empty = "xxxx\x00\x00\x00\x00".b * 1_500
    wav = "RIFF\x00\x00\x00\x00WAVE".b + empty + WAVE_FORMAT
    aiff = "FORM\x00\x00\x00\x00AIFF".b + empty + AIFF_COMMON
    flac = "fLaC".b + (flac_block(1, "") * 1_500) + flac_block(6, "art", last: true)

    assert_empty Metadata::Audio.extract(write("a.wav", wav), :wav)
    assert_equal ["Codec"], Metadata::Audio.extract(write("a.aiff", aiff), :aiff).keys
    assert_empty Metadata::Audio.extract(write("a.flac", flac), :flac)
  end

  def test_finds_an_mpeg_frame_after_leading_junk
    frame = [0xFF, 0xFB, 0x90, 0x00].pack("C4")
    mp3 = ("\x00".b * 4096) + frame + ("\x00".b * 1024)
    fields = Metadata::Audio.extract(write("a.mp3", mp3), :mp3)

    assert_equal "MPEG-1 Layer III (MP3)", fields["Codec"]
    assert_equal "44100 Hz", fields["Sample rate"]
    assert_equal "128 kbps", fields["Bitrate"]
  end

  def test_corrupt_audio_yields_no_metadata_rather_than_raising
    assert_empty Metadata::Audio.extract(write("a.wav", "RIFF".b), :wav)
    assert_empty Metadata::Audio.extract(write("a.flac", "fLaC".b), :flac)
    assert_empty Metadata::Audio.extract(write("a.mp3", "\x00".b * 32), :mp3)
  end

  def test_id3_tag_text_is_sanitized_before_display
    body = "\x00".b + "Song\e[31mName"
    frame = "TIT2" + [body.bytesize].pack("N") + "\x00\x00".b + body
    tag = "ID3\x03\x00\x00".b + [0, 0, 0, frame.bytesize].pack("C4") + frame
    fields = Metadata::Audio.extract(write("a.mp3", tag + ("\x00".b * 64)), :mp3)

    assert_equal "Song\e[31mName", fields["Title"]
    refute_includes Console.safe(fields["Title"]), "\e"
  end
end

class TestExifParser < Minitest::Test
  include OrganizerTest

  # Little-endian TIFF header with one IFD holding a single ASCII tag.
  def tiff_with_make(value)
    padded = value + "\x00"
    entry = [0x010F, 2, padded.bytesize, 26].pack("vvVV")
    "II*\x00".b + [8].pack("V") + [1].pack("v") + entry + [0].pack("V") + padded
  end

  def test_reads_a_whitelisted_tag
    assert_equal "TestCam", Metadata::ExifParser.new(tiff_with_make("TestCam")).parse["Camera make"]
  end

  def test_rejects_data_that_is_not_tiff
    assert_empty Metadata::ExifParser.new("not tiff at all").parse
    assert_empty Metadata::ExifParser.new("").parse
  end

  EXIF_POINTER = 0x8769
  ISO = 0x8827

  # Little-endian TIFF data whose first directory points at the given EXIF
  # directories, each a list of [tag, type, count, value-or-offset] entries.
  # +tail+ follows the last one; the block, if any, is told where it starts.
  def tiff_with_exif(*directories, tail: "")
    offset = 8 + directory_size(directories.size)
    pointers = directories.map do |entries|
      [EXIF_POINTER, 4, 1, offset].tap { offset += directory_size(entries.size) }
    end
    "II*\x00".b + [8].pack("V") + directory(pointers) + directories.map { |entries| directory(entries) }.join + tail
  end

  def directory_size(entries)
    2 + (12 * entries) + 4
  end

  def directory(entries)
    [entries.size].pack("v") + entries.map { |entry| entry.pack("vvVV") }.join + [0].pack("V")
  end

  # Regression: 256 pointers, each to a directory of 256 large values, kept
  # the parser busy for many minutes over a 65 KB file.
  def test_only_the_first_exif_directory_is_followed
    taken = [[0x9209, 3, 1, 1]]
    data = tiff_with_exif(taken, [[ISO, 3, 1, 400]])

    assert_equal({ "Flash" => "fired" }, Metadata::ExifParser.new(data).parse)
  end

  # A directory may hold a tag once. Decoding every repeat of one that yields
  # nothing to show was a way to multiply the work.
  def test_a_repeated_tag_is_decoded_only_once
    blank = [ISO, 2, 1, 0]
    data = tiff_with_exif([blank, [ISO, 3, 1, 400]])

    assert_empty Metadata::ExifParser.new(data).parse
  end

  def test_a_tag_that_claims_thousands_of_values_is_ignored
    offset = 8 + directory_size(1) + directory_size(1)
    data = tiff_with_exif([[ISO, 1, 5_000, offset]], tail: "\x01".b * 5_000)

    assert_empty Metadata::ExifParser.new(data).parse
  end

  def test_an_offset_past_the_end_of_the_buffer_is_ignored
    entry = [0x010F, 2, 64, 100_000].pack("vvVV")
    data = "II*\x00".b + [8].pack("V") + [1].pack("v") + entry + [0].pack("V")
    assert_empty Metadata::ExifParser.new(data).parse
  end
end
