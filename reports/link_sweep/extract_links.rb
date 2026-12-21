require 'csv'

input = ARGV[0] || "link_candidates.csv"
out = ARGV[1] || "links.csv"

HREF = /(?:xlink:)?href=\\?["']([^"'\\]+)/
BARE_URL = %r{(?<![/\w.])((?:https?://|www\.)[^\s"'<>\\]+)}

def classify(url)
  case url
  when %r{\Ahttps?://}i then "absolute"
  when /\Amailto:/i then "mailto"
  when /\A#/ then "anchor"
  when /\Awww\./i then "relative_no_scheme"
  when /\A[a-z][a-z0-9+.-]*:/i then "other_scheme"
  else "relative"
  end
end

def extract(field, content)
  return [content.strip] unless field.start_with?("note.")

  urls = (content.scan(HREF).flatten + content.scan(BARE_URL).flatten).map { |url| url.strip.sub(/[.,;:)\]]+\z/, "") }.uniq
  urls.reject { |url| url.match?(/\Awww\./i) && urls.any? { |other| other.match?(%r{\Ahttps?://#{Regexp.escape(url)}/?\z}i) } }
end

count = 0
CSV.open(out, "w", write_headers: true,
         headers: %w[url kind record_type record_uri repo_id field]) do |row|
  CSV.foreach(input, headers: true, encoding: "UTF-8") do |candidate|
    next if candidate["content"].nil?

    extract(candidate["field"], candidate["content"]).each do |url|
      row << [url, classify(url), candidate["record_type"], candidate["record_uri"], candidate["repo_id"], candidate["field"]]
      count += 1
    end
  end
end

puts "#{count} links written to #{out}"
