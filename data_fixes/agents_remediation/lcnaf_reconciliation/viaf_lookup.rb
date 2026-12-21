# frozen_string_literal: true

module ViafLookup
  BASE = 'https://viaf.org/viaf/'

  module_function

  def viaf_id(value)
    text = value.to_s.strip
    return nil if text.empty? || text.include?('search?')

    m = text.match(%r{viaf\.org/(?:[a-z]{2}/)?(?:viaf/)?(\d+)}) || text.match(/\A(\d+)\z/)
    m && m[1]
  end

  def canonical(id) = id && "#{BASE}#{id}"
end
