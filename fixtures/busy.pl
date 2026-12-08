#!/usr/bin/perl
# Busy output generator for throwaway muxes: prints numbered, fixed-width lines at a steady rate
# forever, so the pane scrolls (new rows, growing scrollback) the whole time.
# usage: perl busy.pl [lines_per_sec=200] [width=100]
use strict;
use warnings;
use Time::HiRes qw(time sleep);
$| = 1;
my $rate  = shift // 200;
my $width = shift // 100;
die "busy.pl: lines_per_sec must be > 0\n" unless $rate > 0;
die "busy.pl: width must be >= 20\n"       unless $width >= 20;
my @alphabet = ('a' .. 'z', '0' .. '9');
my $n        = 0;
my $tick     = 0.01;    # write in 10 ms batches so high rates do not cost one syscall per line
my $next     = time;
while (1) {
    my $due = int($rate * $tick + 0.5) || 1;
    my $out = '';
    for (1 .. $due) {
        my $head = sprintf 'busy n=%09d ', $n;
        my $fill = '';
        $fill .= $alphabet[($n + length $fill) % @alphabet] while length($head) + length($fill) < $width;
        $out .= $head . $fill . "\n";
        $n++;
    }
    print $out;
    $next += $due / $rate;
    my $wait = $next - time;
    sleep $wait if $wait > 0;
}
