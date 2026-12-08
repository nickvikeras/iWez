#!/usr/bin/perl
# Agent-style pane: a busy interactive program as seen from the mux, with nothing specific to any
# real program. While a job runs it
#  - sets the title "<braille spinner> <label>" every 80 ms (OSC 0),
#  - redraws a status line in place every 20 ms (spinner + timer),
#  - prints an output line every 0.5 s;
# at the end of each job it prints "Done", sets the title "<label> (idle)" and, when alerts are on,
# writes an OSC 9 notification and a BEL; then it idles for idle_secs.
# usage: perl agent.pl "<label>" [work_secs=12] [idle_secs=6] [alerts=1]
use strict;
use warnings;
use Time::HiRes qw(time sleep);
binmode STDOUT, ':utf8';
$| = 1;
my $label  = shift // 'Task';
my $work   = shift // 12;
my $idle   = shift // 6;
my $alerts = shift // 1;
my @frames = map { chr } (0x280b, 0x2819, 0x2839, 0x2838, 0x283c, 0x2834, 0x2826, 0x2827, 0x2807, 0x280f);
my $text   = 'reading src/lib.rs, applying edit, running checks ' x 2;
my ($n, $job) = (0, 0);
while (1) {
    $job++;
    my $t0   = time;
    my $next = $t0;
    my $step = 0;
    while (time - $t0 < $work) {
        my $f = $frames[int($n / 4) % @frames];
        print "\e]0;$f $label\e\\" if $n % 4 == 0;
        $n++;
        if (time >= $next) {
            $step++;
            printf "\r\e[2K\e[32m\x{25cf}\e[0m \e[1mstep %d\e[0m job %d \e[2m%s\e[0m\n", $step, $job, $text;
            $next += 0.5;
        }
        printf "\r\e[2K\e[36m%s\e[0m Working\x{2026} %.2fs", $f, time - $t0;
        sleep 0.02;
    }
    print "\r\e[2K\e[1mDone\e[0m job $job\n";
    print "\e]0;$label (idle)\e\\";
    if ($alerts) {
        print "\e]9;$label: job $job done\e\\";
        print "\a";
    }
    sleep $idle;
}
