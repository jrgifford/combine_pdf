require 'bundler/setup'
require 'minitest/autorun'
require 'combine_pdf'
require 'tempfile'

class CombinePDFSecurityLimitsTest < Minitest::Test
  def test_flate_decode_rejects_excessive_decompressed_size
    object = {
      Filter: :FlateDecode,
      Length: 17,
      raw_stream_content: Zlib::Deflate.deflate('A' * 64)
    }

    error = assert_raises(CombinePDF::ParsingError) do
      CombinePDF::PDFFilter.inflate_object(object, max_decompressed_bytes: 16)
    end

    assert_match 'Decompressed PDF stream exceeds 16 bytes', error.message
  end

  def test_parser_rejects_excessive_structure_nesting
    parser = CombinePDF::PDFParser.new('', max_parse_depth: 2)
    parser.instance_variable_set(:@scanner, StringScanner.new('[[[]]]'))

    error = assert_raises(CombinePDF::ParsingError) do
      parser.send(:_parse_)
    end

    assert_match 'PDF structure nesting exceeds 2 levels', error.message
  end

  def test_parser_limits_pdf_name_interning
    parser = CombinePDF::PDFParser.new('', max_pdf_name_bytes: 4)
    parser.instance_variable_set(:@scanner, StringScanner.new('/TooLong'))

    error = assert_raises(CombinePDF::ParsingError) do
      parser.send(:_parse_)
    end

    assert_match 'PDF name exceeds 4 bytes', error.message
  end

  def test_load_rejects_oversized_input_before_parsing
    Tempfile.create('combine_pdf_security') do |file|
      file.binmode
      file.write('x' * 8)
      file.close

      error = assert_raises(CombinePDF::ParsingError) do
        CombinePDF.load(file.path, max_input_bytes: 4)
      end

      assert_match 'PDF input exceeds 4 bytes', error.message
    end
  end

  def test_catalog_traversal_rejects_cycles
    parser = CombinePDF::PDFParser.new('')
    catalog = { Type: :Catalog }
    pages = { Type: :Pages }
    catalog[:Pages] = { is_reference_only: true, referenced_object: pages }
    pages[:Kids] = [{ is_reference_only: true, referenced_object: pages }]
    parser.instance_variable_set(:@root_object, Root: { referenced_object: catalog })
    parser.instance_variable_set(:@parsed, [catalog, pages])

    error = assert_raises(CombinePDF::ParsingError) do
      parser.send(:catalog_pages)
    end

    assert_match 'Circular PDF catalog/page tree reference detected', error.message
  end

  def test_sanitize_option_strips_active_pdf_content
    pdf = CombinePDF.parse(active_content_pdf, sanitize: true)

    refute_includes pdf.names.keys, :JavaScript
    refute_includes pdf.names.keys, :EmbeddedFiles
    assert_nil pdf.forms_data
    refute active_content_present?(pdf.objects)
  end

  def test_decrypt_failures_do_not_dump_internal_data
    root = {
      Encrypt: {
        Filter: :Unsupported,
        O: 'owner-secret',
        P: 0,
        R: 2,
        V: 1
      }
    }

    out, err = capture_io do
      assert_raises(CombinePDF::EncryptionError) do
        CombinePDF::PDFDecrypt.new([], root).decrypt
      end
    end

    assert_empty out
    assert_empty err
  end

  private

  def active_content_pdf
    <<~PDF
      %PDF-1.4
      1 0 obj
      << /Type /Catalog /Pages 2 0 R /OpenAction << /S /JavaScript /JS (app.alert\\(1\\)) >> /Names << /JavaScript << /Names [(x) << /S /JavaScript /JS (x) >>] >> /EmbeddedFiles << /Names [(f) <<>>] >> /Dests << /Names [(d) [3 0 R /Fit]] >> >> /AcroForm << /XFA (x) >> >>
      endobj
      2 0 obj
      << /Type /Pages /Kids [3 0 R] /Count 1 >>
      endobj
      3 0 obj
      << /Type /Page /Parent 2 0 R /MediaBox [0 0 10 10] /AA << /O << /S /JavaScript /JS (x) >> >> >>
      endobj
      trailer
      << /Root 1 0 R >>
      %%EOF
    PDF
  end

  def active_content_present?(object, visited = Set.new.compare_by_identity)
    return false unless object.is_a?(Hash) || object.is_a?(Array)
    return false if visited.include?(object)

    visited << object
    if object.is_a?(Array)
      object.any? { |item| active_content_present?(item, visited) }
    else
      return true if (object.keys & [:AA, :A, :OpenAction, :JS, :JavaScript, :Launch, :EmbeddedFiles]).any?
      return true if [:JavaScript, :Launch, :Rendition].include?(object[:S])

      object.values.any? { |value| active_content_present?(value, visited) }
    end
  end
end
