#!/usr/bin/perl
# Step-driven terminal signal writer for activity tests (DESIGN §4.7, §4.9, §12.1): the bell
# writer, the OSC 9 and OSC 777 notification writers, the OSC 9;4 progress writer and the
# `open_url` user var writer. It writes nothing but what the steps say.
# usage: perl signals.pl [--go FILE] STEP...
#          runs the steps in order, then idles forever without output
#        perl signals.pl --inbox DIR
#          runs steps as they arrive: every 50 ms it takes the files in DIR in name order, runs the
#          step each one holds (UTF-8 text, one step, trailing newline ignored) and deletes it; a
#          file whose step is invalid is renamed to <name>.rejected and nothing is written
# steps:
#   wait                     wait until FILE (from --go) exists, then delete it (not in --inbox)
#   sleep:SECS               sleep
#   bell                     BEL
#   osc9:TEXT                OSC 9 notification            ESC ] 9 ; TEXT ST
#   osc777:TITLE:BODY        OSC 777 notification          ESC ] 777 ; notify ; TITLE ; BODY ST
#   progress:set:N           OSC 9;4 progress N %          ESC ] 9 ; 4 ; 1 ; N ST
#   progress:error:N         OSC 9;4 error state at N %    ESC ] 9 ; 4 ; 2 ; N ST
#   progress:indeterminate   OSC 9;4 indeterminate         ESC ] 9 ; 4 ; 3 ST
#   progress:clear           OSC 9;4 clear                 ESC ] 9 ; 4 ; 0 ST
#   openurl:TARGET:URL       user var open_url = "TARGET<tab>URL", as a wezterm-browser script sets it
#                                                          ESC ] 1337 ; SetUserVar=open_url=BASE64 ST
#                            (TARGET has no ':'; URL may)
#   openurlports:TARGET:PORTS:URL
#                            user var open_url = "TARGET<tab>URL<tab>PORTS", the form with the
#                            callback ports (TARGET and PORTS have no ':'; URL may; PORTS may be
#                            empty)
#   uservar:NAME:VALUE       user var NAME = VALUE as is (e.g. a bare URL, as an older sender sets
#                            open_url)                    ESC ] 1337 ; SetUserVar=NAME=BASE64 ST
#   line:TEXT                one line of output (TEXT and a newline): moves the cursor down a row
# OSC sequences end with ST (ESC \), never BEL, so only the `bell` step rings the bell. TEXT,
# TITLE, BODY, TARGET, PORTS, URL and VALUE must not contain control characters.
use strict;
use warnings;
use Time::HiRes qw(sleep);
use MIME::Base64 qw(encode_base64);
binmode STDOUT, ':utf8';
$| = 1;

my $ST = "\e\\";

# compile_step(STEP, GO_FILE): a closure that performs STEP, or an error string.
sub compile_step {
    my ($step, $go) = @_;
    return "control characters in step" if $step =~ /[\x00-\x1f\x7f]/;
    my ($kind, $rest) = split /:/, $step, 2;
    $kind //= '';
    if ($kind eq 'wait' && !defined $rest) {
        return "step 'wait' needs --go FILE" unless defined $go;
        return sub { sleep 0.02 until -e $go; unlink $go or die "signals.pl: unlink $go: $!\n" };
    }
    if ($kind eq 'sleep' && defined $rest && $rest =~ /^\d+(\.\d+)?$/) {
        return sub { sleep $rest };
    }
    return sub { print "\a" } if $kind eq 'bell' && !defined $rest;
    return sub { print "\e]9;$rest$ST" } if $kind eq 'osc9' && defined $rest;
    if ($kind eq 'osc777' && defined $rest && $rest =~ /^([^:]*):(.*)$/s) {
        my ($title, $body) = ($1, $2);
        return sub { print "\e]777;notify;$title;$body$ST" };
    }
    if ($kind eq 'progress' && defined $rest) {
        my $seq;
        if    ($rest =~ /^set:(\d{1,3})$/)   { $seq = "1;$1" }
        elsif ($rest =~ /^error:(\d{1,3})$/) { $seq = "2;$1" }
        elsif ($rest eq 'indeterminate')     { $seq = '3' }
        elsif ($rest eq 'clear')             { $seq = '0' }
        else                                 { return "bad progress step '$step'" }
        return sub { print "\e]9;4;$seq$ST" };
    }
    if ($kind eq 'openurl' && defined $rest && $rest =~ /^([^:]*):(.*)$/s) {
        my $value = "$1\t$2";
        utf8::encode($value);
        my $encoded = encode_base64($value, '');
        return sub { print "\e]1337;SetUserVar=open_url=$encoded$ST" };
    }
    if ($kind eq 'openurlports' && defined $rest && $rest =~ /^([^:]*):([^:]*):(.*)$/s) {
        my $value = "$1\t$3\t$2";
        utf8::encode($value);
        my $encoded = encode_base64($value, '');
        return sub { print "\e]1337;SetUserVar=open_url=$encoded$ST" };
    }
    if ($kind eq 'uservar' && defined $rest && $rest =~ /^([A-Za-z0-9_]+):(.*)$/s) {
        my ($name, $value) = ($1, $2);
        utf8::encode($value);
        my $encoded = encode_base64($value, '');
        return sub { print "\e]1337;SetUserVar=$name=$encoded$ST" };
    }
    return sub { print "$rest\n" } if $kind eq 'line' && defined $rest;
    return "unknown step '$step'";
}

if (@ARGV == 2 && $ARGV[0] eq '--inbox') {
    my $dir = $ARGV[1];
    die "signals.pl: $dir is not a directory\n" unless -d $dir;
    while (1) {
        opendir my $dh, $dir or die "signals.pl: $dir: $!\n";
        my @names = sort grep { !/^\./ && !/\.rejected$/ && -f "$dir/$_" } readdir $dh;
        closedir $dh;
        for my $name (@names) {
            my $path = "$dir/$name";
            open my $fh, '<:encoding(UTF-8)', $path or next;
            my $step = do { local $/; <$fh> } // '';
            close $fh;
            $step =~ s/\n\z//;
            my $run = compile_step($step, undef);
            if (ref $run) {
                unlink $path;
                $run->();
            } else {
                rename $path, "$path.rejected";
            }
        }
        sleep 0.05;
    }
}

my $go;
if (@ARGV >= 2 && $ARGV[0] eq '--go') {
    (undef, $go) = splice @ARGV, 0, 2;
}
my @plan;
for my $step (@ARGV) {
    utf8::decode($step);
    my $run = compile_step($step, $go);
    die "signals.pl: $run\n" unless ref $run;
    push @plan, $run;
}
$_->() for @plan;
sleep 3600 while 1;
