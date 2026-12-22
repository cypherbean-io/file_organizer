# frozen_string_literal: true

require_relative "helper"

class TestTypeDetector < Minitest::Test
  include OrganizerTest

  def detect(name, content)
    TypeDetector.detect(write(name, content))
  end

  def test_identifies_formats_by_content_not_extension
    assert_equal :png, detect("anything.mp3", "\x89PNG\r\n\x1A\n".b).format
    assert_equal :jpeg, detect("anything.txt", "\xFF\xD8\xFF\xE0".b).format
    assert_equal :gif, detect("a.bin", "GIF89a\x04\x00\x03\x00".b).format
    assert_equal :pdf, detect("a.bin", "%PDF-1.7\n").format
    assert_equal :elf, detect("a.bin", "\x7FELF\x02\x01\x01\x00".b).format
    assert_equal :flac, detect("a.bin", "fLaC\x00\x00\x00\x22".b).format
  end

  def test_categorizes_executables_separately
    assert_equal :executable, detect("a.bin", "\x7FELF\x02\x01\x01\x00".b).category
    assert_equal :executable, detect("a.txt", "#!/bin/sh\necho hi\n").category
  end

  def test_identifies_text_shapes
    assert_equal :text, detect("a.bin", "just some words\n").format
    assert_equal :json, detect("a.bin", %({"key": "value"})).format
    assert_equal :xml, detect("a.bin", "<?xml version=\"1.0\"?><root/>").format
    assert_equal :svg, detect("a.bin", "<svg xmlns=\"http://www.w3.org/2000/svg\"></svg>").format
  end

  LE_MARK = "\xFF\xFE".b
  BE_MARK = "\xFE\xFF".b

  # The little-endian mark is also how an MPEG audio frame may begin.
  def test_text_with_a_utf16_byte_order_mark_is_text
    text = "Grüße, 世界 😀\r\nsecond line\r\n"
    { LE_MARK => "UTF-16LE", BE_MARK => "UTF-16BE" }.each do |mark, encoding|
      detection = detect("a.mp3", mark + text.encode(encoding).b)
      assert_equal :text, detection.format, encoding
      assert_equal "Plain text (UTF-16)", detection.description
      assert_predicate detection, :textual?
    end
    assert TypeDetector.extension_mismatch?(path("a.mp3"), TypeDetector.detect(path("a.mp3")))
  end

  # The header read stops at a fixed length, in the middle of a character if
  # need be.
  def test_utf16_text_cut_inside_a_character_is_still_text
    text = "a" + "😀" * TypeDetector::HEADER_BYTES
    assert_equal :text, detect("a.txt", LE_MARK + text.encode("UTF-16LE").b).format
    assert_equal :text, detect("b.txt", LE_MARK + "odd".encode("UTF-16LE").b + "x").format
  end

  def test_audio_that_begins_like_a_utf16_mark_is_still_audio
    silence = "\xFF\xFE\x90\x00".b + ("\x00".b * 400)
    not_utf16 = "\xFF\xFE\x90\x00".b + ("\x00\xDC".b * 200)

    assert_equal :mp3, detect("a.bin", silence).format
    assert_equal :mp3, detect("b.bin", not_utf16).format
  end

  # "BM", four fields of the file header, then the size of the next header.
  def bmp(header_size)
    "BM".b + [70, 0, 54, header_size, 5, 4, 1, 24].pack("VVVVl<l<vv") + ("\x00".b * 24)
  end

  def test_a_bitmap_is_recognised_by_its_header
    [12, 40, 108, 124].each { |size| assert_equal :bmp, detect("a.bin", bmp(size)).format, size }
    refute_equal :bmp, detect("a.bin", bmp(41)).format
  end

  def test_text_beginning_with_bm_is_text
    assert_equal :text, detect("a.txt", "BMW and Mercedes, compared at some length\n").format
    assert_equal :json, detect("a.bin", %({"BM": "is in the middle of this one"})).format
  end

  def test_reports_empty_files
    assert_equal :empty, detect("a.bin", "").format
  end

  def test_a_script_shebang_is_shown_sanitized
    detection = detect("a.sh", "#!/bin/sh\e[31m\necho hi\n")
    refute_includes detection.description, "\e"
    assert_includes detection.description, "\\x1B"
  end

  def test_flags_an_extension_that_disagrees_with_the_content
    file = write("sneaky.mp3", "\x89PNG\r\n\x1A\n".b)
    assert TypeDetector.extension_mismatch?(file, TypeDetector.detect(file))
  end

  def test_accepts_a_matching_extension
    file = write("real.png", "\x89PNG\r\n\x1A\n".b)
    refute TypeDetector.extension_mismatch?(file, TypeDetector.detect(file))
  end

  def test_does_not_flag_extensions_that_share_a_format_family
    file = write("sound.ogg", "OggS\x00\x02OpusHead".b)
    refute TypeDetector.extension_mismatch?(file, TypeDetector.detect(file))
  end

  def test_does_not_follow_a_symlink_when_reading_the_header
    File.symlink(write("real.txt", "content\n"), path("link"))
    assert_nil TypeDetector.read_header(path("link"))
  end
end
