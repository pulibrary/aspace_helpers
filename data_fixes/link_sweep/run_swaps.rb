require 'csv'
env, swaps, prefix = ARGV
stats = Hash.new(0)
problems = []
CSV.foreach(swaps, headers: true, encoding: "UTF-8").with_index(1) do |row, i|
  base = { "OLD" => row["old"], "NEW" => row["new"], "TRIAGE" => ENV["TRIAGE"] || "../../reports/link_sweep/links.csv", "STAGING" => env == "staging" ? "1" : "0" }
  write_log = "#{env}_write_log_#{prefix}_#{i}.csv"
  check_log = "#{env}_recheck_log_#{prefix}_#{i}.csv"
  system(base.merge("WRITE" => "1"), "bundle", "exec", "ruby", "replace_link.rb", write_log, out: File::NULL, err: File::NULL)
  system(base, "bundle", "exec", "ruby", "replace_link.rb", check_log, out: File::NULL, err: File::NULL)
  w = CSV.read(write_log, headers: true, encoding: "UTF-8")
  c = CSV.read(check_log, headers: true, encoding: "UTF-8")
  stats[:records] += w.count { _1["status"] == "replaced" }
  stats[:verified] += w.count { _1["status"] == "posted and verified" }
  stats[:links] += w.select { _1["status"] == "replaced" }.sum { _1["replacements"].to_i }
  problems << "#{row['old']}: #{w.map { _1['status'][0, 30] }.tally}" if w.any? { _1["status"].start_with?("FAILED", "not found") }
  problems << "#{row['old']}: recheck still finds it" if c.any? { _1["status"] != "not found in record" }
end
puts "#{env}: #{stats[:records]} records, #{stats[:links]} links, #{stats[:verified]} posted and verified"
problems.each { puts "  PROBLEM #{_1}" }
