require "digest"
require "zlib"
require "time"

module DppValidator
  # Whether the publishers still serve what the checks are checked against
  # (CHECKED_AGAINST.json of the dpp-criteria checkout, see
  # CriteriaRepository#checked_against):
  #
  # - for the newest artifact set of each publication with an `archive` (such
  #   as the EU registry's Semantic Data Artifacts), the archive under its
  #   address;
  # - for every guidance document with a SHA-256, the document under its
  #   address.
  #
  # Each is requested once and its SHA-256 compared with the one in
  # dpp-criteria; the downloaded bytes are then discarded. If an archive
  # differs, the release versions are read from the manifest.json files in
  # it: a version above the checked one is a newer release. A document that
  # differs is a changed version (its version cannot be read from it).
  #
  # Findings go to `newer_releases` with the day they were first found; a
  # finding from the previous result keeps its day while the same bytes are
  # found, and stays while the address does not answer. An address that does
  # not answer (no response, a status other than 200, no content) or serves
  # something else (no readable ZIP archive, no PDF, such as a maintenance
  # page) is `unavailable` with the reason and is no finding. Nothing here fails the
  # run: findings and unavailable addresses are warnings.
  #
  # Within one UTC day and one dpp-criteria commit the previous result is
  # kept and nothing is requested again: one request per address and day.
  class Publications
    def initialize(checked_against:, client:, previous: nil, now: Time.now.utc)
      @checked = checked_against || {}
      @client = client
      @previous = previous
      @now = now.utc
    end

    # The result (see README "Publications result").
    def run
      return @previous.merge("reused_at" => @now.iso8601) if same_day?

      publications = items.map { |item| check(item) }
      {
        "checked_at" => @now.iso8601,
        "dpp_criteria" => { "commit" => commit },
        "publications" => publications,
        "newer_releases" => findings(publications)
      }
    end

    # Lines for the log of the run (GitHub Actions warnings).
    def self.warnings(result)
      found = Array(result["newer_releases"]).map { |f| "::warning::#{f['text']} (found #{f['found']}): #{f['page'] || f['url']}" }
      unavailable = Array(result["publications"]).select { |p| p["status"] == "unavailable" }
                                                 .map { |p| "::warning::#{p['name']} #{p['version']} could not be checked: #{p['reason']}" }
      found + unavailable
    end

    # Release versions in the manifest.json files of a ZIP archive.
    def self.release_versions(zip)
      Zip.entries(zip).select { |name, _| name.end_with?("/manifest.json") || name == "manifest.json" }
         .filter_map { |_, data| JSON.parse(data)["releaseVersion"] rescue nil }.uniq
    end

    private

    def commit = @checked.dig("criteria", "commit")

    def same_day?
      @previous && @previous["checked_at"].to_s[0, 10] == @now.iso8601[0, 10] &&
        @previous.dig("dpp_criteria", "commit") == commit
    end

    def items
      artifacts = Array(@checked["artifacts"]).group_by { |a| [a["publisher"], a["name"]] }.filter_map do |_, sets|
        newest = sets.first
        next unless newest["archive"]

        { "kind" => "artifacts", "id" => newest["id"], "name" => newest["name"], "publisher" => newest["publisher"],
          "version" => newest["version"], "page" => newest["page"], "url" => newest.dig("archive", "url"),
          "expected_sha256" => newest.dig("archive", "sha256") }
      end
      guidance = Array(@checked["guidance"]).select { |g| g["sha256"] && g["url"] }.map do |g|
        { "kind" => "guidance", "id" => g["id"] || g["url"], "name" => g["label"], "version" => g["version"],
          "page" => g["page"], "url" => g["url"], "expected_sha256" => g["sha256"] }
      end
      (artifacts + guidance).map(&:compact)
    end

    def check(item)
      response = @client.request(item["url"], headers: { "Accept" => "*/*" })
      reason = unavailable_reason(response)
      return item.merge("status" => "unavailable", "reason" => reason) if reason

      sha = Digest::SHA256.hexdigest(response.body)
      return item.merge("status" => "unchanged", "sha256" => sha) if sha == item["expected_sha256"]

      result = item.merge("status" => "changed", "sha256" => sha)
      unless item["kind"] == "artifacts"
        return result if response.body.b.start_with?("%PDF-")

        return item.merge("status" => "unavailable", "reason" => "the content is no PDF")
      end

      versions = self.class.release_versions(response.body).select { |v| Gem::Version.correct?(v) }
      newer = versions.select { |v| newer?(v, item["version"]) }.max_by { |v| Gem::Version.new(v) }
      result.merge("releases" => versions.sort_by { |v| Gem::Version.new(v) }, "newer_version" => newer).compact
    rescue Zip::Error => e
      item.merge("status" => "unavailable", "reason" => "the content is no readable ZIP archive (#{e.message})")
    end

    def unavailable_reason(response)
      return "no response (#{response.error})" unless response.status?
      return "the response was cut off (#{response.error})" unless response.complete?
      return "HTTP #{response.status}" unless response.status == 200
      return "HTTP 200 without content" if response.body.to_s.empty?

      nil
    end

    def newer?(version, than) = Gem::Version.new(version) > Gem::Version.new(than)

    def findings(publications)
      before = Array(@previous&.dig("newer_releases")).to_h { |f| [f["id"], f] }
      publications.filter_map do |p|
        old = before[p["id"]]
        case p["status"]
        when "unavailable" then old
        when "changed"
          found = old && old["sha256"] == p["sha256"] ? old["found"] : @now.iso8601[0, 10]
          { "kind" => p["kind"], "id" => p["id"], "name" => p["name"], "checked_version" => p["version"],
            "newer_version" => p["newer_version"], "text" => text(p), "page" => p["page"], "url" => p["url"],
            "sha256" => p["sha256"], "found" => found }.compact
        end
      end
    end

    def text(p)
      if p["newer_version"] then "a newer release (#{p['newer_version']}) was published"
      elsif p["kind"] == "artifacts" then "the published archive changed"
      else "a newer version may have been published"
      end
    end

    # Reads the entries of a ZIP archive (stored or deflated, no ZIP64), with
    # the standard library only.
    module Zip
      class Error < StandardError; end

      def self.entries(data)
        data = data.b
        eocd = data.rindex([0x06054b50].pack("V")) or raise Error, "no end of central directory"
        count, size, offset = data.byteslice(eocd + 10, 10).unpack("vVV")
        raise Error, "central directory out of range" if offset + size > data.bytesize

        pos = offset
        Array.new(count) do
          raise Error, "bad central directory entry" unless data.byteslice(pos, 4).unpack1("V") == 0x02014b50

          method, = data.byteslice(pos + 10, 2).unpack("v")
          csize, = data.byteslice(pos + 20, 4).unpack("V")
          name_len, extra_len, comment_len = data.byteslice(pos + 28, 6).unpack("vvv")
          local, = data.byteslice(pos + 42, 4).unpack("V")
          name = data.byteslice(pos + 46, name_len).force_encoding("UTF-8")
          pos += 46 + name_len + extra_len + comment_len
          [name, content(data, local, method, csize)]
        end
      rescue NoMethodError, TypeError, ArgumentError => e
        raise Error, "damaged archive (#{e.class})"
      end

      def self.content(data, local, method, csize)
        raise Error, "bad local header" unless data.byteslice(local, 4).unpack1("V") == 0x04034b50

        name_len, extra_len = data.byteslice(local + 26, 4).unpack("vv")
        raw = data.byteslice(local + 30 + name_len + extra_len, csize)
        case method
        when 0 then raw
        when 8 then Zlib::Inflate.new(-Zlib::MAX_WBITS).inflate(raw)
        else raise Error, "compression method #{method} not supported"
        end
      rescue Zlib::Error => e
        raise Error, e.message
      end
    end
  end
end
