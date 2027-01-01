# frozen_string_literal: true

require_relative 'fees'

class Invoice
  attr_reader :member, :lines

  def initialize(member)
    @member = member
    @lines = []
    fee = Fees.for(member)
    add(fee[:label], fee[:cents])
    add('student discount', -Fees.percent(fee[:cents], Fees::STUDENT_PERCENT)) if member.student
    add('locker', Fees::LOCKER) if member.locker
  end

  def add(label, cents)
    @lines << [label, cents]
  end

  def total
    @lines.sum { |_, cents| cents }
  end

  def self.money(cents)
    format('%s%d.%02d', cents.negative? ? '-' : '', *cents.abs.divmod(100))
  end

  def to_s
    rows = @lines + [['total', total]]
    "#{member.number} #{member.name}\n" + rows.map { |label, cents| format("  %-20s %9s\n", label, Invoice.money(cents)) }.join
  end
end
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
