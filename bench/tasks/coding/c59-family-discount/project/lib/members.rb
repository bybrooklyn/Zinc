# frozen_string_literal: true

require 'json'
require 'date'

Member = Struct.new(:number, :name, :category, :student, :family, :joined, :left, :locker, keyword_init: true) do
  def invoiced?(year)
    left.nil? || left >= Date.new(year, 1, 1)
  end
end

module Members
  def self.load(path)
    JSON.parse(File.read(path, encoding: 'utf-8')).map do |row|
      Member.new(number: row['number'], name: row['name'], category: row['category'],
                 student: row['student'] == true, family: row['family'],
                 joined: Date.iso8601(row['joined']), left: row['left'] && Date.iso8601(row['left']),
                 locker: row['locker'] == true)
    end
  end

  # for the family letters (not used yet)
  def self.families(members)
    groups = Hash.new([])
    members.each { |m| groups[m.family] <<= m }
    groups
  end
end
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
