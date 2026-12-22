require 'csv'
require 'yaml'
rows = CSV.read(ARGV[0], headers: true)
groups = %w[publicpolicy:MC univarchives:AC mss:C mss:TC mss:WC mss:other rarebooks:TC rarebooks:RBD rarebooks:RCPXR lae:LAE eng:ENG ga:other cotsen:COTSEN sppe:SPA]
abbr = groups.map { |g| g.sub('publicpolicy', 'pp').sub('univarchives', 'ua').sub('rarebooks', 'rb').sub(':other', ':oth').sub('cotsen:COTSEN', 'cotsen')[0, 9] }
puts 'metric'.ljust(44) + abbr.map { |a| a.rjust(9) }.join
pick = lambda do |scope, stat, metric, value = nil|
  line = "#{metric}#{"=#{value}" if value}"[0, 43].ljust(44)
  line + groups.map { |g|
    r = rows.find { |x| x['group']==g && x['scope']==scope && x['stat']==stat && x['metric']==metric && (value.nil? || x['value']==value) }
    (r ? r['percent'] : '·').to_s.rjust(9)
  }.join
end
specs = YAML.safe_load_file(ARGV[1])
specs.each { |s| puts(s.is_a?(String) ? "-- #{s}" : pick.call(*s)) }
