# frozen_string_literal: true

require_relative '../lib/members'
require_relative '../lib/invoice'

def check(what, got, want)
  abort "FAIL #{what}: #{got.inspect}, wanted #{want.inspect}" unless got == want
end

student = Member.new(number: 'T1', name: 'T', category: 'adult', student: true, family: nil,
                     joined: Date.new(2020, 1, 1), left: nil, locker: true)
check('student with locker', Invoice.new(student).total, 12_125 - 1_213 + 1_500)
check('money', Invoice.money(-1205), '-12.05')
puts 'ok'
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
