#!/usr/bin/perl
# In-place redraw writer: repaints rows in place, never with a newline, so no rows are added and
# the cursor ends every tick on the same row. The §4.7 "new output" rule must leave such a pane
# unmarked.
# usage: perl redraw.pl [interval_secs=0.05] [count|same|header]
#   count   row 1 shows an increasing counter (CR + erase line; the content changes every tick)
#   same    row 1 is rewritten with identical content every tick
#   header  every tick moves to row 1, rewrites the static header "redraw header (static)",
#           then moves to row 2 and rewrites an increasing counter; the terminal dirties both
#           rows each tick, but only the counter row's content changes
use strict;
use warnings;
use Time::HiRes qw(sleep);
$| = 1;
my $interval = shift // 0.05;
my $mode     = shift // 'count';
die "redraw.pl: mode must be count, same or header\n" unless $mode =~ /^(count|same|header)$/;
my $n = 0;
while (1) {
    if ($mode eq 'header') {
        printf "\e[1;1H\e[2Kredraw header (static)\e[2;1H\e[2Kredraw tick %09d", $n++;
    } else {
        my $text = $mode eq 'count' ? sprintf('redraw tick %09d', $n++) : 'redraw steady state';
        print "\r\e[2K$text";
    }
    sleep $interval;
}
