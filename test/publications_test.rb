require_relative "test_helper"
require "digest"

# Publications: whether the publishers still serve what the checks are
# checked against, with archives and a document served by a test server.
class PublicationsTest < ValidatorTestCase
  FIXTURES = File.expand_path("fixtures", __dir__)
  DOCUMENT = "%PDF-1.7 example guidance, version 5\n".b

  def archive(version) = File.binread(File.join(FIXTURES, "archive-#{version}.zip"))

  def checked(base, archive_sha: Digest::SHA256.hexdigest(archive("2.0.0")), document_sha: Digest::SHA256.hexdigest(DOCUMENT))
    {
      "criteria" => { "commit" => "a" * 40 },
      "artifacts" => [
        { "id" => "set-2.0.0", "name" => "Semantic Data Artifacts", "publisher" => "Publisher", "version" => "2.0.0",
          "page" => "https://example.org/resources", "archive" => { "url" => base.url("/archive.zip"), "sha256" => archive_sha } },
        { "id" => "set-1.0.0", "name" => "Semantic Data Artifacts", "publisher" => "Publisher", "version" => "1.0.0" }
      ],
      "guidance" => [{ "regime" => "BATT", "label" => "Battery passport data points", "source" => "Guidance, version 5",
                       "url" => base.url("/guidance.pdf"), "id" => "guidance-batt", "version" => "5",
                       "page" => "https://example.org/resources", "sha256" => document_sha }]
    }
  end

  def serve(zip: archive("2.0.0"), document: DOCUMENT)
    server do |req|
      case req.path
      when "/archive.zip" then zip.is_a?(Array) ? zip : [200, { "Content-Type" => "application/zip" }, zip]
      when "/guidance.pdf" then document.is_a?(Array) ? document : [200, { "Content-Type" => "application/pdf" }, document]
      else [404, {}, ""]
      end
    end
  end

  def run_with(base, previous: nil, now: NOW, **sha)
    DppValidator::Publications.new(checked_against: checked(base, **sha), client: DppValidator::Transport::Client.new(config(read_timeout: 5)),
                                   previous: previous, now: now).run
  end

  test "the same archive and document give no finding, and only the newest artifact set is requested" do
    base = serve
    result = run_with(base)
    assert_equal [%w[set-2.0.0 unchanged], %w[guidance-batt unchanged]], result["publications"].map { |p| p.values_at("id", "status") }
    assert_empty result["newer_releases"]
    assert_equal 2, base.received.size
    assert_empty DppValidator::Publications.warnings(result)
  end

  test "an archive with a newer release is a finding with the day and the page" do
    base = serve(zip: archive("2.1.0"))
    result = run_with(base)
    p = result["publications"].first
    assert_equal "changed", p["status"]
    assert_equal %w[2.0.0 2.1.0], p["releases"]
    assert_equal "2.1.0", p["newer_version"]
    f = result["newer_releases"].first
    assert_equal({ "kind" => "artifacts", "id" => "set-2.0.0", "checked_version" => "2.0.0", "newer_version" => "2.1.0",
                   "text" => "a newer release (2.1.0) was published", "found" => "2026-09-28" },
                 f.slice("kind", "id", "checked_version", "newer_version", "text", "found"))
    assert_equal "https://example.org/resources", f["page"]
    assert_equal ["::warning::a newer release (2.1.0) was published (found 2026-09-28): https://example.org/resources"],
                 DppValidator::Publications.warnings(result)
  end

  test "a wrong checksum in dpp-criteria shows a changed archive, the right one removes it" do
    base = serve
    wrong = run_with(base, archive_sha: "0" * 64)
    assert_equal ["the published archive changed"], wrong["newer_releases"].map { |f| f["text"] }
    right = run_with(base, previous: wrong, now: NOW + 86_400)
    assert_empty right["newer_releases"]
  end

  test "a changed document is a possible newer version" do
    base = serve(document: "%PDF-1.7 example guidance, version 6\n")
    result = run_with(base)
    assert_equal [["guidance-batt", "a newer version may have been published"]],
                 result["newer_releases"].map { |f| [f["id"], f["text"]] }
  end

  test "a finding keeps the day it was first found while the same bytes are served" do
    base = serve(zip: archive("2.1.0"))
    first = run_with(base)
    later = run_with(base, previous: first, now: NOW + 3 * 86_400)
    assert_equal "2026-09-28", later["newer_releases"].first["found"]
  end

  test "an address that does not answer is unavailable, no finding, and a finding stays" do
    base = serve(zip: [403, {}, "forbidden"], document: [202, {}, ""])
    result = run_with(base)
    assert_equal [["unavailable", "HTTP 403"], ["unavailable", "HTTP 202"]], result["publications"].map { |p| p.values_at("status", "reason") }
    assert_empty result["newer_releases"]
    assert_equal 2, DppValidator::Publications.warnings(result).size
    found = run_with(serve(zip: archive("2.1.0")))
    kept = run_with(base, previous: found, now: NOW + 86_400)
    assert_equal ["2026-09-28"], kept["newer_releases"].map { |f| f["found"] }
  end

  test "an empty answer with 200 is unavailable" do
    result = run_with(serve(zip: [200, {}, ""]))
    assert_equal "HTTP 200 without content", result["publications"].first["reason"]
  end

  test "content that is no ZIP archive or no PDF is unavailable, no finding" do
    page = [200, { "Content-Type" => "text/html" }, "<html>maintenance</html>"]
    result = run_with(serve(zip: page, document: page))
    assert_equal %w[unavailable unavailable], result["publications"].map { |p| p["status"] }
    assert_match(/no readable ZIP archive/, result["publications"].first["reason"])
    assert_equal "the content is no PDF", result["publications"].last["reason"]
    assert_empty result["newer_releases"]
  end

  test "a damaged archive never raises anything but Zip::Error" do
    zip = archive("2.1.0")
    (0...zip.bytesize).each do |i|
      [zip.byteslice(0, i), zip.dup.tap { |z| z.setbyte(i, z.getbyte(i) ^ 0xff) }].each do |data|
        DppValidator::Publications.release_versions(data)
      rescue DppValidator::Publications::Zip::Error
        nil
      end
    end
    assert true
  end

  test "within the same day and dpp-criteria commit nothing is requested again" do
    base = serve
    first = run_with(base)
    base.received
    again = run_with(base, previous: first, now: NOW + 3600)
    assert_empty base.received
    assert_equal first["publications"], again["publications"]
    assert again["reused_at"]
  end

  test "release versions are read from the manifests of a ZIP archive" do
    assert_equal %w[2.1.0 2.0.0], DppValidator::Publications.release_versions(archive("2.1.0"))
    assert_raises(DppValidator::Publications::Zip::Error) { DppValidator::Publications::Zip.entries("not a zip") }
  end
end
