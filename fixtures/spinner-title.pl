#!/usr/bin/perl
# Spinner-only title writer: updates the pane title with a braille spinner through OSC 0 and
# OSC 2, alternately, and writes NOTHING else, so the cursor never moves and no row changes.
# The §4.7 "new output" rule must leave such a pane unmarked.
# usage: perl spinner-title.pl [interval_secs=0.08] [label=Working]
use strict;
use warnings;
use Time::HiRes qw(sleep);
binmode STDOUT, ':utf8';
$| = 1;
my $interval = shift // 0.08;
my $label    = shift // 'Working';
my @frames   = map { chr } (0x280b, 0x2819, 0x2839, 0x2838, 0x283c, 0x2834, 0x2826, 0x2827, 0x2807, 0x280f);
my $n        = 0;
while (1) {
    my $osc = $n % 2 ? 2 : 0;
    print "\e]$osc;$frames[$n % @frames] $label\e\\";
    $n++;
    sleep $interval;
}
