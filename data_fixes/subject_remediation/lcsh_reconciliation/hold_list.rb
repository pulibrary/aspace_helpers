# frozen_string_literal: true

require 'csv'

# Records a person has put on hold: the pipeline never writes, merges or converts them
# until they come off the list. Added 2026-10-09, when the only thing keeping a handful
# of pending genre_form -> topical retypes from being applied was a note in a text file.
#
# hold_list.csv, in the working folder:
#
#   uri,reason,added
#   /subjects/1337,genre_form -> topical pending a decision,2026-10-09
#
# Checked twice on purpose: plan_merges.rb leaves held records out of every plan, and
# each write script skips them as well, so a plan built before a record was held cannot
# slip past.
module HoldList
  PATH = File.join(__dir__, 'hold_list.csv')

  module_function

  # Set of held URIs; empty when there is no list.
  def uris(path = PATH)
    return Set.new unless File.exist?(path)

    CSV.read(path, headers: true, encoding: 'bom|utf-8').filter_map { |row| row['uri'].to_s.strip }
       .reject(&:empty?).to_set
  end
end
