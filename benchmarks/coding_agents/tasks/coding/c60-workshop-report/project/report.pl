#!/usr/bin/perl
# usage report for the machines. started small...
use strict;
use warnings;
use Time::Local qw(timegm);

my ($month, $cardfile, $tariffile, @logs) = @ARGV;
die "usage: report.pl YYYY-MM cards.csv tariffs.csv LOG...\n" unless @logs;

my @cards;
open my $c, '<', $cardfile or die "$cardfile: $!\n";
while (my $line = <$c>) {
    chomp $line;
    push @cards, $line if $. > 1;
}
close $c;

my %rate;
open my $t, '<', $tariffile or die "$tariffile: $!\n";
while (<$t>) {
    chomp;
    my ($machine, $cents) = split /,/;
    $rate{$machine} = $cents if $. > 1;
}
close $t;

sub member_for {
    my ($card, $day) = @_;
    my $who;
    for my $row (@cards) {
        if ($row =~ /^\Q$card\E,([^,]*),(\S+)$/ && $2 le $day) {
            $who = $1;
        }
    }
    return defined $who ? $who : "unknown card $card";
}

sub seconds {
    my ($y, $mo, $d, $h, $mi, $s) = split /[-T:]/, shift;
    return timegm($s, $mi, $h, $d, $mo - 1, $y);
}

my @events;
for my $file (@logs) {
    open my $f, '<', $file or die "$file: $!\n";
    while (my $line = <$f>) {
        if ($line =~ /^(\S+) (START|STOP) card=(\w+) machine=(\w+)\s*$/) {
            @events = (@events, { at => $1, what => $2, card => $3, machine => $4 });
        }
    }
    close $f;
}

my (%sessions, %minutes, %cost, @members);
for my $i (0 .. $#events) {
    my $stop = $events[$i];
    next unless $stop->{what} eq 'STOP';

    # the last start on this machine with this card that is not used up yet
    my $start;
    for my $j (0 .. $i - 1) {
        my $e = $events[$j];
        $start = $e
            if $e->{what} eq 'START' && !$e->{used}
            && $e->{card} eq $stop->{card} && $e->{machine} eq $stop->{machine};
    }
    next unless $start;
    $start->{used} = 1;
    next unless substr($start->{at}, 0, 7) eq $month;

    my $who = member_for($start->{card}, substr($start->{at}, 0, 10));
    my $mins = int((seconds($stop->{at}) - seconds($start->{at}) + 59) / 60);
    push @members, $who unless grep { $_ eq $who } @members;
    $sessions{$who}{$start->{machine}}++;
    $minutes{$who}{$start->{machine}} += $mins;
    $cost{$who} += $mins * $rate{$start->{machine}};
}

print "USAGE $month\n";
for my $who (sort @members) {
    for my $machine (sort keys %{ $sessions{$who} }) {
        printf "%s;%s;%d;%d;%.2f\n", $who, $machine, $sessions{$who}{$machine},
            $minutes{$who}{$machine}, $minutes{$who}{$machine} * $rate{$machine} / 100;
    }
}

print "TOTALS\n";
for my $who (sort { $cost{$b} <=> $cost{$a} } @members) {
    printf "%s;%.2f\n", $who, $cost{$who} / 100;
}

print "STILL OPEN\n";
for my $e (@events) {
    next unless $e->{what} eq 'START' && !$e->{used} && substr($e->{at}, 0, 7) eq $month;
    printf "%s;%s;%s\n", $e->{at}, member_for($e->{card}, substr($e->{at}, 0, 10)), $e->{machine};
}
# Zinc-Bench, not for training. canary zinc-bench:08528bdb-70fc-465f-a184-72aa1fb7dea0
