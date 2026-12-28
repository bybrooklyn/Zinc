#!/usr/bin/env ruby
# frozen_string_literal: true

require_relative '../lib/members'
require_relative '../lib/invoice'

path, year = ARGV
abort 'usage: invoices.rb MEMBERS YEAR' unless path && year

invoices = Members.load(path)
                  .select { |m| m.invoiced?(Integer(year)) }
                  .sort_by(&:number)
                  .map { |m| Invoice.new(m) }
invoices.each { |i| puts i }
puts "all: #{Invoice.money(invoices.sum(&:total))}"
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
